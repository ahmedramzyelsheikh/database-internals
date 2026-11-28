-- =============================================================================
-- Lab 18 — Database cracking, a learned index (RMI) in SQL, filter space,
--          Roaring containers, lossy TID bitmaps
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/18-adaptive-and-learned-indexes.sql
-- =============================================================================
\pset pager off
SET client_min_messages = warning;
SET max_parallel_workers_per_gather = 0;
SELECT setseed(0.18);

\echo '=== 1. Database cracking: the index is built by the queries themselves ==='
DROP TABLE IF EXISTS crack_data, cracks, crack_log;
CREATE TABLE crack_data AS SELECT (random() * 1000000)::int AS v FROM generate_series(1, 1000000);
CREATE INDEX ON crack_data (v);      -- only used to COUNT piece sizes quickly (the cost model)
ANALYZE crack_data;
CREATE TABLE cracks (b int PRIMARY KEY);         -- the cracker index: known piece boundaries
CREATE TABLE crack_log (q int, touched bigint);  -- elements a cracking query must reorganize

-- Cost model: a range query [lo, hi) touches (and partitions) only the pieces that contain
-- its two bounds; afterwards both bounds are boundaries, so future queries touch less.
CREATE OR REPLACE FUNCTION piece_size(x int) RETURNS bigint LANGUAGE sql AS $$
    SELECT count(*) FROM crack_data
    WHERE  v >= coalesce((SELECT max(b) FROM cracks WHERE b <= x), -1)
      AND  v <  coalesce((SELECT min(b) FROM cracks WHERE b >  x), 2000000)
$$;

DO $$
DECLARE lo int; hi int; t bigint;
BEGIN
    FOR q IN 1..200 LOOP
        lo := (random() * 990000)::int;  hi := lo + 10000;          -- 1% selectivity
        t  := piece_size(lo);
        -- the upper bound costs extra only if it lies in a different piece
        IF coalesce((SELECT min(b) FROM cracks WHERE b > lo), 2000000) <= hi THEN
            t := t + piece_size(hi);
        END IF;
        INSERT INTO crack_log VALUES (q, t);
        INSERT INTO cracks VALUES (lo), (hi) ON CONFLICT DO NOTHING;
    END LOOP;
END $$;

SELECT CASE WHEN q = 1 THEN '1' WHEN q <= 10 THEN '2-10' WHEN q <= 50 THEN '11-50'
            WHEN q <= 100 THEN '51-100' ELSE '101-200' END AS queries,
       round(avg(touched)) AS avg_elements_touched,
       1000000            AS full_scan_cost
FROM   crack_log GROUP BY 1 ORDER BY min(q);

SELECT sum(touched)                         AS cracking_total_200_queries,
       200 * 1000000::bigint                AS scanning_total_200_queries,
       round(1000000 * log(2, 1000000))     AS sort_upfront_cost_n_log_n
FROM   crack_log;
-- Cracking never pays the full sort, yet per-query cost falls by orders of magnitude.

\echo '=== 2. A learned index: predict a key position from a model of the CDF ==='
DROP TABLE IF EXISTS li_keys;
-- skewed keys (log-normal): hard for a single straight line
CREATE TABLE li_keys AS
SELECT key, row_number() OVER (ORDER BY key) - 1 AS pos
FROM  (SELECT DISTINCT (exp(random_normal(0, 1)) * 1000000)::bigint AS key
       FROM generate_series(1, 1000000)) k;
ANALYZE li_keys;
SELECT count(*) AS n_keys, min(key), max(key) FROM li_keys;

-- (a) ONE linear model over all keys
-- (predictions are clamped to the valid range [0, n-1], as a real index would do)
WITH m AS (SELECT regr_slope(pos, key) AS a, regr_intercept(pos, key) AS b, count(*) AS n FROM li_keys),
     p AS (SELECT pos, least(n - 1, greatest(0, round(m.a * key + m.b))) AS pred FROM li_keys, m)
SELECT 'single linear model' AS model,
       max(abs(pred - pos))         AS max_error,
       round(avg(abs(pred - pos)))  AS avg_error
FROM   p;

-- (b) Two-stage RMI: the ROOT model routes each key to one of 1000 leaf models
DROP TABLE IF EXISTS li_routed, li_leaves;
CREATE TABLE li_routed AS
WITH root AS (SELECT regr_slope(pos, key) AS a, regr_intercept(pos, key) AS b,
                     count(*) AS n FROM li_keys)
SELECT k.key, k.pos,
       least(999, greatest(0, floor((r.a * k.key + r.b) * 1000.0 / r.n)))::int AS leaf
FROM   li_keys k, root r;

CREATE TABLE li_leaves AS
SELECT leaf, coalesce(regr_slope(pos, key), 0) AS a,
       coalesce(regr_intercept(pos, key), avg(pos)) AS b, count(*) AS n_keys
