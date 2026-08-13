# Recall — a persistent-memory agent on CockroachDB × AWS

Recall is an agent application where **memory is a first-class citizen**: every
conversation turn retrieves long-term memories through a single hybrid-retrieval
SQL statement, and every turn writes new memories back — deduplicated, versioned,
and traceable — all inside one CockroachDB database. No external vector store,
no external search engine.

## Why

Agents moving into production need memory that never runs out. Traditional
databases are optimized for human-scale reads and writes; agent systems write
continuously and need memory that survives regions, failures, and scale with
zero data loss. CockroachDB is the system of record for that memory:
globally distributed, always on, PostgreSQL-compatible.

## Architecture

The implementation follows `infra_v2.txt` (OPM object-process model, Graphviz DOT):

- **SD1 — memory lifecycle**: `P1 send → P2 embed → P3 hybrid recall → P4 prompt
  assembly → P5 streaming reply → P6 extract → P7 dedup/merge → P8 embed & store`
  (single transaction).
- **SD2 — conversation control**: anonymous sessions, threads, memory browser CRUD.
- **SD3 — deployment & compliance**: AWS Lambda/S3 targets, ccloud CLI ops,
  read-only MCP access with audit log, and the analytics layer (P16).

### Hybrid retrieval in one SQL statement (the core demo)

`recall()` in `schema_v2.sql` fuses two ranked lists in a single query:

1. **Vector path** — distributed ANN (`embedding <=> q_vec`); on CockroachDB the
   prefilter predicates are pushed into the inverted index.
2. **Keyword path** — character bigram containment + `pg_trgm` similarity, which
   works well for both English and CJK text without tokenizers.
3. **Fusion** — Reciprocal Rank Fusion (k=60). RRF uses ranks instead of raw
   scores, so cosine distance and trigram similarity scales never need manual
   calibration. `alpha` weights the two paths.

### Memory write path with real SQL engineering

- `uq_mem_dedup` — expression unique index (`md5` of trimmed, whitespace-collapsed,
  lowercased content per user+kind): exact duplicates are rejected by
  `INSERT ... ON CONFLICT DO NOTHING`, no application-side locking. Verified on
  CockroachDB: leading/trailing and internal whitespace variants both collapse to
  one row.
- Near-duplicate detection by vector distance; `supersede_memory()` writes a
  `memory_links` edge (`supersedes`), flips the old row's status, and bumps the
  version — old memories are never deleted, so evolution is fully traceable
  (see recursive-CTE query A7 in `analytics_queries.sql`).
- `memory_usage_events` — an append-only event stream (fact table) recorded on
  every retrieval: ranks, fused score, latency, outcome. Star-schema analytics
  (A1–A10) run read-only through the hosted MCP server.

## Hackathon requirements coverage

**CockroachDB tools (4/4):**

| Tool | How it is used |
|---|---|
| Distributed vector index | `CREATE VECTOR INDEX` on `memories.embedding`; ANN prefiltered by `user_id`/`status` (schema + `recall()`). |
| Managed MCP server | `.mcp.json` exposes A1–A10 as ten `v_*` views over a read-only Postgres MCP server. It connects as `recall_analyst` (`mcp_readonly_role.sql`), which holds `SELECT` on those views only — base tables, `audit_log`, and `memory_chain()` are denied. Every analytics read writes to `audit_log`. |
| ccloud CLI | `./deploy.sh provision` wraps `ccloud cluster ls/create --output json` for provisioning and connection-string retrieval. |
| Agent Skills Repo | `skills/memory-analytics/` — reads the analytics views over the MCP channel, including the grain and filter pitfalls of `v_retrievals`, `v_rank_quality`, and `v_dedup_daily`. |

**AWS services:** Lambda (`./deploy.sh backend` builds and pushes the container
image; `app/lambda_handler.py` adapts FastAPI via Mangum with `lifespan="off"`,
initialising the pool once at cold start), S3
(`./deploy.sh frontend` syncs the static bundle), Bedrock (Claude + Titan Text
Embeddings V2, 1024-d — matches the schema). Providers are pluggable via
`MODEL_PROVIDER=mock|openai|bedrock`.

Cross-origin mode is not merely a URL swap. Setting `SERVE_FRONTEND=0` plus
`CORS_ORIGINS=https://<your-origin>` switches the session cookie to
`SameSite=None; Secure`, pins CORS to those exact origins with credentials
enabled, and drops the static mount so the API serves only `/api`. The frontend
picks up its API base from `window.RECALL_API_BASE` (injected into `config.js`
by `deploy.sh frontend`, which also orders it before `app.js`),
so the same bundle works same-origin locally and cross-origin from S3. See
"Known limitations" for what that requires of the origin.

## Quickstart (local)

```bash
# 1. CockroachDB (single node)
docker run -d --name recall-crdb -v recall-crdb-data:/cockroach/cockroach-data \
  -p 26257:26257 -p 8080:8080 cockroachdb/cockroach:latest-v25.1 \
  start-single-node --insecure
docker exec recall-crdb ./cockroach sql --insecure -e "CREATE DATABASE recall;"
psql "postgresql://root@localhost:26257/recall?sslmode=disable" -f schema_v2.sql

# 2. Backend + frontend
cd recall/backend
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
cp .env.example .env        # MODEL_PROVIDER=mock works with no API keys
.venv/bin/uvicorn app.main:app --port 8000
```

Open http://localhost:8000 — Chat, Memory Panel (live hits + writes per turn),
Memory Browser, and Analytics views.

