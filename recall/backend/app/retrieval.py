"""检索层：recall() 混合检索 + 事件流写入 + 命中反馈。"""
import time
import uuid
from dataclasses import dataclass

from . import config, db


@dataclass
class Hit:
    id: str
    kind: str
    content: str
    vec_rank: int | None
    kw_rank: int | None
    fused_score: float


def vec_literal(v: list[float]) -> str:
    return "[" + ",".join(f"{x:.6f}" for x in v) + "]"


def recall(q_vec: list[float], q_text: str, user_id: str,
           thread_id: str | None = None, k: int | None = None) -> tuple[list[Hit], int]:
    """调用库内 recall() 函数，返回命中列表与耗时毫秒。

    thread_id 为 None 时检索该用户的全部活跃记忆（默认行为：记忆跨线程持久）；
    传入 thread_id 则把作用域收窄到单个线程，仅用于按线程审查记忆。
    """
    k = k or config.RECALL_TOP_K
    t0 = time.perf_counter()
    with db.pool.connection() as conn:
        rows = conn.execute(
            "SELECT id, kind, content, vec_rank, kw_rank, fused_score "
            "FROM recall(%s::VECTOR, %s, %s::UUID, %s::UUID, %s, %s)",
            (vec_literal(q_vec), q_text, user_id, thread_id, k, config.RECALL_ALPHA),
        ).fetchall()
    latency_ms = int((time.perf_counter() - t0) * 1000)
    hits = [Hit(str(r[0]), r[1], r[2], r[3], r[4], r[5]) for r in rows]
    return hits, latency_ms


def record_hits(hits: list[Hit], thread_id: str, query: str,
                latency_ms: int) -> dict[str, str]:
    """命中落事件流 + 更新热反馈（两条批量 SQL）。

    本轮所有事件行共享一个 retrieval_id，使 analytics 能区分"检索次数"与
    "命中行数"——否则 count(*) 会被 k 放大，分位数也会被每轮命中数加权。
    事件 id 由客户端生成并返回 {memory_id: event_id}，这样 P5 之后可以把采纳结果
    精确写回本轮那几行事件，而不必按时间猜测最新一行。
    零命中时写一条 memory_id 为空的 miss 事件，使 A3 命中率有分母。
    """
    retrieval_id = str(uuid.uuid4())
    if not hits:
        with db.pool.connection() as conn:
            conn.execute(
                "INSERT INTO memory_usage_events "
                "(retrieval_id, thread_id, query_text, latency_ms, outcome) "
                "VALUES (%s::UUID, %s::UUID, %s, %s, 'miss')",
                (retrieval_id, thread_id, query, latency_ms),
            )
        return {}

    event_ids = {h.id: str(uuid.uuid4()) for h in hits}
    with db.pool.connection() as conn, conn.transaction():
        conn.cursor().executemany(
            "INSERT INTO memory_usage_events "
            "(id, retrieval_id, memory_id, thread_id, query_text, vec_rank, kw_rank, "
            "fused_score, latency_ms, outcome) "
            "VALUES (%s::UUID, %s::UUID, %s::UUID, %s::UUID, %s, %s, %s, %s, %s, 'hit')",
            [(event_ids[h.id], retrieval_id, h.id, thread_id, query, h.vec_rank,
              h.kw_rank, h.fused_score, latency_ms) for h in hits],
        )
        conn.execute(
            "UPDATE memories SET hit_count = hit_count + 1, last_used_at = now() "
            "WHERE id = ANY(%s::UUID[])",
            ([h.id for h in hits],),
        )
    return event_ids


def mark_outcomes(event_ids: list[str], outcome: str) -> None:
    """把本轮部分命中事件改判为 used_in_reply / ignored。"""
    if not event_ids:
        return
    with db.pool.connection() as conn:
        conn.execute(
            "UPDATE memory_usage_events SET outcome = %s::usage_outcome "
            "WHERE id = ANY(%s::UUID[])",
            (outcome, event_ids),
        )