FROM   li_routed GROUP BY leaf;

-- Each leaf stores its own max error: lookup = predict, then binary-search [pos-err, pos+err]
WITH e AS (
    SELECT r.leaf, abs(round(l.a * r.key + l.b) - r.pos) AS err
    FROM   li_routed r JOIN li_leaves l USING (leaf)
), per_leaf AS (SELECT leaf, max(err) AS max_err FROM e GROUP BY leaf)
SELECT 'RMI: root + 1000 leaves' AS model,
       (SELECT max(err) FROM e)              AS max_error,
       (SELECT round(avg(err)) FROM e)       AS avg_error,
       (SELECT round(avg(ceil(log(2::numeric, (2 * p.max_err + 2)::numeric))), 1)
        FROM e JOIN per_leaf p USING (leaf)) AS avg_last_mile_comparisons,
       (SELECT ceil(log(2::numeric, count(*)::numeric)) FROM li_keys) AS binary_search_comparisons,
       (SELECT count(*) * 16 FROM li_leaves) AS model_bytes;
-- 1000 leaves x (slope, intercept) = 16 KB of "index" for 1M keys; a B-tree on the same keys:
CREATE INDEX li_keys_btree ON li_keys (key);
SELECT pg_size_pretty(pg_relation_size('li_keys_btree')) AS btree_size;

\echo '=== 3. Filter space: bits per key at a target false-positive rate ==='
SELECT eps AS false_positive_rate,
       round(log(2, 1 / eps), 2)                  AS lower_bound,
       round(1.44 * log(2, 1 / eps), 2)           AS bloom,
       round((log(2, 1 / eps) + 3) / 0.955, 2)    AS cuckoo_b4,
       round(1.23 * log(2, 1 / eps), 2)           AS xor,
       round(1.08 * log(2, 1 / eps), 2)           AS ribbon_approx
FROM   unnest(ARRAY[0.01, 0.001, 0.0001]) eps;

\echo '=== 4. Roaring bitmaps: pick the cheapest container per 2^16 chunk ==='
DROP TABLE IF EXISTS rb_sets;
CREATE TABLE rb_sets AS
SELECT 'sparse: 10k random ints in 0..2^24' AS set_name, v
FROM  (SELECT DISTINCT (random() * 16777215)::int AS v FROM generate_series(1, 10000)) s
UNION ALL
SELECT 'dense: every 2nd int in 0..2^20', g FROM generate_series(0, 1048575, 2) g
UNION ALL
SELECT 'clustered: 50 runs of 1000 ints', r * 100000 + i FROM generate_series(0, 49) r, generate_series(0, 999) i;

WITH chunks AS (
    SELECT set_name, v >> 16 AS chunk, count(*) AS card,
           count(*) FILTER (WHERE gap) AS runs
    FROM  (SELECT set_name, v,
                  v - lag(v) OVER (PARTITION BY set_name, v >> 16 ORDER BY v) IS DISTINCT FROM 1 AS gap
           FROM   rb_sets) x
    GROUP BY set_name, v >> 16
), sized AS (
    SELECT set_name, card, 2 * card AS array_bytes, 8192 AS bitmap_bytes, 2 + 4 * runs AS run_bytes
    FROM   chunks
)
SELECT set_name, sum(card) AS elements, count(*) AS chunks,
       count(*) FILTER (WHERE array_bytes <= least(bitmap_bytes, run_bytes)) AS array_containers,
       count(*) FILTER (WHERE bitmap_bytes < least(array_bytes, run_bytes)) AS bitmap_containers,
       count(*) FILTER (WHERE run_bytes < least(array_bytes, bitmap_bytes)) AS run_containers,
       pg_size_pretty(sum(least(array_bytes, bitmap_bytes, run_bytes))) AS roaring_size,
       pg_size_pretty(sum(card) * 4)                                    AS int32_list_size
FROM   sized GROUP BY set_name ORDER BY set_name;

\echo '=== 5. PostgreSQL TID bitmaps: BitmapAnd, and going lossy ==='
DROP TABLE IF EXISTS bm;
CREATE TABLE bm AS SELECT (random() * 99)::int AS a, (random() * 99)::int AS b, g AS pad
FROM   generate_series(1, 2000000) g;
CREATE INDEX ON bm (a); CREATE INDEX ON bm (b);
VACUUM ANALYZE bm;

SET enable_seqscan = off;
SET work_mem = '64MB';      -- bitmap fits: one bit per TID ("exact" heap blocks)
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF) SELECT count(*) FROM bm WHERE a < 10 AND b < 10;

SET work_mem = '64kB';      -- too small: the bitmap keeps one bit per PAGE ("lossy"), so every
                            -- row on those pages must be rechecked
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF) SELECT count(*) FROM bm WHERE a < 10 AND b < 10;
RESET work_mem; RESET enable_seqscan;

\echo '=== Done. ==='
