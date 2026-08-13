"""记忆写路径：P6 抽取 → P7 去重合并 → P8 嵌入与存储（单事务）。"""
import logging
from dataclasses import dataclass

from . import config, db
from .retrieval import vec_literal

log = logging.getLogger("recall.agent")

EXTRACT_SYSTEM = """You are a memory extractor. Extract information worth remembering long-term from the user-assistant exchange.
You are also given the long-term memories that were retrieved for this turn, each with an index.
Return strict JSON: {"memories": [{"kind": "preference|fact|task_state", "content": "concise declarative statement", "confidence": 0-1}], "used": [<indices of retrieved memories the assistant reply actually relied on>]}
Rules: only extract stable information useful for future conversations; at most 3 items; return {"memories": []} if none. "used" is [] if the reply relied on none of them.
Always write "content" in English, whatever language the exchange is in, so the same fact dedups to one memory across languages. Keep proper nouns and quoted strings as the user wrote them."""


@dataclass
class WrittenMemory:
    id: str
    kind: str
    content: str
    action: str  # added | superseded_existing | skipped


async def extract_candidates(chatter, user_msg: str, assistant_msg: str,
                             hit_contents: list[str] | None = None
                             ) -> tuple[list[dict], list[int]]:
    """一次调用同时完成 P6 抽取与本轮采纳判定，返回 (候选记忆, 被引用的命中下标)。"""
    hits = hit_contents or []
    retrieved = "\n".join(f"[{i}] {c}" for i, c in enumerate(hits)) or "(none)"
    try:
        data = await chatter.complete_json(
            EXTRACT_SYSTEM,
            f"retrieved memories:\n{retrieved}\n\nuser: {user_msg}\nassistant: {assistant_msg}",
        )
        used = [i for i in data.get("used", [])
                if isinstance(i, int) and 0 <= i < len(hits)]
        return data.get("memories", [])[:3], used
    except Exception as e:  # noqa: BLE001 — 抽取失败不影响主对话
        log.warning("memory extraction failed: %s", e)
        return [], []


def commit_candidates(user_id: str, thread_id: str, source_message_id: str,
                      candidates: list[dict], embedder_result: dict[str, list[float]]
                      ) -> list[WrittenMemory]:
    """候选记忆落库：精确重复跳过、语义近似取代旧记忆、其余新增。"""
    written: list[WrittenMemory] = []
    with db.pool.connection() as conn, conn.transaction():
        for c in candidates:
            content = (c.get("content") or "").strip()
            kind = c.get("kind", "fact")
            if not content or kind not in ("preference", "fact", "task_state"):
                continue
            vec = embedder_result.get(content)
            if vec is None:
                continue

            row = conn.execute(
                "INSERT INTO memories "
                "(user_id, thread_id, source_message_id, kind, content, embedding, model, confidence) "
                "VALUES (%s::UUID, %s::UUID, %s::UUID, %s::memory_kind, %s, %s::VECTOR, %s, %s) "
                "ON CONFLICT DO NOTHING RETURNING id",
                (user_id, thread_id, source_message_id, kind, content,
                 vec_literal(vec), config.MODEL_PROVIDER, c.get("confidence")),
            ).fetchone()

            if row is None:
                # 归一化后已存在（uq_mem_dedup 命中）：老记忆算被再次确认一次
                conn.execute(
                    "UPDATE memories SET confidence = greatest(coalesce(confidence, 0), %s), "
                    "updated_at = now() "
                    "WHERE user_id = %s::UUID AND kind = %s::memory_kind "
                    "AND md5(btrim(lower(regexp_replace(content, '\\s+', ' ', 'g')))) "
                    "  = md5(btrim(lower(regexp_replace(%s, '\\s+', ' ', 'g'))))",
                    (c.get("confidence"), user_id, kind, content),
                )

            if row:
                new_id = str(row[0])
                old_id, dist = _nearest_excluding(conn, user_id, kind, vec, new_id)
                action = "added"
                if old_id and dist is not None and dist < config.SUPERSEDE_DISTANCE:
                    conn.execute("SELECT supersede_memory(%s::UUID, %s::UUID)",
                                 (old_id, new_id))
                    action = "superseded_existing"
                written.append(WrittenMemory(new_id, kind, content, action))
            else:
                written.append(WrittenMemory("", kind, content, "skipped"))
    return written


def _nearest_excluding(conn, user_id: str, kind: str,
                       q_vec: list[float], exclude_id: str) -> tuple[str | None, float | None]:
    row = conn.execute(
        "SELECT id, embedding <=> %s::VECTOR AS dist FROM memories "
        "WHERE user_id = %s::UUID AND kind = %s::memory_kind AND status = 'active' "
        "AND id <> %s::UUID "
        "ORDER BY embedding <=> %s::VECTOR LIMIT 1",
        (vec_literal(q_vec), user_id, kind, exclude_id, vec_literal(q_vec)),
    ).fetchone()
    return (str(row[0]), float(row[1])) if row else (None, None)
