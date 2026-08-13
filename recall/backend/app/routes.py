"""HTTP API：会话 / 线程 / 消息(SSE) / 记忆浏览 / 分析。"""
import asyncio
import json
import logging
import uuid

from fastapi import APIRouter, Cookie, HTTPException, Request, Response

from . import config, db, retrieval
from .memory_agent import commit_candidates, extract_candidates

router = APIRouter(prefix="/api")

log = logging.getLogger("recall.routes")


# ------------------------------------------------------------------ audit --
def _audit(conn, actor: str, action: str, target: str | None = None,
           channel: str = "app", **detail) -> None:
    """追加一条数据访问审计（infra_v2 SD3：P14/P15/P16 -> AuditLog）。

    审计失败不应连带打掉业务读取，因此只记日志不抛。表本身 append-only：
    应用不提供 UPDATE/DELETE 路径，MCP 只读角色也无该表任何权限。
    """
    try:
        conn.execute(
            "INSERT INTO audit_log (actor, channel, action, target, detail) "
            "VALUES (%s, %s::audit_channel, %s, %s, %s::JSONB)",
            (actor, channel, action, target, json.dumps(detail, ensure_ascii=False)))
    except Exception as exc:  # noqa: BLE001 — 审计不可阻断主流程
        log.warning("audit write failed action=%s: %s", action, exc)


# ---------------------------------------------------------------- session --
def _current_user(request: Request) -> str:
    uid = request.cookies.get("recall_user")
    if not uid:
        raise HTTPException(401, "no session")
    return uid


@router.post("/session")
def create_session(response: Response):
    uid = str(uuid.uuid4())
    with db.pool.connection() as conn:
        conn.execute("INSERT INTO users (id, handle) VALUES (%s::UUID, %s)",
                     (uid, f"guest-{uid[:6]}"))
    response.set_cookie("recall_user", uid, max_age=3600 * 24 * 30,
                        httponly=True, samesite=config.COOKIE_SAMESITE,
                        secure=config.COOKIE_SECURE)
    return {"user_id": uid}


# ---------------------------------------------------------------- threads --
@router.get("/threads")
def list_threads(request: Request):
    uid = _current_user(request)
    with db.pool.connection() as conn:
        rows = conn.execute(
            "SELECT t.id, coalesce(t.title, 'Untitled chat') AS title, t.created_at, "
            "count(m.id) AS message_count "
            "FROM threads t LEFT JOIN messages m ON m.thread_id = t.id "
            "WHERE t.user_id = %s::UUID GROUP BY t.id ORDER BY t.created_at DESC",
            (uid,),
        ).fetchall()
    return [{"id": str(r[0]), "title": r[1], "created_at": r[2].isoformat(),
             "message_count": r[3]} for r in rows]


@router.post("/threads", status_code=201)
def create_thread(request: Request):
    uid = _current_user(request)
    with db.pool.connection() as conn:
        row = conn.execute(
            "INSERT INTO threads (user_id) VALUES (%s::UUID) RETURNING id, created_at",
            (uid,),
        ).fetchone()
    return {"id": str(row[0]), "created_at": row[1].isoformat()}


@router.get("/threads/{thread_id}/messages")
def thread_messages(thread_id: str, request: Request):
    uid = _current_user(request)
    with db.pool.connection() as conn:
        rows = conn.execute(
            "SELECT m.role, m.content, m.created_at FROM messages m "
            "JOIN threads t ON t.id = m.thread_id "
            "WHERE m.thread_id = %s::UUID AND t.user_id = %s::UUID "
            "ORDER BY m.created_at",
            (thread_id, uid),
        ).fetchall()
    return [{"role": r[0], "content": r[1], "created_at": r[2].isoformat()} for r in rows]


# ------------------------------------------------------- chat (SSE) --------
def _sse(event: str, data: dict) -> str:
    return f"event: {event}\ndata: {json.dumps(data, ensure_ascii=False)}\n\n"


