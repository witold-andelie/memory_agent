---
name: memory-analytics
description: Query Recall's memory-system analytics over the read-only MCP channel — hit rate, adoption funnel, retrieval latency, supersession rate, memory health, cold/top memories, hybrid retrieval paths, RRF rank quality. Use when asked how the memory layer is performing, whether recalled memories actually get used, which memories are stale, or to interpret any v_* analytics view.
---

# Memory analytics (read-only)

Answers questions about how Recall's memory layer behaves in production.
All data comes through the `recall-analytics` MCP server, which connects as
the `recall_analyst` role.

## What you can and cannot see

You have `SELECT` on exactly ten `v_*` views. You have **no** access to
`memories`, `messages`, `memory_usage_events`, `audit_log`, or
`memory_chain()`.

Two views do expose truncated memory text: `v_cold_memories.preview` and
`v_top_memories.content_preview` / `.source_message_preview` (60 chars).
Treat these as identifiers for triage, not as content to quote back or
summarize — they are user memories.

## The views and their grain

| View | Grain | Key columns |
|---|---|---|
| `v_retrievals` | one row per retrieval | `retrieval_id, created_at, latency_ms, is_miss, user_id` |
| `v_adoption_funnel` | user × kind | `hits, adopted, adoption_pct` |
| `v_hit_rate_daily` | day (all users) | `hits, retrievals, hit_rate_pct, dod_delta_pp` |
| `v_latency_daily` | day (all users) | `retrievals, avg_ms, p50_ms, p95_ms, p99_ms` |
| `v_dedup_daily` | day (all users) | `memories_written, superseded, link_events, dedup_rate_pct` |
| `v_memory_health` | user (by `handle`) | `total_memories, active, preferences, lifetime_hits, last_recall, freshness` |
| `v_top_memories` | memory | `rnk, hits, last_hit, user_id, kind` |
| `v_cold_memories` | memory | `id, user_id, kind, confidence, hit_count, last_used_at` |
| `v_hybrid_paths` | **single aggregate row, last 7 days** | `total, vec_only, kw_only, both_paths, avg_fused` |
| `v_rank_quality` | rank bucket | `rank_bucket, adopted_events, pct` |

Scoping: `v_retrievals`, `v_adoption_funnel`, `v_top_memories` and
`v_cold_memories` carry `user_id`; `v_memory_health` identifies users by
`handle`. The three daily views and `v_hybrid_paths` are **platform-wide with
no user column** — never present them as one user's numbers.

## Counting rule that matters

`v_retrievals` is one row per *retrieval*, not per hit. A single recall
returns up to k memories, so counting hit-level rows overstates retrieval
volume roughly k-fold and skews percentiles toward high-hit turns. For "how
many retrievals" and any latency percentile, use `v_retrievals` (or
`v_latency_daily`, which is built on that grain).

## Reading the funnel

`hits` counts events in `('hit','ignored','used_in_reply')`; `adopted` counts
only `used_in_reply`. So `adoption_pct` is *adopted / surfaced* — a relevance
measure, not a retrieval-quality one. For retrieval quality use
`v_hit_rate_daily` (derived from the `is_miss` flag on retrievals) and
`v_hybrid_paths`: if nearly everything is `vec_only`, the lexical side isn't
contributing.

Diagnose the two gaps differently. Low hit rate means the right memories
aren't being surfaced. Healthy hits with low adoption means they're surfaced
but unused — cross-check `v_rank_quality`.

If adoption is exactly 0 while hits look healthy, suspect the
`used_in_reply` write path rather than concluding the memories are useless —
say which you're claiming.

## Two views that are narrower than their names suggest

**`v_rank_quality` is filtered to `outcome = 'used_in_reply'`.** Rows are
adopted events bucketed by best rank (`top1` / `top3` / `below_top3`), and
`pct` sums to 100% *within adopted events*. It shows where adopted memories
ranked; it cannot tell you whether high-ranked memories get adopted more
often, because unadopted ones aren't in it.

**`v_dedup_daily` measures supersession, not exact-duplicate rejection.**
`superseded` counts memories whose status became `superseded`, and
`dedup_rate_pct` is `superseded / memories_written`. Exact normalized
duplicates are rejected by a unique index *before* a row exists, so they
appear nowhere in this view — a low rate here is not evidence that dedup is
broken. `link_events` counts `supersedes`/`duplicates` edges.

Note dedup is normalized-exact, not semantic: the same fact phrased
differently produces two rows. (Extraction canonicalizes to English, so
cross-language restatements of one fact should collapse.)

## Practice

Start from the narrowest view that answers the question. State the grain you
counted ("42 retrievals over 7 days") and whether it's one user or
platform-wide. Percentages need their denominator: "31% adoption (13 of 42
surfaced)". `v_hybrid_paths` is always a 7-day window — don't describe it as
all-time.
