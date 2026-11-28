-- =============================================================================
-- Lab 19 — fsync cost, the memory hierarchy without I/O, shared memory & memory
--          contexts, huge pages and AIO settings, durable vs "in-memory" ingestion
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/19-modern-hardware-and-in-memory-databases.sql
-- Section 1 needs superuser + the pg_test_fsync binary on the server's PATH (true in the Docker image).
-- =============================================================================
\pset pager off
SET client_min_messages = warning;
SET max_parallel_workers_per_gather = 0;
SET jit = off;
SELECT setseed(0.19);

CREATE OR REPLACE FUNCTION exec_ms(q text, runs int DEFAULT 3) RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE plan json; best numeric; t numeric;
BEGIN
    FOR i IN 1..runs LOOP
        EXECUTE 'EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) ' || q INTO plan;
        t := (plan -> 0 ->> 'Execution Time')::numeric;
        best := least(coalesce(best, t), t);
    END LOOP;
    RETURN round(best, 1);
END $$;

\echo '=== 1. What does durability cost on THIS storage? (pg_test_fsync) ==='
DROP TABLE IF EXISTS fsync_test;
CREATE TABLE fsync_test (line text);
COPY fsync_test FROM PROGRAM 'pg_test_fsync -s 1 -f /tmp/pg_test_fsync.out 2>&1';
-- the three sync methods for ONE 8 kB write, and the non-synced write at the very end
WITH l AS (SELECT row_number() OVER () AS n, line FROM fsync_test)
SELECT trim(line) AS result FROM l
WHERE  (line ~ 'ops/sec' AND n < (SELECT min(n) FROM l WHERE line ~ 'two 8kB writes'))
   OR   n = (SELECT max(n) FROM l WHERE line ~ 'ops/sec')
ORDER  BY n;
-- A synced 8 kB write costs ~1000x more than a buffered one.  That ratio is why commit
-- throughput is bounded by fsyncs/second unless commits are batched (group commit).

\echo '=== 2. The memory hierarchy with ZERO disk I/O: sequential vs random access ==='
DROP TABLE IF EXISTS mh_seq, mh_rnd;
CREATE TABLE mh_seq AS SELECT g AS k, md5(g::text) AS pad FROM generate_series(1, 1000000) g;          -- heap order = key order
CREATE TABLE mh_rnd AS SELECT g AS k, md5(g::text) AS pad FROM generate_series(1, 1000000) g ORDER BY random(); -- shuffled heap
CREATE INDEX ON mh_seq (k); CREATE INDEX ON mh_rnd (k);
VACUUM ANALYZE mh_seq, mh_rnd;
SELECT pg_prewarm('mh_seq'), pg_prewarm('mh_rnd'), pg_prewarm('mh_seq_k_idx'), pg_prewarm('mh_rnd_k_idx');

SET enable_bitmapscan = off; SET enable_seqscan = off;
SELECT 'index scan, heap in key order (sequential memory access)' AS access,
       exec_ms('SELECT count(pad) FROM mh_seq WHERE k <= 300000') AS ms
UNION ALL
SELECT 'index scan, shuffled heap (random memory access)',
       exec_ms('SELECT count(pad) FROM mh_rnd WHERE k <= 300000');
-- Both read only shared buffers ("shared hit", no "read"), yet the shuffled version jumps
-- between ~8300 pages, pinning one per row: each row is a likely CPU cache and TLB miss.
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT count(pad) FROM mh_rnd WHERE k <= 300000;
RESET enable_bitmapscan; RESET enable_seqscan;

\echo '=== 3. Where the memory goes: shared memory and per-backend memory contexts ==='
SELECT name, pg_size_pretty(allocated_size) AS size
FROM   pg_shmem_allocations ORDER BY allocated_size DESC LIMIT 8;

SELECT name, level, pg_size_pretty(total_bytes) AS total, pg_size_pretty(used_bytes) AS used
FROM   pg_backend_memory_contexts ORDER BY total_bytes DESC LIMIT 8;

\echo '=== 4. Huge pages, asynchronous I/O and I/O combining ==='
SELECT name, setting, unit, short_desc FROM pg_settings
WHERE  name IN ('huge_pages', 'huge_pages_status', 'shared_memory_size', 'shared_memory_size_in_huge_pages',
                'io_method', 'io_workers', 'io_combine_limit', 'effective_io_concurrency')
ORDER  BY name;

-- Cold sequential scan (buffers evicted from shared_buffers; the OS page cache may still hold
-- the file, so this mostly measures the syscall path) with I/O combining on vs off
SELECT * FROM pg_buffercache_evict_relation('mh_seq');
SET io_combine_limit = 1;
SELECT 'io_combine_limit = 1 (8 kB per read)' AS reads,
       exec_ms('SELECT count(*) FROM mh_seq', 1) AS ms_first_run_cold;
SELECT * FROM pg_buffercache_evict_relation('mh_seq');
SET io_combine_limit = 16;
SELECT 'io_combine_limit = 16 (128 kB per read)' AS reads,
       exec_ms('SELECT count(*) FROM mh_seq', 1) AS ms_first_run_cold;
RESET io_combine_limit;

-- How many read operations were issued vs blocks read (combining = fewer, larger reads)
SELECT backend_type, context, reads, pg_size_pretty(round(read_bytes / greatest(reads, 1))) AS avg_bytes_per_read
FROM   pg_stat_io
WHERE  backend_type = 'client backend' AND object = 'relation' AND reads > 0
ORDER  BY context;

\echo '=== 5. The main-memory trade-off: durable vs unlogged ingestion ==='
DROP TABLE IF EXISTS ingest_logged, ingest_unlogged;
CREATE TABLE ingest_logged (id int, payload text);
CREATE UNLOGGED TABLE ingest_unlogged (id int, payload text);

SELECT 'logged + WAL (durable, replicated)' AS table_kind,
       exec_ms('INSERT INTO ingest_logged SELECT g, md5(g::text) FROM generate_series(1, 300000) g', 1) AS ms
UNION ALL
SELECT 'unlogged (no WAL: lost on crash)',
       exec_ms('INSERT INTO ingest_unlogged SELECT g, md5(g::text) FROM generate_series(1, 300000) g', 1);
-- Main-memory systems keep the speed AND durability by logging less (command logging,
-- logical redo, no dirty-page recovery) rather than not logging at all.

\echo '=== Done. ==='
