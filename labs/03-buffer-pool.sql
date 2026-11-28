-- =============================================================================
-- Lab 03 — The buffer pool (shared_buffers)
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/03-buffer-pool.sql
-- Needs: pg_buffercache (PG18 for pg_buffercache_evict_relation), pg_prewarm
-- =============================================================================
\pset pager off
SET client_min_messages = warning;

\echo '=== 1. How big is the pool? ==='
SELECT setting::bigint * 8192 / 1024 / 1024 AS shared_buffers_mb,
       setting                               AS frames
FROM   pg_settings WHERE name = 'shared_buffers';

-- A reusable view: which relations of this database occupy the pool right now?
CREATE OR REPLACE VIEW buffer_usage AS
SELECT c.relname,
       count(*)                                   AS buffers,
       pg_size_pretty(count(*) * 8192)            AS cached,
       count(*) FILTER (WHERE b.isdirty)          AS dirty,
       round(avg(b.usagecount), 2)                AS avg_usage,
       sum(b.pinning_backends)                    AS pins
FROM   pg_buffercache b
JOIN   pg_class c
       ON  b.relfilenode = pg_relation_filenode(c.oid)
       AND b.reldatabase IN (0, (SELECT oid FROM pg_database WHERE datname = current_database()))
GROUP  BY c.relname;

\echo '=== 2. Build a test table (~4.5 MB, fits comfortably in the pool) ==='
DROP TABLE IF EXISTS hot;
CREATE TABLE hot AS
SELECT g AS id, md5(g::text) AS payload FROM generate_series(1, 60000) g;
ALTER TABLE hot ADD PRIMARY KEY (id);
VACUUM ANALYZE hot;

SELECT pg_size_pretty(pg_relation_size('hot')) AS size,
       pg_relation_size('hot') / 8192          AS pages;

\echo '=== 3. Miss -> hit: evict the table, then read it twice ==='
SELECT * FROM pg_buffercache_evict_relation('hot');   -- PG18+

-- First run: "Buffers: shared read=N"  (misses -> read() from OS / disk)
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT count(*) FROM hot;

-- Second run: "Buffers: shared hit=N"  (served from shared_buffers)
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT count(*) FROM hot;

SELECT * FROM buffer_usage WHERE relname IN ('hot', 'hot_pkey');

\echo '=== 4. Usage counts (clock-sweep): hits raise the count, max 5 ==='
SELECT usagecount, count(*) AS buffers
FROM   pg_buffercache b
WHERE  b.relfilenode = pg_relation_filenode('hot')
GROUP  BY usagecount ORDER BY usagecount;

-- Touch the table a few more times
SELECT count(*) FROM hot;
SELECT count(*) FROM hot;
SELECT count(*) FROM hot;

SELECT usagecount, count(*) AS buffers
FROM   pg_buffercache b
WHERE  b.relfilenode = pg_relation_filenode('hot')
GROUP  BY usagecount ORDER BY usagecount;

\echo '=== 5. Index lookups only touch a few pages (root -> internal -> leaf -> heap) ==='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT * FROM hot WHERE id = 31337;

\echo '=== 6. Dirty pages and writing them back ==='
UPDATE hot SET payload = upper(payload) WHERE id <= 5000;
SELECT relname, buffers, dirty FROM buffer_usage WHERE relname = 'hot';

CHECKPOINT;    -- the checkpointer writes every dirty buffer
SELECT relname, buffers, dirty FROM buffer_usage WHERE relname = 'hot';

\echo '=== 7. Ring buffers protect the pool from one big sequential scan ==='
-- The table must exceed 1/4 of shared_buffers (128 MB default -> 32 MB).
DROP TABLE IF EXISTS big;
CREATE TABLE big AS
SELECT g AS id, repeat('x', 200) AS filler FROM generate_series(1, 300000) g;
SELECT pg_size_pretty(pg_relation_size('big')) AS big_size;

-- Important subtlety: the FIRST scan of freshly written rows sets "hint bits" and so
-- dirties every page.  A ring refuses to recycle a dirty buffer that would first need a
-- WAL flush and takes a fresh one from the main pool instead -- the ring "leaks".
-- So we set hint bits with VACUUM and write everything out with CHECKPOINT first.
VACUUM big;
CHECKPOINT;

SELECT * FROM pg_buffercache_evict_relation('big');
SELECT count(*) FROM big;   -- sequential scan through a small BULKREAD ring

-- Only ~1% of "big" stayed in the pool (the ring, plus a few read-ahead buffers),
-- and "hot" was NOT evicted even though "big" is 69 MB:
SELECT * FROM buffer_usage WHERE relname IN ('big', 'hot') ORDER BY relname;

-- pg_prewarm bypasses the ring and loads the whole relation on purpose
SELECT pg_prewarm('big') AS blocks_loaded;
SELECT * FROM buffer_usage WHERE relname = 'big';

\echo '=== 8. Instance-level statistics ==='
SELECT datname, blks_hit, blks_read,
       round(100.0 * blks_hit / nullif(blks_hit + blks_read, 0), 2) AS hit_ratio_pct
FROM   pg_stat_database WHERE datname = current_database();

-- pg_stat_io (PG16+): who does the I/O, in which context
SELECT backend_type, object, context, reads, writes, extends, hits, evictions, reuses
FROM   pg_stat_io
WHERE  (reads > 0 OR writes > 0 OR hits > 0)
  AND  backend_type IN ('client backend', 'checkpointer', 'background writer')
ORDER  BY backend_type, object, context;

DROP TABLE big;
\echo '=== Done. ==='
