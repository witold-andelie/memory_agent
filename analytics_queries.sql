-- ============================================================================
-- Recall — 分析查询集（analytics_queries.sql）
-- 全部为只读查询：可直接通过托管 MCP 服务器（只读模式 + 审计）在演示中执行，
-- 形成「代理数据访问 → 审计 → 分析」闭环（infra_v2 SD3 · P15）。
-- 事实表 = memory_usage_events；维度 = memories / threads / users（星型模型）
-- ============================================================================

-- ----------------------------------------------------------------------------
-- A1. 检索延迟分位数（按天）—— 窗口 + 聚合
-- ----------------------------------------------------------------------------
-- 一次 recall 会为每条命中各插一行、共享同一 retrieval_id，
-- 因此先按 retrieval_id 折叠回“每次检索一行”，否则分位数被命中数加权。
WITH retrievals AS (
    SELECT retrieval_id,
           min(created_at) AS created_at,
           max(latency_ms) AS latency_ms
    FROM memory_usage_events
    GROUP BY retrieval_id
)
SELECT
    created_at::DATE                                              AS day,
    count(*)                                                      AS retrievals,
    round(avg(latency_ms))                                        AS avg_ms,
    percentile_cont(0.50::FLOAT8) WITHIN GROUP (ORDER BY latency_ms::FLOAT8)  AS p50_ms,
    percentile_cont(0.95::FLOAT8) WITHIN GROUP (ORDER BY latency_ms::FLOAT8)  AS p95_ms,
    percentile_cont(0.99::FLOAT8) WITHIN GROUP (ORDER BY latency_ms::FLOAT8)  AS p99_ms
FROM retrievals
GROUP BY 1
ORDER BY 1 DESC;

-- ----------------------------------------------------------------------------
-- A2. 记忆采纳率漏斗：命中 → 实际进入回复（按记忆类型）
-- ----------------------------------------------------------------------------
SELECT
    m.kind,
    count(*) FILTER (WHERE e.outcome
                     IN ('hit', 'ignored', 'used_in_reply'))           AS hits,
    count(*) FILTER (WHERE e.outcome = 'used_in_reply')                AS adopted,
    round(
        count(*) FILTER (WHERE e.outcome = 'used_in_reply') * 100.0
        / NULLIF(count(*) FILTER (WHERE e.outcome
                                  IN ('hit', 'ignored', 'used_in_reply')), 0), 1
    )                                                                  AS adoption_pct
FROM memory_usage_events e
JOIN memories m ON m.id = e.memory_id
GROUP BY m.kind
ORDER BY adoption_pct DESC NULLS LAST;

-- ----------------------------------------------------------------------------
-- A3. 每日命中率趋势 + 环比（LAG 窗口函数）
-- ----------------------------------------------------------------------------
-- 命中率 = 有召回的检索轮次 / 全部检索轮次（零召回轮次记为一条 outcome='miss'）
WITH retrievals AS (
    SELECT retrieval_id,
           min(created_at)                  AS created_at,
           bool_or(outcome = 'miss')         AS is_miss
    FROM memory_usage_events
    GROUP BY retrieval_id
),
daily AS (
    SELECT created_at::DATE AS day,
           count(*) FILTER (WHERE NOT is_miss)                         AS hits,
           count(*)                                                    AS retrievals
    FROM retrievals
    GROUP BY 1
)
SELECT day, hits, retrievals,
       round(hits * 100.0 / retrievals, 1)                            AS hit_rate_pct,
       round(hits * 100.0 / retrievals
             - LAG(hits * 100.0 / retrievals) OVER (ORDER BY day), 1) AS dod_delta_pp
FROM daily
ORDER BY day DESC;

