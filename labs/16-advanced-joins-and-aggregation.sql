-- =============================================================================
-- Lab 16 — Triangle queries & the AGM bound, Bloom-filter joins in SQL, Memoize,
--          adaptive hash joins, ROLLUP/CUBE, shared window sorts, sampling
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/16-advanced-joins-and-aggregation.sql
-- =============================================================================
\pset pager off
SET client_min_messages = warning;
SET max_parallel_workers_per_gather = 0;
SELECT setseed(0.16);

\echo '=== 1. The triangle query: binary joins vs the AGM bound ==='
DROP TABLE IF EXISTS edges;
-- A graph with a few "hub" nodes (skew): hubs have huge fan-in/fan-out
CREATE TABLE edges AS
SELECT DISTINCT src, dst FROM (
    SELECT CASE WHEN random() < 0.3 THEN (random() * 20)::int ELSE (random() * 20000)::int END AS src,
           CASE WHEN random() < 0.3 THEN (random() * 20)::int ELSE (random() * 20000)::int END AS dst
    FROM   generate_series(1, 60000)
) e WHERE src <> dst;
CREATE INDEX ON edges (src, dst);
CREATE INDEX ON edges (dst, src);
ANALYZE edges;

SELECT count(*) AS n_edges, round(power(count(*), 1.5)) AS agm_bound_n_pow_1_5,
       count(*)::bigint * count(*) AS n_squared
FROM   edges;

-- Size of the FIRST binary join (all 2-hop paths r -> s): the intermediate result
SELECT count(*) AS two_hop_paths_intermediate
FROM   edges r JOIN edges s ON r.dst = s.src;

-- Final result: number of directed triangles (much smaller than the intermediate!)
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT count(*) FROM edges r
JOIN   edges s ON r.dst = s.src
JOIN   edges t ON s.dst = t.src AND t.dst = r.src;
-- Look at the "loops=" of the innermost index scan: it equals the number of 2-hop paths.
-- The binary plan does work proportional to that intermediate (~8M) to find ~32K triangles,
-- and on adversarial graphs it can need up to N^2.  A worst-case-optimal join (Leapfrog
-- Triejoin) intersects candidate values attribute by attribute and never exceeds the AGM
-- bound N^1.5, the largest possible OUTPUT of a triangle query on N edges.

\echo '=== 2. A Bloom filter in SQL, used for sideways information passing ==='
-- m bits, k = 3 hash functions derived from hashtext with different salts
DROP TABLE IF EXISTS bf_build, bf_probe;
CREATE TABLE bf_build AS SELECT (random() * 10000000)::int AS key FROM generate_series(1, 10000);  -- small, selective dimension
CREATE TABLE bf_probe AS SELECT (random() * 10000000)::int AS key, g AS payload FROM generate_series(1, 1000000) g;
ANALYZE bf_build, bf_probe;

\set m 95851
-- m = -n ln(p) / (ln 2)^2 for n = 10 000 keys and p = 1 % -> 95 851 bits (~12 KB), k = 7 optimal;
-- we use k = 3 to keep the SQL short (theory then predicts ~ 1.8 %).
CREATE OR REPLACE FUNCTION bf_pos(key int, salt int, m int) RETURNS int
LANGUAGE sql IMMUTABLE AS $$ SELECT (abs(hashtext(salt || ':' || key)::bigint) % m)::int $$;

DROP TABLE IF EXISTS bloom;
CREATE TABLE bloom AS
SELECT bit_or(set_bit(set_bit(set_bit(repeat('0', :m)::bit varying,
                bf_pos(key, 1, :m), 1), bf_pos(key, 2, :m), 1), bf_pos(key, 3, :m), 1)) AS bits
FROM   bf_build;

-- Probe-side rows that pass the filter = true matches + false positives
WITH f AS (SELECT bits FROM bloom),
     passed AS (
        SELECT p.key FROM bf_probe p, f
        WHERE  get_bit(f.bits, bf_pos(p.key, 1, :m)) = 1
          AND  get_bit(f.bits, bf_pos(p.key, 2, :m)) = 1
          AND  get_bit(f.bits, bf_pos(p.key, 3, :m)) = 1)
SELECT (SELECT count(*) FROM passed)                                        AS rows_passing_filter,
       (SELECT count(*) FROM bf_probe p WHERE p.key IN (SELECT key FROM bf_build)) AS true_matches,
       1000000                                                              AS probe_rows,
       round(100.0 * ((SELECT count(*) FROM passed)
                    - (SELECT count(*) FROM bf_probe p WHERE p.key IN (SELECT key FROM bf_build)))
                   / 1000000, 2)                                            AS measured_fp_pct,
       round(100 * power(1 - exp(-3.0 * 10000 / :m), 3), 2)                 AS theoretical_fp_pct;
-- 99% of the probe side is discarded by a 12 KB filter BEFORE the join, with zero false negatives.

