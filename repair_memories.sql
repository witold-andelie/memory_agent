-- 修复脚本：仅重建被污染的 memories 表（本地 core 版一次性使用）
DROP TABLE IF EXISTS memories CASCADE;

CREATE TABLE IF NOT EXISTS memories (
    id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id            UUID NOT NULL REFERENCES users(id),
    thread_id          UUID REFERENCES threads(id),
    source_message_id  UUID REFERENCES messages(id),
    kind               memory_kind NOT NULL,
    content            TEXT NOT NULL,
    embedding          VECTOR(1024),
    status             memory_status NOT NULL DEFAULT 'active',
    version            INT NOT NULL DEFAULT 1,
    model              TEXT,
    confidence         FLOAT8 CHECK (confidence BETWEEN 0 AND 1),
    hit_count          INT NOT NULL DEFAULT 0,
    last_used_at       TIMESTAMPTZ,
    created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at         TIMESTAMPTZ NOT NULL DEFAULT now(),

    INVERTED INDEX idx_mem_trgm (content gin_trgm_ops),
    INDEX idx_mem_scope (user_id, status, last_used_at DESC),
    INDEX idx_mem_hit_feedback (id) STORING (hit_count, last_used_at),
    INDEX idx_mem_created (created_at DESC),
    UNIQUE INDEX uq_mem_dedup (user_id, kind, md5(btrim(lower(regexp_replace(content, '\s+', ' ', 'g')))))
);
