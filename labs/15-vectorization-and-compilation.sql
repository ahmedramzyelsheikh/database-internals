-- =============================================================================
-- Lab 15 — Interpretation overhead, JIT compilation, tuple deforming, parallelism
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/15-vectorization-and-compilation.sql
-- Timings depend on your machine: compare the numbers WITHIN a run, not across machines.
-- =============================================================================
\pset pager off
SET client_min_messages = warning;
SET max_parallel_workers_per_gather = 0;
SELECT setseed(0.15);

\echo '=== 0. Helper: run a query and return its execution time (ms) ==='
CREATE OR REPLACE FUNCTION exec_ms(q text, runs int DEFAULT 3) RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE plan json; best numeric := NULL; t numeric;
BEGIN
    FOR i IN 1..runs LOOP                    -- best of N runs, to reduce noise
        EXECUTE 'EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) ' || q INTO plan;
        t := (plan -> 0 ->> 'Execution Time')::numeric;
        best := least(coalesce(best, t), t);
    END LOOP;
    RETURN round(best, 1);
END $$;

-- Returns the JIT section of the plan (NULL if JIT was not used)
CREATE OR REPLACE FUNCTION jit_info(q text) RETURNS json
LANGUAGE plpgsql AS $$
DECLARE plan json;
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) ' || q INTO plan;
    RETURN plan -> 0 -> 'JIT';
END $$;

DROP TABLE IF EXISTS v_data;
CREATE TABLE v_data AS
SELECT g AS id, random() AS a, random() AS b, random() AS c, random() AS d,
       (random() * 1000)::int AS k
FROM   generate_series(1, 2000000) g;
VACUUM ANALYZE v_data;
SELECT pg_size_pretty(pg_relation_size('v_data')) AS size, pg_jit_available() AS jit_available;

\echo '=== 1. The cost of interpretation: more operators per tuple => more time ==='
SET jit = off;
SELECT ops, ms, round(ms * 1e6 / 2000000, 1) AS ns_per_tuple
FROM (VALUES
    (0,  exec_ms('SELECT count(*) FROM v_data')),
    (1,  exec_ms('SELECT sum(a) FROM v_data')),
    (4,  exec_ms('SELECT sum(a + b * c - d) FROM v_data')),
    (12, exec_ms('SELECT sum((a + b) * (c - d) / (a + 1) + (b * c) - (d / (b + 1)) + a * a - b * b + c) FROM v_data'))
) AS t(ops, ms);
-- Each operator is a step of PostgreSQL's expression interpreter (ExprState, computed-goto dispatch).

\echo '=== 2. JIT: compile the expression and tuple deforming with LLVM ==='
-- force JIT (normally only above jit_above_cost = 100000)
SET jit = on; SET jit_above_cost = 0; SET jit_inline_above_cost = 0; SET jit_optimize_above_cost = 0;

SELECT 'jit off' AS mode,
       (SELECT exec_ms($q$SELECT sum((a + b) * (c - d) / (a + 1) + (b * c) - (d / (b + 1)) + a * a - b * b + c) FROM v_data$q$)
        FROM (SELECT set_config('jit', 'off', false)) s) AS ms
UNION ALL
SELECT 'jit on (inline + optimize)',
       (SELECT exec_ms($q$SELECT sum((a + b) * (c - d) / (a + 1) + (b * c) - (d / (b + 1)) + a * a - b * b + c) FROM v_data$q$)
        FROM (SELECT set_config('jit', 'on', false)) s);

-- What did the JIT do, and how long did compilation take?
SELECT j ->> 'Functions' AS functions_compiled,
       j -> 'Options'    AS options,
       round((j -> 'Timing' -> 'Generation' ->> 'Total')::numeric, 1) AS generation_ms,
       round((j -> 'Timing' ->> 'Inlining')::numeric, 1)              AS inlining_ms,
       round((j -> 'Timing' ->> 'Optimization')::numeric, 1)          AS optimization_ms,
       round((j -> 'Timing' ->> 'Emission')::numeric, 1)              AS emission_ms
FROM   jit_info($q$SELECT sum((a + b) * (c - d) / (a + 1) + (b * c) - (d / (b + 1)) + a * a - b * b + c) FROM v_data$q$) AS j;

