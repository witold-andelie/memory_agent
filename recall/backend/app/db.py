"""连接池 + 幂等 schema 引导（逐语句容错应用）。"""
import logging
import re

from psycopg import pq
from psycopg_pool import ConnectionPool

from . import config

log = logging.getLogger("recall.db")

pool: ConnectionPool | None = None


def init_pool() -> None:
    global pool
    pool = ConnectionPool(config.DATABASE_URL, min_size=1, max_size=8, kwargs={
        "autocommit": True,
    })
    bootstrap_schema()


def close_pool() -> None:
    if pool:
        pool.close()


def _split_statements(sql: str) -> list[str]:
    """按 $$ 成对感知切分语句，避免函数体内的分号被误切。"""
    statements: list[str] = []
    buf: list[str] = []
    in_dollar = False
    for line in sql.splitlines():
        stripped = line.strip()
        if not in_dollar and stripped.startswith("--"):
            continue
        buf.append(line)
        for _ in range(line.count("$$")):
            in_dollar = not in_dollar
        if not in_dollar and stripped.endswith(";"):
            stmt = "\n".join(buf).strip()
            if stmt and stmt != ";":
                statements.append(stmt)
            buf = []
    tail = "\n".join(buf).strip()
    if tail:
        statements.append(tail)
    return statements


def _function_exists(conn, name: str) -> bool:
    res = conn.execute("SELECT 1 FROM pg_proc WHERE proname = %s", (name,))
    return res.fetchone() is not None


def _verify_embed_dim(conn) -> None:
    """schema 里的 VECTOR 维度是硬编码的，EMBED_DIM 与它不一致会在写入时才报错。"""
    row = conn.execute(
        "SELECT atttypmod FROM pg_attribute "
        "WHERE attrelid = 'memories'::regclass AND attname = 'embedding'"
    ).fetchone()
    if row is None or row[0] is None or row[0] <= 0:
        return
    if row[0] != config.EMBED_DIM:
        raise RuntimeError(
            f"EMBED_DIM={config.EMBED_DIM} 与 memories.embedding 的 VECTOR({row[0]}) 不一致；"
            f"请改回 {row[0]}，或同步修改 schema_v2.sql 中的 VECTOR 维度后重建表。"
        )


def bootstrap_schema() -> None:
    """幂等应用 schema_v2.sql：走 libpq 简单协议逐语句执行（CRDB 对扩展协议的
    CREATE FUNCTION 会挂起）；已存在的函数跳过 REPLACE（避免描述符租约阻塞）；
    core 版不支持的语句（如向量索引）跳过并记录。"""
    sql = config.SCHEMA_FILE.read_text(encoding="utf-8")
    with pool.connection() as conn:
        for stmt in _split_statements(sql):
            m = re.match(r"CREATE OR REPLACE FUNCTION (\w+)", stmt)
            if m and _function_exists(conn, m.group(1)):
                continue
            res = conn.pgconn.exec_(stmt.encode())
            if res.status not in (pq.ExecStatus.COMMAND_OK, pq.ExecStatus.TUPLES_OK):
                head = re.sub(r"\s+", " ", stmt)[:60]
                log.warning("schema stmt skipped: %s... (%s)", head,
                            res.error_message.decode(errors="replace").splitlines()[0])
        _verify_embed_dim(conn)