-- ----------------------------------------------------------------------------
-- A4. 记忆增长 vs 去重效率：写入量、被取代/合并比例（P7 的价值量化）
-- ----------------------------------------------------------------------------
-- 两侧各自按天聚合后再 join：相关子查询引用 m.created_at 会因未进 GROUP BY 而报错。
WITH links_daily AS (
    SELECT created_at::DATE AS day, count(*) AS link_events
    FROM memory_links
    WHERE relation IN ('supersedes', 'duplicates')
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
       coalesce(l.link_events, 0)                           AS link_events,
       round(d.superseded * 100.0 / d.memories_written, 1)   AS dedup_rate_pct
FROM mem_daily d
LEFT JOIN links_daily l ON l.day = d.day
ORDER BY d.day DESC;

-- ----------------------------------------------------------------------------
-- A5. Top-10 高频命中记忆（排名窗口函数 + 溯源）
-- ----------------------------------------------------------------------------
WITH ranked AS (
    SELECT memory_id, count(*) AS hits,
           max(created_at)     AS last_hit,
           ROW_NUMBER() OVER (ORDER BY count(*) DESC) AS rnk
    FROM memory_usage_events
    WHERE outcome IN ('hit', 'ignored', 'used_in_reply')   -- 三者都是命中，仅采纳结果不同
    GROUP BY memory_id
)
SELECT r.rnk, r.hits, m.kind, left(m.content, 60) AS content_preview,
       msg.content AS source_message_preview          -- 溯源到原始消息
FROM ranked r
JOIN memories m  ON m.id = r.memory_id
LEFT JOIN messages msg ON msg.id = m.source_message_id
WHERE r.rnk <= 10
ORDER BY r.rnk;

-- ----------------------------------------------------------------------------
-- A6. 混合检索双路贡献：纯向量命中 / 纯关键词命中 / 双路命中占比
--     （RRF 融合后仍可还原各路排名，用于调 alpha）
-- ----------------------------------------------------------------------------
SELECT
    count(*)                                                          AS total,
    count(*) FILTER (WHERE vec_rank IS NOT NULL
                       AND kw_rank  IS     NULL)                      AS vec_only,
    count(*) FILTER (WHERE vec_rank IS     NULL
                       AND kw_rank  IS NOT NULL)                      AS kw_only,
    count(*) FILTER (WHERE vec_rank IS NOT NULL
                       AND kw_rank  IS NOT NULL)                      AS both_paths,
    round(avg(fused_score), 6)                                        AS avg_fused
FROM memory_usage_events
WHERE created_at >= now() - INTERVAL '7 days'
  AND memory_id IS NOT NULL;   -- 排除零召回的 miss 行

-- ----------------------------------------------------------------------------
-- A7. 记忆演化链：递归 CTE 沿 supersedes 链还原一条记忆的完整版本史
--     （给定任一记忆 id，向上找到根版本，按版本顺序展开）
-- ----------------------------------------------------------------------------
WITH RECURSIVE chain AS (
    SELECT src AS newer, dst AS older, 1 AS depth
    FROM memory_links
    WHERE relation = 'supersedes' AND src = '<memory_id>'
  UNION ALL
    SELECT l.src, l.dst, c.depth + 1
    FROM memory_links l
    JOIN chain c ON l.src = c.older
    WHERE l.relation = 'supersedes' AND c.depth < 10
)
SELECT depth, m.version, m.status, m.content, m.updated_at
FROM chain c
JOIN memories m ON m.id IN (c.newer, c.older)
ORDER BY depth DESC, m.version
LIMIT 50;

-- ----------------------------------------------------------------------------
-- A8. 用户记忆健康度面板（Memory Browser 后端视图）
-- ----------------------------------------------------------------------------
SELECT
    u.handle,
    count(DISTINCT m.id)                                     AS total_memories,
    count(DISTINCT m.id) FILTER (WHERE m.status = 'active')  AS active,
    count(DISTINCT m.id) FILTER (WHERE m.kind = 'preference') AS preferences,
    coalesce(sum(m.hit_count), 0)                            AS lifetime_hits,
    max(m.last_used_at)                                      AS last_recall,
    CASE WHEN max(m.last_used_at) < now() - INTERVAL '30 days'
         THEN 'stale' ELSE 'fresh' END                       AS freshness
FROM users u
LEFT JOIN memories m ON m.user_id = u.id
GROUP BY u.handle
ORDER BY lifetime_hits DESC;

-- ----------------------------------------------------------------------------
-- A9. 冷记忆回收候选：90 天未被命中且低置信度（运维/降本视角）
-- ----------------------------------------------------------------------------
SELECT id, kind, confidence, hit_count, last_used_at, left(content, 60) AS preview
FROM memories
WHERE status = 'active'
  AND (last_used_at IS NULL OR last_used_at < now() - INTERVAL '90 days')
  AND confidence < 0.5
ORDER BY created_at
LIMIT 100;

-- ----------------------------------------------------------------------------
-- A10. 检索质量：命中排名分布（RRF 是否把正确答案排进前 3）
-- ----------------------------------------------------------------------------
SELECT
    CASE
        WHEN least(coalesce(vec_rank, 99), coalesce(kw_rank, 99)) <= 1 THEN 'top1'
        WHEN least(coalesce(vec_rank, 99), coalesce(kw_rank, 99)) <= 3 THEN 'top3'
        ELSE 'below_top3'
    END                       AS rank_bucket,
    count(*)                  AS adopted_events,
    round(count(*) * 100.0 / sum(count(*)) OVER (), 1) AS pct
FROM memory_usage_events
WHERE outcome = 'used_in_reply'
GROUP BY 1
ORDER BY 1;