\echo '=== 3. Compile latency: for a SHORT query, JIT makes things slower ==='
SELECT 'jit off' AS mode,
       (SELECT exec_ms('SELECT sum(a * b + c) FROM v_data WHERE id <= 2000')
        FROM (SELECT set_config('jit', 'off', false)) s) AS ms
UNION ALL
SELECT 'jit on, forced',
       (SELECT exec_ms('SELECT sum(a * b + c) FROM v_data WHERE id <= 2000')
        FROM (SELECT set_config('jit', 'on', false)) s);
-- => this is why the default thresholds only JIT plans whose estimated cost is large.
RESET jit_above_cost; RESET jit_inline_above_cost; RESET jit_optimize_above_cost;

\echo '=== 4. Tuple deforming: the executor walks the row to reach column N ==='
DROP TABLE IF EXISTS wide60;
SELECT 'CREATE TABLE wide60 AS SELECT g AS c1, '
    || string_agg('(g % ' || i || ')::int AS c' || i, ', ' ORDER BY i)
    || ' FROM generate_series(1, 1000000) g'
FROM   generate_series(2, 60) i \gexec
VACUUM ANALYZE wide60;

SET jit = off;
SELECT 'first column, jit off' AS case_, exec_ms('SELECT sum(c1) FROM wide60') AS ms
UNION ALL SELECT 'last column, jit off', exec_ms('SELECT sum(c60) FROM wide60');
SET jit = on; SET jit_above_cost = 0; SET jit_inline_above_cost = 0; SET jit_optimize_above_cost = 0;
-- Execution time INCLUDES compilation.  Compiling an optimized deformer for 60 columns has a fixed
-- cost that 1M rows may not amortize, so split total time into compile + run:
WITH t AS (SELECT exec_ms('SELECT sum(c60) FROM wide60') AS total_ms),
     j AS (SELECT round((jit_info('SELECT sum(c60) FROM wide60') -> 'Timing' ->> 'Total')::numeric, 1) AS compile_ms)
SELECT 'last column, jit on (compiled deforming)' AS case_, total_ms, compile_ms,
       total_ms - compile_ms AS run_ms_without_compile
FROM   t, j;
-- Typically run_ms < the "jit off" time (faster deforming) but compile_ms eats the gain:
-- JIT pays off only for long scans, which is exactly what the cost thresholds encode.
RESET jit_above_cost; RESET jit_inline_above_cost; RESET jit_optimize_above_cost; SET jit = off;
-- Row stores must "deform" every column before the one you need; column stores never do.

\echo '=== 5. Branch prediction: same filter, sorted vs shuffled input ==='
DROP TABLE IF EXISTS v_sorted, v_shuffled;
CREATE TABLE v_sorted   AS SELECT a FROM v_data ORDER BY a;
CREATE TABLE v_shuffled AS SELECT a FROM v_data ORDER BY random();
VACUUM ANALYZE v_sorted, v_shuffled;
SELECT 'sorted (predictable branch)' AS input, exec_ms('SELECT count(*) FROM v_sorted WHERE a < 0.5') AS ms
UNION ALL
SELECT 'shuffled (50% mispredicted)', exec_ms('SELECT count(*) FROM v_shuffled WHERE a < 0.5');
-- In PostgreSQL the interpreter overhead hides much of the effect; in a vectorized engine
-- the same experiment typically shows a 2-5x gap unless the primitive is branch-free.

\echo '=== 6. Parallel scaling and work distribution ==='
SET parallel_setup_cost = 0; SET parallel_tuple_cost = 0; SET min_parallel_table_scan_size = 0;
SELECT workers,
       (SELECT exec_ms('SELECT sum(a * b + c * d) FROM v_data')
        FROM (SELECT set_config('max_parallel_workers_per_gather', workers::text, false)) s) AS ms
FROM   unnest(ARRAY[0, 1, 2, 4]) AS workers;

-- Blocks are handed out dynamically in chunks, so the leader and the workers share the work
SET max_parallel_workers_per_gather = 4;
EXPLAIN (ANALYZE, VERBOSE, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT sum(a * b + c * d) FROM v_data;

RESET parallel_setup_cost; RESET parallel_tuple_cost; RESET min_parallel_table_scan_size;
SET max_parallel_workers_per_gather = 0;
\echo '=== Done. ==='
