-- ============================================================================
-- MCP 只读角色（infra_v2 SD3 · P15/P16：MCPServer -> P15/P16 instrument）
--
-- 托管 MCP 服务器（cockroachlabs.cloud/mcp）以此角色连接。授权边界 = 视图边界：
--   · 只授予 AnalyticsViews（v_*）的 SELECT，不授予任何基表
--   · 因此代理读不到 memories.content 全文、embedding、messages 原文
--     （v_top_memories / v_cold_memories 只暴露 left(content, 60) 预览）
--   · audit_log 不授权 —— 代理无法读取、更无法抹除自身访问痕迹
--
-- 运维执行（对托管集群）：
--   ccloud cluster sql <cluster> --file mcp_readonly_role.sql
-- 本地：
--   psql "$DATABASE_URL" -f mcp_readonly_role.sql
-- ============================================================================

CREATE ROLE IF NOT EXISTS recall_analyst;

-- 必须显式授予 schema USAGE，否则视图 SELECT 也无法解析
GRANT USAGE ON SCHEMA public TO recall_analyst;

-- A1/A3 延迟与命中率
GRANT SELECT ON v_retrievals      TO recall_analyst;
GRANT SELECT ON v_latency_daily   TO recall_analyst;
GRANT SELECT ON v_hit_rate_daily  TO recall_analyst;
-- A2 采纳漏斗
GRANT SELECT ON v_adoption_funnel TO recall_analyst;
-- A4 去重效率
GRANT SELECT ON v_dedup_daily     TO recall_analyst;
-- A5 Top 记忆（仅 60 字预览）
GRANT SELECT ON v_top_memories    TO recall_analyst;
-- A6 混合检索双路贡献
GRANT SELECT ON v_hybrid_paths    TO recall_analyst;
-- A8 记忆健康度
GRANT SELECT ON v_memory_health   TO recall_analyst;
-- A9 冷记忆回收候选（仅 60 字预览）
GRANT SELECT ON v_cold_memories   TO recall_analyst;
-- A10 命中排名分布
GRANT SELECT ON v_rank_quality    TO recall_analyst;

-- 显式拒绝面（默认即无权限，此处仅作意图声明，勿授予）：
--   memories / messages / memory_usage_events / memory_links / users / audit_log
--   A7 memory_chain() 返回 content 全文，同样不授予 EXECUTE。

-- 校验：应恰好列出上述 10 个视图，且不含任何基表
SELECT table_name, privilege_type
FROM information_schema.role_table_grants
WHERE grantee = 'recall_analyst'
ORDER BY table_name;