For real models, set `MODEL_PROVIDER=openai` (any OpenAI-compatible gateway) or
`MODEL_PROVIDER=bedrock` in `.env`.

## Repository map

```
schema_v2.sql          # full DDL + recall()/supersede_memory()/memory_chain()
                       #   + audit_log + the ten v_* AnalyticsViews
analytics_queries.sql  # A1–A10 as ad-hoc SQL (the shipped form is the views)
mcp_readonly_role.sql  # recall_analyst: SELECT on v_* only (P15/P16 boundary)
.mcp.json              # MCP server wiring for the read-only analytics channel
skills/                # Agent Skills Repo (memory-analytics)
deploy.sh              # provision | schema | backend | frontend | all
infra_v2.txt           # OPM architecture (DOT)
recall/backend/        # FastAPI app (retrieval, memory pipeline, SSE API)
recall/frontend/       # chat UI + memory panel + browser + analytics
```

## Known limitations

- Local CRDB core builds do not support vector indexes; the statement is applied
  tolerantly and falls back to exact distance scans. On CockroachDB Cloud the
  distributed vector index is created and used.
- The mock provider keeps the pipeline runnable offline; semantic quality
  requires a real embedding model.
- `deploy.sh schema` classifies DDL failures rather than ignoring them: the
  vector index and a few re-run-only errors are tolerated, then it asserts the
  must-have objects (dedup index, ten views, `recall`, `memory_chain`,
  `audit_log`) exist and exits non-zero if any is missing. A silently skipped
  dedup index would disable duplicate rejection, so it is not tolerated.
- Cross-origin mode (`SERVE_FRONTEND=0` + `CORS_ORIGINS=…`) requires HTTPS on
  both origins, since `Secure` cookies are mandatory once `SameSite=None`.
  Plain-HTTP S3 website endpoints will not hold a session; front the bucket with
  CloudFront (or serve same-origin).
- Analytics reads are audited, but the audit log is append-only with no
  retention or export path yet.
- Streaming degrades under Mangum: API Gateway / ALB buffers the whole response,
  so SSE arrives in one chunk instead of token-by-token. Correct but not live.
  True streaming needs a Lambda Function URL with `InvokeMode=RESPONSE_STREAM`,
  which bypasses the ASGI bridge. Documented in `app/lambda_handler.py`.

## Status

Reviewed against `infra_v2.txt` (SD0–SD3) with codegraph. SD3 is built out; four
correctness defects found in the earlier layers are still open.

**Done — SD3 (P13/P14/P15/P16).** Every object the framework draws now has an
artifact: `app/lambda_handler.py` (Mangum, single entrypoint, pool built once at
cold start), `Dockerfile` on the Lambda 3.12 base image, `deploy.sh` with
`provision | schema | backend | frontend | all`, `.mcp.json` +
`mcp_readonly_role.sql`, `skills/memory-analytics/`, ten `CREATE VIEW`s for
A1–A10, and the `audit_log` table with its write path.

Verified: all ten views execute as the restricted `recall_analyst` role; both
serving modes were exercised (local keeps `SameSite=lax` and the static mount,
cross-origin flips to `SameSite=None; Secure` with exact-origin CORS and no
mount); `deploy.sh schema` was run against a real local CRDB v25.1.

Not verified: `provision`, `backend`, and `frontend` are syntax- and
logic-checked only — running them needs AWS and ccloud credentials.

**Open — correctness defects (fix before adding features).** These are cases
where the framework draws a capability the code does not deliver:

1. **Memory cannot be recalled across threads.** `recall()` scopes on
   `thread_id`, and both callers pass the current thread
   (`retrieval.py:31`, `routes.py:106`), so memory written in one thread is
   invisible in another — the core premise of SD1. Pass `None` on the read path.
2. **`uq_mem_dedup` likely never applied.** CockroachDB rejects expression
   `UNIQUE` *constraints*; it needs `CREATE UNIQUE INDEX … (expr)`. Bootstrap
   tolerates the failure, so `ON CONFLICT DO NOTHING` never fires, `action` is
   never `"skipped"`, and duplicates accumulate. `deploy.sh schema` now asserts
   this index, but the DDL in `schema_v2.sql` still needs correcting.
3. **`usage_outcome` only ever records `'hit'`.** `mark_outcome` has zero
   callers and `record_hits` returns early on empty, so `'miss'` is never
   written either. That zeroes the A2 adoption funnel, pins A3 hit rate at 100%,
   and empties A10. Emit `used_in_reply` after P5, and a `miss` row on zero hits.
4. **The "Retrievals" metric is the wrong grain.** `count(*)` over
   `memory_usage_events` counts one row per hit, inflating the count roughly
   `k`× and weighting p50/p95 toward high-hit turns. Add a shared
   `retrieval_id` per recall and aggregate on `count(DISTINCT retrieval_id)`.

**Open — smaller items.** P12 claims create/update but only archive/restore and
delete exist; editing content needs re-embedding plus a version bump. Hard
delete also contradicts the "memories are never deleted" claim that A7's
recursive CTE relies on — pick one (archive by default is the suggestion).
Dead code: `_nearest_existing`, `parse_json_block`, and the unused SQL
`upsert_memory()`. The SSE generator holds the whole write path, so a client
disconnect drops extraction, dedup, and the assistant message — move it to a
background task. Session cookie lacks `httponly`/`samesite` locally.
`EMBED_DIM` is configurable but the schema hardcodes `VECTOR(1024)`; validate at
startup. `memory_links` has no FK, so dangling edges dirty A7's chain. There are
no tests.