@router.post("/threads/{thread_id}/messages")
async def post_message(thread_id: str, request: Request):
    from .main import chatter, embedder  # 避免循环导入

    uid = _current_user(request)
    body = await request.json()
    text = (body.get("content") or "").strip()
    if not text:
        raise HTTPException(400, "empty message")

    with db.pool.connection() as conn:
        owned = conn.execute(
            "SELECT 1 FROM threads WHERE id = %s::UUID AND user_id = %s::UUID",
            (thread_id, uid),
        ).fetchone()
    if not owned:
        raise HTTPException(404, "thread not found")

    # P1 落消息 → P2 嵌入 → P3 混合检索（recall() 单条 SQL）
    with db.pool.connection() as conn:
        msg_row = conn.execute(
            "INSERT INTO messages (thread_id, role, content) "
            "VALUES (%s::UUID, 'user', %s) RETURNING id",
            (thread_id, text),
        ).fetchone()
    user_msg_id = str(msg_row[0])

    q_vec = (await embedder.embed([text]))[0]
    # 记忆是用户级资产：跨线程召回，不按当前线程收窄作用域
    hits, latency_ms = retrieval.recall(q_vec, text, uid, None)

    async def generate():
        yield _sse("memory_hits", {
            "latency_ms": latency_ms,
            "hits": [{"id": h.id, "kind": h.kind, "content": h.content,
                      "vec_rank": h.vec_rank, "kw_rank": h.kw_rank,
                      "fused_score": round(h.fused_score, 6)} for h in hits],
        })
        # 检索结果落事件流（P3 → usage_events）
        event_ids: dict[str, str] = {}
        try:
            event_ids = await asyncio.to_thread(
                retrieval.record_hits, hits, thread_id, text, latency_ms)
        except Exception:  # noqa: BLE001 — 统计失败不影响对话
            logging.getLogger("recall").exception("record_hits failed")

        # P4 拼装提示词
        with db.pool.connection() as conn:
            recent = conn.execute(
                "SELECT role, content FROM messages WHERE thread_id = %s::UUID "
                "ORDER BY created_at DESC LIMIT %s",
                (thread_id, config.RECENT_MESSAGES),
            ).fetchall()
        recent = list(reversed(recent))
        mem_block = "\n".join(f"- [{h.kind}] {h.content}" for h in hits) or "(none)"
        system = (
            "You are Recall, an assistant with persistent memory. Use the long-term "
            "memories in <memories> to personalize your answers. If a memory conflicts "
            "with what the user says now, trust the user's current statement.\n"
            "Default to English. If the user writes in another language, reply in that "
            "language for as long as they keep using it.\n"
            f"<memories>\n{mem_block}\n</memories>"
        )
        history = [{"role": r[0], "content": r[1]} for r in recent]

        # P5 流式回复
        full_reply = []
        yield _sse("reply_start", {})
        async for token in chatter.stream(system, history):
            full_reply.append(token)
            yield _sse("token", {"t": token})
        reply = "".join(full_reply)

        with db.pool.connection() as conn:
            conn.execute(
                "INSERT INTO messages (thread_id, role, content) VALUES (%s::UUID, 'assistant', %s)",
                (thread_id, reply),
            )
            conn.execute(
                "UPDATE threads SET title = left(%s, 30) WHERE id = %s::UUID AND title IS NULL",
                (text, thread_id),
            )

        # P6 抽取 + 采纳判定 → P7 去重 → P8 嵌入存储
        candidates, used_idx = await extract_candidates(
            chatter, text, reply, [h.content for h in hits])

        # 命中记忆的最终结果：进入回复的记 used_in_reply，其余记 ignored
        if event_ids:
            used_ids = [event_ids[hits[i].id] for i in used_idx if hits[i].id in event_ids]
            ignored_ids = [e for mid, e in event_ids.items() if e not in set(used_ids)]
            try:
                await asyncio.to_thread(retrieval.mark_outcomes, used_ids, "used_in_reply")
                await asyncio.to_thread(retrieval.mark_outcomes, ignored_ids, "ignored")
            except Exception:  # noqa: BLE001 — 统计失败不影响对话
                logging.getLogger("recall").exception("mark_outcomes failed")
            yield _sse("memory_adopted", {"used": len(used_ids), "hits": len(event_ids)})

        if candidates:
            contents = [c["content"].strip() for c in candidates if c.get("content")]
            vecs = await embedder.embed(contents) if contents else []
            embed_map = dict(zip(contents, vecs))
            written = await asyncio.to_thread(
                commit_candidates, uid, thread_id, user_msg_id, candidates, embed_map)
            for w in written:
                if w.action != "skipped":
                    yield _sse("memory_written",
                               {"id": w.id, "kind": w.kind, "content": w.content,
                                "action": w.action})
        yield _sse("done", {})

    from fastapi.responses import StreamingResponse
    return StreamingResponse(generate(), media_type="text/event-stream",
                             headers={"X-Accel-Buffering": "no",
                                      "Cache-Control": "no-cache"})


