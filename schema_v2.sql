-- ============================================================================
-- Recall — Agent Persistent Memory on CockroachDB Serverless
-- schema_v2.sql  (CRDB Serverless · PG 兼容 · 一个库承载操作型 + 向量 + 全文)
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
-- 自托管集群需先: SET CLUSTER SETTING sql.vectorize.vector_similarity_search.enabled = true;

-- ----------------------------------------------------------------------------
-- 枚举
-- ----------------------------------------------------------------------------
CREATE TYPE IF NOT EXISTS memory_kind   AS ENUM ('preference', 'fact', 'task_state');
CREATE TYPE IF NOT EXISTS memory_status AS ENUM ('active', 'superseded', 'archived');
CREATE TYPE IF NOT EXISTS link_relation AS ENUM ('supersedes', 'duplicates', 'derived_from');
CREATE TYPE IF NOT EXISTS usage_outcome AS ENUM ('hit', 'miss', 'used_in_reply', 'ignored');
-- 审计通道：app = 应用自身；mcp = 托管 MCP 只读代理访问；ccloud = 控制平面运维
CREATE TYPE IF NOT EXISTS audit_channel  AS ENUM ('app', 'mcp', 'ccloud');

-- ----------------------------------------------------------------------------
-- 核心实体
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS users (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    handle      TEXT UNIQUE,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS threads (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id     UUID NOT NULL REFERENCES users(id),
    title       TEXT,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    INDEX (user_id, created_at DESC)
);

CREATE TABLE IF NOT EXISTS messages (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    thread_id   UUID NOT NULL REFERENCES threads(id),
    role        TEXT NOT NULL CHECK (role IN ('user', 'assistant')),
    content     TEXT NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    INDEX (thread_id, created_at DESC)
);

-- ----------------------------------------------------------------------------
-- memories — 记忆条目（第二阶段增强：溯源 / 状态机 / 版本）
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS memories (
    id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id            UUID NOT NULL REFERENCES users(id),
    thread_id          UUID REFERENCES threads(id),
    source_message_id  UUID REFERENCES messages(id),          -- 溯源：哪条消息产生
    kind               memory_kind NOT NULL,
    content            TEXT NOT NULL,
    embedding          VECTOR(1024),                          -- Bedrock Titan / 网关嵌入
    status             memory_status NOT NULL DEFAULT 'active',
    version            INT NOT NULL DEFAULT 1,
    model              TEXT,                                  -- 抽取所用模型
    confidence         FLOAT8 CHECK (confidence BETWEEN 0 AND 1),
    hit_count          INT NOT NULL DEFAULT 0,
    last_used_at       TIMESTAMPTZ,
    created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at         TIMESTAMPTZ NOT NULL DEFAULT now(),

    INVERTED INDEX idx_mem_trgm (content gin_trgm_ops),       -- trigram 关键词检索（中文友好）
    INDEX idx_mem_scope (user_id, status, last_used_at DESC), -- 浏览页 + 命中反馈路径
    INDEX idx_mem_hit_feedback (id) STORING (hit_count, last_used_at),
    INDEX idx_mem_created (created_at DESC)
);

-- 分布式 ANN 索引：Cloud/Enterprise 版可用；core 版此语句会报 feature_not_supported，
-- 由应用引导脚本逐语句容错应用（降级为顺序扫描，小数据量无影响）
CREATE VECTOR INDEX IF NOT EXISTS idx_mem_vec ON memories (embedding);

-- ----------------------------------------------------------------------------
-- memory_links — 记忆间关系图（支撑 P7 去重/合并/取代）
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS memory_links (
    src        UUID NOT NULL,
    dst        UUID NOT NULL,
    relation   link_relation NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (src, dst, relation),
    CHECK (src <> dst),
    INDEX (dst, relation),  -- 反查“谁取代了它”
    -- 演化链两端都必须存在：悬空边会让 A7 的递归 CTE 产出脏链
    CONSTRAINT fk_links_src FOREIGN KEY (src) REFERENCES memories (id) ON DELETE CASCADE,
    CONSTRAINT fk_links_dst FOREIGN KEY (dst) REFERENCES memories (id) ON DELETE CASCADE
);

-- ----------------------------------------------------------------------------
-- memory_usage_events — 追加式检索事件流（分析事实表）
--   每次检索的明细在此追加，形成星型模型的事实表；memories.hit_count 同时被
--   自增，作为热路径读取的冗余汇总（对账口径以本表为准）
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS memory_usage_events (
    id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    retrieval_id  UUID NOT NULL,                          -- 同一次 recall() 的所有行共享
    memory_id     UUID,                                  -- 空 = 本轮零召回(outcome='miss')
    thread_id     UUID REFERENCES threads(id),
    query_text    TEXT,
    vec_rank      INT,
    kw_rank       INT,
    fused_score   FLOAT8,
    latency_ms    INT,
    outcome       usage_outcome NOT NULL DEFAULT 'hit',
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    INDEX (memory_id, created_at DESC),
    INDEX (created_at DESC),
    INDEX (retrieval_id)
);

-- 迁移既有库：补 memory_links 的外键。先清掉悬空边（否则 ADD CONSTRAINT 会被拒），
-- 再添加；新库上两条 ALTER 都会因约束已内联而报"duplicate constraint name"，
-- 由引导器按可容忍失败跳过并记一条 warning。
DELETE FROM memory_links
 WHERE src NOT IN (SELECT id FROM memories) OR dst NOT IN (SELECT id FROM memories);
ALTER TABLE memory_links ADD CONSTRAINT fk_links_src
    FOREIGN KEY (src) REFERENCES memories (id) ON DELETE CASCADE;
ALTER TABLE memory_links ADD CONSTRAINT fk_links_dst
    FOREIGN KEY (dst) REFERENCES memories (id) ON DELETE CASCADE;

-- 迁移既有库：memory_id 由 NOT NULL 放开以容纳 miss 事件（新库上是空操作）
ALTER TABLE memory_usage_events ALTER COLUMN memory_id DROP NOT NULL;

-- 迁移既有库：补 retrieval_id（新库上是空操作，列已在 CREATE TABLE 中且为 NOT NULL）。
-- 历史行没有真实分组键，用 (thread, query, latency) 近似回填——同一次 recall 的各行
-- 共享 latency_ms，这也是本次改动前 analytics 一直在用的折叠方式。
ALTER TABLE memory_usage_events ADD COLUMN IF NOT EXISTS retrieval_id UUID;
CREATE INDEX IF NOT EXISTS idx_events_retrieval ON memory_usage_events (retrieval_id);

UPDATE memory_usage_events e
   SET retrieval_id = g.rid
  FROM (
        SELECT thread_id, query_text, latency_ms, gen_random_uuid() AS rid
          FROM memory_usage_events
         WHERE retrieval_id IS NULL
         GROUP BY 1, 2, 3
       ) g
 WHERE e.retrieval_id IS NULL
   AND e.thread_id  IS NOT DISTINCT FROM g.thread_id
   AND e.query_text IS NOT DISTINCT FROM g.query_text
   AND e.latency_ms IS NOT DISTINCT FROM g.latency_ms;

-- ----------------------------------------------------------------------------
-- recall() — 单条 SQL 完成混合检索
--   向量 ANN top-(k*4) 与 trigram top-(k*4) 各自排名，
--   用 RRF (Reciprocal Rank Fusion, 常数 60) 融合 —— 只看名次不看量纲，
--   避免 cosine 距离 (0~2) 与相似度分数尺度不可比的问题；
--   alpha 控制语义/关键词两路权重。
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION recall(
    q_vec       VECTOR(1024),
    q_text      TEXT,
    p_user_id   UUID,
    p_thread_id UUID DEFAULT NULL,
    k           INT    DEFAULT 5,
    alpha       FLOAT8 DEFAULT 0.6
) RETURNS TABLE (
    id           UUID,
    kind         memory_kind,
    content      TEXT,
    vec_rank     INT,
    kw_rank      INT,
    fused_score  FLOAT8
) LANGUAGE SQL STABLE AS $$
    WITH scope AS (
        SELECT id, content, embedding
        FROM memories
        WHERE user_id = p_user_id
          AND status = 'active'
          AND (p_thread_id IS NULL OR thread_id = p_thread_id)
    ),
    vec AS (
        SELECT id, ROW_NUMBER() OVER (ORDER BY embedding <=> q_vec) AS rnk
        FROM scope
        ORDER BY embedding <=> q_vec
        LIMIT k * 4
    ),
    grams AS (
        SELECT DISTINCT substr(q_text, i, 2) AS g
        FROM generate_series(1, greatest(char_length(q_text) - 1, 1)) AS gs(i)
        WHERE char_length(substr(q_text, i, 2)) = 2
    ),
    kw AS (
        SELECT id,
               ROW_NUMBER() OVER (
                   ORDER BY match_cnt DESC, sim DESC, content
               ) AS rnk
        FROM (
            SELECT s.id, s.content,
                   (SELECT count(*) FROM grams g
                     WHERE s.content ILIKE '%' || g || '%')       AS match_cnt,
                   similarity(s.content, q_text)                  AS sim
            FROM scope s
        )
        WHERE match_cnt > 0 OR content % q_text
        ORDER BY match_cnt DESC, sim DESC
        LIMIT k * 4
    ),
    fused AS (
        SELECT id, v.rnk AS vec_rank, w.rnk AS kw_rank,
               alpha::FLOAT8 / (60.0::FLOAT8 + coalesce(v.rnk, 1000000000)::FLOAT8)
             + (1.0 - alpha)::FLOAT8 / (60.0::FLOAT8 + coalesce(w.rnk, 1000000000)::FLOAT8)
                 AS fused_score
        FROM vec v
        FULL OUTER JOIN kw w USING (id)
    )
    SELECT m.id, m.kind, m.content, f.vec_rank, f.kw_rank, f.fused_score
    FROM fused f
    JOIN memories m USING (id)
    ORDER BY f.fused_score DESC
    LIMIT k;
$$;

-- ----------------------------------------------------------------------------
-- supersede_memory() — P7 去重合并的事务原语
--   新记忆取代旧记忆：写 memory_links + 翻状态 + 版本号 +1；旧记忆保留可追溯
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION supersede_memory(
    p_old_id UUID, p_new_id UUID, p_relation link_relation DEFAULT 'supersedes'
) RETURNS VOID LANGUAGE PLpgSQL AS $$
BEGIN
    INSERT INTO memory_links (src, dst, relation)
    VALUES (p_new_id, p_old_id, p_relation)
    ON CONFLICT DO NOTHING;

    UPDATE memories
       SET status = CASE WHEN p_relation = 'supersedes' THEN 'superseded' ELSE status END,
           updated_at = now()
     WHERE id = p_old_id;

    UPDATE memories
       SET version = version + 1, updated_at = now()
     WHERE id = p_new_id;
END;
$$;

-- ----------------------------------------------------------------------------
-- upsert_memory() — 候选记忆去重落库：同用户同 kind 同文本归一后视为重复
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION upsert_memory(
    p_user_id   UUID,
    p_thread_id UUID,
    p_source    UUID,
    p_kind      memory_kind,
    p_content   TEXT,
    p_embedding VECTOR(1024),
    p_model     TEXT,
    p_conf      FLOAT8
) RETURNS UUID LANGUAGE SQL AS $$
    INSERT INTO memories
        (user_id, thread_id, source_message_id, kind, content, embedding, model, confidence)
    VALUES
        (p_user_id, p_thread_id, p_source, p_kind, p_content, p_embedding, p_model, p_conf)
    ON CONFLICT DO NOTHING
    RETURNING id
$$;

-- 重复应用时报 "already exists"，由引导器容错跳过。
-- btrim 不可省：regexp_replace 只折叠内部空白，不去首尾，
-- 否则 '内容' 与 '内容  ' 归一化后哈希不同，去重漏过。
ALTER TABLE memories ADD CONSTRAINT uq_mem_dedup
    UNIQUE (user_id, kind, md5(btrim(lower(regexp_replace(content, '\s+', ' ', 'g')))));

-- ----------------------------------------------------------------------------
-- audit_log — 数据访问审计（infra_v2 SD3：P14/P15/P16 三条 result 边的终点）
--   应用侧只追加、从不更新删除；MCP 只读角色对本表无权限，避免代理抹除自身痕迹
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS audit_log (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor       TEXT NOT NULL,          -- 'user:<uuid>' | 'agent:<name>' | 'operator'
    channel     audit_channel NOT NULL, -- 经由哪条通道发起
    action      TEXT NOT NULL,          -- 'read_analytics' | 'cluster_ls' | ...
    target      TEXT,                   -- 视图名 / 集群名 / 资源标识
    detail      JSONB NOT NULL DEFAULT '{}'::JSONB,
    INDEX (occurred_at DESC),
    INDEX (actor, occurred_at DESC),
    INDEX (channel, occurred_at DESC)
);

-- ----------------------------------------------------------------------------
-- AnalyticsViews — analytics_queries.sql 的 A1–A10 固化为只读视图
--   MCP 只读角色仅被授予这些视图的 SELECT，不直接触碰基表：
--   授权边界即视图边界，同时保证演示查询与文档不会漂移。
--   注：视图不接受参数，A7（演化链）依赖 memory_id 入参，保留为函数形态。
-- ----------------------------------------------------------------------------

-- 每次检索折叠成一行的公共基础：k 条命中共享 retrieval_id
CREATE OR REPLACE VIEW v_retrievals AS
    SELECT e.retrieval_id,
           min(e.created_at)                 AS created_at,
           max(e.latency_ms)                 AS latency_ms,
           bool_or(e.outcome = 'miss')       AS is_miss,
           max(t.user_id::TEXT)::UUID        AS user_id
    FROM memory_usage_events e
    JOIN threads t ON t.id = e.thread_id
    GROUP BY e.retrieval_id;

-- A1 检索延迟分位数（按天）
CREATE OR REPLACE VIEW v_latency_daily AS
    SELECT created_at::DATE                                                       AS day,
           count(*)                                                               AS retrievals,
           round(avg(latency_ms))                                                 AS avg_ms,
           percentile_cont(0.50::FLOAT8) WITHIN GROUP (ORDER BY latency_ms::FLOAT8) AS p50_ms,
           percentile_cont(0.95::FLOAT8) WITHIN GROUP (ORDER BY latency_ms::FLOAT8) AS p95_ms,
           percentile_cont(0.99::FLOAT8) WITHIN GROUP (ORDER BY latency_ms::FLOAT8) AS p99_ms
    FROM v_retrievals
    GROUP BY 1;

-- A2 记忆采纳漏斗（按类型）
-- 粒度是 (user_id, kind)：hits/adopted 可加，跨用户汇总时对两者求和后
-- 重算 adoption_pct（比率本身不可加）。应用按 user 过滤，MCP 通道可再聚合。
CREATE OR REPLACE VIEW v_adoption_funnel AS
    SELECT m.user_id, m.kind,
           count(*) FILTER (WHERE e.outcome IN ('hit','ignored','used_in_reply')) AS hits,
           count(*) FILTER (WHERE e.outcome = 'used_in_reply')                    AS adopted,
           round(count(*) FILTER (WHERE e.outcome = 'used_in_reply') * 100.0
                 / NULLIF(count(*) FILTER (WHERE e.outcome
                          IN ('hit','ignored','used_in_reply')), 0), 1)           AS adoption_pct
    FROM memory_usage_events e
    JOIN memories m ON m.id = e.memory_id
    GROUP BY m.user_id, m.kind;

-- A3 每日命中率 + 环比（LAG）
CREATE OR REPLACE VIEW v_hit_rate_daily AS
    WITH daily AS (
        SELECT created_at::DATE                        AS day,
               count(*) FILTER (WHERE NOT is_miss)     AS hits,
               count(*)                                AS retrievals
        FROM v_retrievals
        GROUP BY 1
    )
    SELECT day, hits, retrievals,
           round(hits * 100.0 / retrievals, 1)                            AS hit_rate_pct,
           round(hits * 100.0 / retrievals
                 - LAG(hits * 100.0 / retrievals) OVER (ORDER BY day), 1) AS dod_delta_pp
    FROM daily;

-- A4 记忆增长 vs 去重效率
CREATE OR REPLACE VIEW v_dedup_daily AS
    WITH links_daily AS (
        SELECT created_at::DATE AS day, count(*) AS link_events
        FROM memory_links
        WHERE relation IN ('supersedes','duplicates')
        GROUP BY 1
    ),
    mem_daily AS (
        SELECT created_at::DATE                              AS day,
               count(*)                                      AS memories_written,
               count(*) FILTER (WHERE status = 'superseded')  AS superseded
        FROM memories
        GROUP BY 1
    )
    SELECT d.day, d.memories_written, d.superseded,
           coalesce(l.link_events, 0)                                       AS link_events,
           round(d.superseded * 100.0 / d.memories_written, 1)              AS dedup_rate_pct
    FROM mem_daily d
    LEFT JOIN links_daily l ON l.day = d.day;

-- A5 高频命中记忆排名（消费方自行 LIMIT）
-- rnk 按 user_id 分区：全局 ROW_NUMBER 在调用方按 user 过滤后会留下
-- 空洞（1,4,9…），分区后每个用户都从 1 开始，LIMIT N 才是该用户的 top N。
CREATE OR REPLACE VIEW v_top_memories AS
    WITH agg AS (
        SELECT e.memory_id, m.user_id, m.kind, m.content, m.source_message_id,
               count(*) AS hits, max(e.created_at) AS last_hit
        FROM memory_usage_events e
        JOIN memories m ON m.id = e.memory_id
        WHERE e.outcome IN ('hit','ignored','used_in_reply')
        GROUP BY e.memory_id, m.user_id, m.kind, m.content, m.source_message_id
    )
    SELECT ROW_NUMBER() OVER (PARTITION BY a.user_id
                              ORDER BY a.hits DESC, a.last_hit DESC) AS rnk,
           a.hits, a.last_hit, a.user_id, a.kind,
           left(a.content, 60) AS content_preview,
           msg.content         AS source_message_preview
    FROM agg a
    LEFT JOIN messages msg ON msg.id = a.source_message_id;

-- A6 混合检索双路贡献（近 7 天）
CREATE OR REPLACE VIEW v_hybrid_paths AS
    SELECT count(*)                                                     AS total,
           count(*) FILTER (WHERE vec_rank IS NOT NULL
                              AND kw_rank  IS     NULL)                 AS vec_only,
           count(*) FILTER (WHERE vec_rank IS     NULL
                              AND kw_rank  IS NOT NULL)                 AS kw_only,
           count(*) FILTER (WHERE vec_rank IS NOT NULL
                              AND kw_rank  IS NOT NULL)                 AS both_paths,
           round(avg(fused_score), 6)                                   AS avg_fused
    FROM memory_usage_events
    WHERE created_at >= now() - INTERVAL '7 days'
      AND memory_id IS NOT NULL;

-- A8 用户记忆健康度
CREATE OR REPLACE VIEW v_memory_health AS
    SELECT u.handle,
           count(DISTINCT m.id)                                      AS total_memories,
           count(DISTINCT m.id) FILTER (WHERE m.status = 'active')    AS active,
           count(DISTINCT m.id) FILTER (WHERE m.kind = 'preference')  AS preferences,
           coalesce(sum(m.hit_count), 0)                             AS lifetime_hits,
           max(m.last_used_at)                                       AS last_recall,
           CASE WHEN max(m.last_used_at) < now() - INTERVAL '30 days'
                THEN 'stale' ELSE 'fresh' END                        AS freshness
    FROM users u
    LEFT JOIN memories m ON m.user_id = u.id
    GROUP BY u.handle;

-- A9 冷记忆回收候选
CREATE OR REPLACE VIEW v_cold_memories AS
    SELECT id, user_id, kind, confidence, hit_count, last_used_at, created_at,
           left(content, 60) AS preview
    FROM memories
    WHERE status = 'active'
      AND (last_used_at IS NULL OR last_used_at < now() - INTERVAL '90 days')
      AND confidence < 0.5;

-- A10 命中排名分布（RRF 是否把答案排进前 3）
CREATE OR REPLACE VIEW v_rank_quality AS
    SELECT CASE
               WHEN least(coalesce(vec_rank, 99), coalesce(kw_rank, 99)) <= 1 THEN 'top1'
               WHEN least(coalesce(vec_rank, 99), coalesce(kw_rank, 99)) <= 3 THEN 'top3'
               ELSE 'below_top3'
           END                                                AS rank_bucket,
           count(*)                                           AS adopted_events,
           round(count(*) * 100.0 / sum(count(*)) OVER (), 1) AS pct
    FROM memory_usage_events
    WHERE outcome = 'used_in_reply'
    GROUP BY 1;

-- A7 记忆演化链：视图无法带参，保留函数形态（递归 CTE 沿 supersedes 链回溯）
CREATE OR REPLACE FUNCTION memory_chain(p_memory_id UUID)
RETURNS TABLE (depth INT, version INT, status memory_status,
               content TEXT, updated_at TIMESTAMPTZ)
LANGUAGE SQL STABLE AS $$
    WITH RECURSIVE chain AS (
        SELECT src AS newer, dst AS older, 1 AS depth
        FROM memory_links
        WHERE relation = 'supersedes' AND src = p_memory_id
      UNION ALL
        SELECT l.src, l.dst, c.depth + 1
        FROM memory_links l
        JOIN chain c ON l.src = c.older
        WHERE l.relation = 'supersedes' AND c.depth < 10
    )
    SELECT c.depth, m.version, m.status, m.content, m.updated_at
    FROM chain c
    JOIN memories m ON m.id IN (c.newer, c.older)
    ORDER BY c.depth DESC, m.version
    LIMIT 50
$$;