\echo '=== 3. Memoize: caching the inner side of a parameterized nested loop ==='
DROP TABLE IF EXISTS m_orders, m_products;
CREATE TABLE m_products AS SELECT g AS id, 'product ' || g AS name FROM generate_series(1, 100000) g;
ALTER TABLE m_products ADD PRIMARY KEY (id);
CREATE TABLE m_orders AS SELECT g AS id, 1 + (g % 50) AS product_id FROM generate_series(1, 20000) g;  -- only 50 distinct keys
ANALYZE m_products, m_orders;

EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT count(p.name) FROM m_orders o JOIN m_products p ON p.id = o.product_id;
-- "Memoize ... Hits: 19950  Misses: 50": 50 index probes instead of 20000

SET enable_memoize = off;
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT count(p.name) FROM m_orders o JOIN m_products p ON p.id = o.product_id;
RESET enable_memoize;

\echo '=== 4. Hash join adapting at runtime, and a parallel hash join ==='
DROP TABLE IF EXISTS hj_big;
CREATE TABLE hj_big AS SELECT g AS id, md5(g::text) AS pad FROM generate_series(1, 1000000) g;
ANALYZE hj_big;

-- The planner thinks the build side is tiny (function with a misleading ROWS estimate)
CREATE OR REPLACE FUNCTION lying_series(n int) RETURNS SETOF int
LANGUAGE sql ROWS 10 AS $$ SELECT generate_series(1, n) $$;

SET work_mem = '1MB'; SET enable_nestloop = off; SET enable_mergejoin = off;
EXPLAIN (ANALYZE, COSTS ON, TIMING OFF, SUMMARY OFF)
SELECT count(*) FROM hj_big b JOIN (SELECT x, md5(x::text) AS pad FROM lying_series(300000) x) s ON s.x = b.id;
-- "Buckets: 65536 (originally 1024)  Batches: 8 (originally 1)": planned for 10 rows, got
-- 300000, so the executor grew the table and repartitioned to disk at runtime
RESET enable_nestloop; RESET enable_mergejoin;

-- Parallel hash join: workers build ONE shared hash table, then all probe it
SET max_parallel_workers_per_gather = 2; SET parallel_setup_cost = 0; SET parallel_tuple_cost = 0;
SET work_mem = '64MB';
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT count(*) FROM hj_big a JOIN hj_big b ON a.pad = b.pad;
RESET work_mem; RESET parallel_setup_cost; RESET parallel_tuple_cost;
SET max_parallel_workers_per_gather = 0;

\echo '=== 5. Multi-dimensional grouping and window functions ==='
DROP TABLE IF EXISTS sales16;
CREATE TABLE sales16 AS
SELECT (ARRAY['EG','SA','AE'])[1 + g % 3] AS country,
       (ARRAY['web','store'])[1 + g % 2]   AS channel,
       2024 + g % 3                         AS year,
       (g % 997)::numeric                   AS amount
FROM   generate_series(1, 300000) g;
ANALYZE sales16;

-- ROLLUP: (country, channel), (country), () in ONE pass
SELECT country, channel, sum(amount) AS total, grouping(country, channel) AS grouping_bits
FROM   sales16 GROUP BY ROLLUP (country, channel) ORDER BY country NULLS LAST, channel NULLS LAST;

EXPLAIN (COSTS OFF)
SELECT country, channel, year, sum(amount) FROM sales16 GROUP BY CUBE (country, channel, year);
-- MixedAggregate: several hash tables (and/or sorts) filled during a single scan

-- Two windows with the same PARTITION BY / ORDER BY share ONE sort; a third, different one needs another
EXPLAIN (COSTS OFF)
SELECT country, year, amount,
       sum(amount) OVER (PARTITION BY country ORDER BY year)                  AS running_sum,
       avg(amount) OVER (PARTITION BY country ORDER BY year)                  AS running_avg,
       rank()      OVER (PARTITION BY channel ORDER BY amount DESC)           AS rank_in_channel
FROM   sales16;

\echo '=== 6. Approximate aggregation by sampling ==='
SELECT 'exact'                      AS method, sum(amount) AS total, count(DISTINCT amount) AS distinct_amounts
FROM   sales16
UNION ALL
SELECT 'BERNOULLI 1% x 100', sum(amount) * 100, NULL FROM sales16 TABLESAMPLE BERNOULLI (1) REPEATABLE (42)
UNION ALL
SELECT 'SYSTEM 1% x 100 (block sample)', sum(amount) * 100, NULL FROM sales16 TABLESAMPLE SYSTEM (1) REPEATABLE (42);
-- BERNOULLI samples rows (unbiased, reads every page); SYSTEM samples whole pages (fast, but
-- correlated rows on a page increase the error).  Sketches like HyperLogLog do the same for COUNT(DISTINCT).

\echo '=== Done. ==='