# --------------------------------------------------------------- memories --
@router.get("/memories")
def list_memories(request: Request, status: str = "active", kind: str | None = None,
                  q: str | None = None):
    uid = _current_user(request)
    where = ["m.user_id = %s::UUID", "m.status = %s"]
    params: list = [uid, status]
    if kind:
        where.append("m.kind = %s::memory_kind")
        params.append(kind)
    if q:
        where.append("m.content ILIKE '%%' || %s || '%%'")
        params.append(q)
    with db.pool.connection() as conn:
        rows = conn.execute(
            "SELECT m.id, m.kind, m.content, m.status, m.version, m.hit_count, "
            "m.confidence, m.created_at, m.last_used_at, msg.content AS source_message "
            "FROM memories m LEFT JOIN messages msg ON msg.id = m.source_message_id "
            f"WHERE {' AND '.join(where)} ORDER BY m.updated_at DESC LIMIT 200",
            params,
        ).fetchall()
    return [{"id": str(r[0]), "kind": r[1], "content": r[2], "status": r[3],
             "version": r[4], "hit_count": r[5], "confidence": r[6],
             "created_at": r[7].isoformat(),
             "last_used_at": r[8].isoformat() if r[8] else None,
             "source_message": r[9]} for r in rows]


@router.patch("/memories/{memory_id}")
def update_memory(memory_id: str, request: Request, action: str):
    uid = _current_user(request)
    stmts = {
        "archive": "UPDATE memories SET status = 'archived', updated_at = now()",
        "restore": "UPDATE memories SET status = 'active', updated_at = now()",
    }
    if action not in stmts:
        raise HTTPException(400, "action must be archive|restore")
    with db.pool.connection() as conn:
        r = conn.execute(
            stmts[action] + " WHERE id = %s::UUID AND user_id = %s::UUID",
            (memory_id, uid),
        )
    if r.rowcount == 0:
        raise HTTPException(404, "memory not found")
    return {"ok": True}


@router.delete("/memories/{memory_id}")
def delete_memory(memory_id: str, request: Request):
    uid = _current_user(request)
    with db.pool.connection() as conn, conn.transaction():
        # 事件表无外键（保留追加式事实表的独立性），需手工清理
        conn.execute("DELETE FROM memory_usage_events WHERE memory_id = %s::UUID",
                     (memory_id,))
        # memory_links 已有 ON DELETE CASCADE；此处冗余兜底，适配尚未迁移的旧库
        conn.execute("DELETE FROM memory_links WHERE src = %s::UUID OR dst = %s::UUID",
                     (memory_id, memory_id))
        r = conn.execute(
            "DELETE FROM memories WHERE id = %s::UUID AND user_id = %s::UUID",
            (memory_id, uid),
        )
    if r.rowcount == 0:
        raise HTTPException(404, "memory not found")
    return {"ok": True}


# -------------------------------------------------------------- analytics --
@router.get("/analytics/summary")
def analytics_summary(request: Request):
    """analytics_queries.sql 的浓缩版：命中率 / 采纳漏斗 / 延迟分位 / 去重率 / Top 记忆。"""
    uid = _current_user(request)
    with db.pool.connection() as conn:
        # 延迟/命中口径复用 v_retrievals 视图（已折叠成每次检索一行），
        # 避免这里与 analytics_queries.sql / MCP 通道的定义各写一份而漂移。
        latency = conn.execute(
            "SELECT count(*), "
            "percentile_cont(0.5::FLOAT8) WITHIN GROUP (ORDER BY latency_ms::FLOAT8), "
            "percentile_cont(0.95::FLOAT8) WITHIN GROUP (ORDER BY latency_ms::FLOAT8), "
            "count(*) FILTER (WHERE is_miss) "
            "FROM v_retrievals WHERE user_id = %s::UUID", (uid,)).fetchone()
        funnel = conn.execute(
            "SELECT kind, hits, adopted FROM v_adoption_funnel "
            "WHERE user_id = %s::UUID", (uid,)).fetchall()
        dedup = conn.execute(
            "SELECT count(*) AS total, "
            "count(*) FILTER (WHERE status = 'superseded') AS superseded, "
            "(SELECT count(*) FROM memory_links l JOIN memories m2 ON m2.id = l.dst "
            "  WHERE m2.user_id = %s::UUID) AS links "
            "FROM memories WHERE user_id = %s::UUID", (uid, uid)).fetchone()
        top = conn.execute(
            "SELECT kind, content_preview, hits FROM v_top_memories "
            "WHERE user_id = %s::UUID ORDER BY hits DESC LIMIT 5", (uid,)).fetchall()
        _audit(conn, f"user:{uid}", "read_analytics", target="analytics/summary",
               views=["v_retrievals", "v_adoption_funnel", "v_top_memories"])
    return {
        "retrievals": {"count": latency[0], "p50_ms": latency[1], "p95_ms": latency[2],
                       "miss": latency[3]},
        "funnel": [{"kind": r[0], "hits": r[1], "adopted": r[2]} for r in funnel],
        "memories": {"total": dedup[0], "superseded": dedup[1], "links": dedup[2]},
        "top_memories": [{"kind": r[0], "content": r[1], "hits": r[2]} for r in top],
    }
