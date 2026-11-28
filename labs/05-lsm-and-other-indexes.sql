-- =============================================================================
-- Lab 05 — LSM-trees (simulated) and PostgreSQL's specialized indexes
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/05-lsm-and-other-indexes.sql
-- Needs: bloom (installed by 00-setup.sql)
-- =============================================================================
\pset pager off
SET client_min_messages = warning;
SET timezone = 'UTC';

-- -----------------------------------------------------------------------------
-- PART A — A toy LSM-tree written in SQL
-- -----------------------------------------------------------------------------
\echo '=== A1. Schema: a memtable, immutable SSTables, and I/O counters ==='
DROP SCHEMA IF EXISTS lsm CASCADE;
CREATE SCHEMA lsm;
CREATE SEQUENCE lsm.seqno;                  -- global sequence number: newest wins

CREATE TABLE lsm.memtable (                 -- in a real engine: a skip list in RAM
    key       int PRIMARY KEY,
    value     text,
    seq       bigint NOT NULL,
    tombstone boolean NOT NULL DEFAULT false
);

CREATE TABLE lsm.sstable (                  -- every row belongs to one immutable run
    sst_id    int    NOT NULL,
    level     int    NOT NULL,
    key       int    NOT NULL,
    value     text,
    seq       bigint NOT NULL,
    tombstone boolean NOT NULL,
    PRIMARY KEY (sst_id, key)               -- each SSTable is sorted by key
);

CREATE TABLE lsm.stats (user_writes bigint, disk_writes bigint, flushes int, compactions int);
INSERT INTO lsm.stats VALUES (0, 0, 0, 0);

\echo '=== A2. Operations: put / delete / flush / get / compact ==='
CREATE FUNCTION lsm.put(k int, v text) RETURNS void LANGUAGE sql AS $$
    INSERT INTO lsm.memtable VALUES (k, v, nextval('lsm.seqno'), false)
    ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, seq = EXCLUDED.seq, tombstone = false;
    UPDATE lsm.stats SET user_writes = user_writes + 1;
$$;

CREATE FUNCTION lsm.del(k int) RETURNS void LANGUAGE sql AS $$
    -- a delete is a WRITE of a tombstone, not a removal
    INSERT INTO lsm.memtable VALUES (k, NULL, nextval('lsm.seqno'), true)
    ON CONFLICT (key) DO UPDATE SET value = NULL, seq = EXCLUDED.seq, tombstone = true;
    UPDATE lsm.stats SET user_writes = user_writes + 1;
$$;

-- Flush: the memtable becomes a new level-0 SSTable (sequential write of a sorted run)
CREATE FUNCTION lsm.flush() RETURNS int LANGUAGE plpgsql AS $$
DECLARE new_id int; n int;
BEGIN
    SELECT coalesce(max(sst_id), 0) + 1 INTO new_id FROM lsm.sstable;
    INSERT INTO lsm.sstable SELECT new_id, 0, key, value, seq, tombstone
                            FROM lsm.memtable ORDER BY key;
    GET DIAGNOSTICS n = ROW_COUNT;
    TRUNCATE lsm.memtable;
    UPDATE lsm.stats SET disk_writes = disk_writes + n, flushes = flushes + 1;
    RETURN new_id;
END $$;

-- Get: memtable first, then SSTables newest-first; the first hit wins.
CREATE FUNCTION lsm.get(k int) RETURNS TABLE (value text, found_in text, runs_checked bigint)
LANGUAGE sql AS $$
    WITH candidates AS (
        SELECT value, seq, tombstone, 'memtable' AS src FROM lsm.memtable WHERE key = k
        UNION ALL
        SELECT value, seq, tombstone, 'L' || level || '/sst' || sst_id FROM lsm.sstable WHERE key = k
    )
    SELECT CASE WHEN tombstone THEN NULL ELSE value END,
           CASE WHEN tombstone THEN src || ' (tombstone)' ELSE src END,
           1 + (SELECT count(DISTINCT sst_id) FROM lsm.sstable)   -- read amplification w/o Bloom filters
    FROM   candidates ORDER BY seq DESC LIMIT 1
$$;

-- Full compaction: k-way merge of every run into ONE sorted run at level 1.
-- Keep only the newest version of each key; drop tombstones (we are the last level).
CREATE FUNCTION lsm.compact() RETURNS int LANGUAGE plpgsql AS $$
DECLARE new_id int; n int;
BEGIN
    SELECT coalesce(max(sst_id), 0) + 1 INTO new_id FROM lsm.sstable;
    CREATE TEMP TABLE merged ON COMMIT DROP AS
        SELECT DISTINCT ON (key) key, value, seq, tombstone
        FROM   lsm.sstable ORDER BY key, seq DESC;
    DELETE FROM lsm.sstable;
    INSERT INTO lsm.sstable SELECT new_id, 1, key, value, seq, false
                            FROM merged WHERE NOT tombstone ORDER BY key;
    GET DIAGNOSTICS n = ROW_COUNT;
    UPDATE lsm.stats SET disk_writes = disk_writes + n, compactions = compactions + 1;
    RETURN n;
END $$;

\echo '=== A3. Workload: 3 rounds of writes (with overwrites and deletes), flushing each round ==='
DO $$
BEGIN
    PERFORM lsm.put(g, 'v1_' || g) FROM generate_series(1, 1000) g;  PERFORM lsm.flush();
    PERFORM lsm.put(g, 'v2_' || g) FROM generate_series(1, 500) g;   PERFORM lsm.flush();  -- overwrite half
    PERFORM lsm.del(g)             FROM generate_series(1, 100) g;   PERFORM lsm.flush();  -- delete 100
    PERFORM lsm.put(42, 'in memory only');                                                 -- stays in memtable
END $$;

\echo '--- runs on "disk": overlapping L0 SSTables'
SELECT sst_id, level, count(*) AS entries, min(key), max(key),
       count(*) FILTER (WHERE tombstone) AS tombstones
FROM   lsm.sstable GROUP BY sst_id, level ORDER BY sst_id;

\echo '--- reads: newest version wins'
SELECT 42  AS key, * FROM lsm.get(42);     -- served from the memtable
SELECT 50  AS key, * FROM lsm.get(50);     -- tombstone in sst3 hides older versions
SELECT 300 AS key, * FROM lsm.get(300);    -- v2 in sst2 shadows v1 in sst1
SELECT 900 AS key, * FROM lsm.get(900);    -- only in sst1

\echo '--- space amplification BEFORE compaction (stored entries / live keys)'
SELECT (SELECT count(*) FROM lsm.sstable) AS stored_entries,
       (SELECT count(*) FROM (SELECT DISTINCT ON (key) * FROM lsm.sstable ORDER BY key, seq DESC) s
        WHERE NOT tombstone)               AS live_keys;

\echo '=== A4. Compaction ==='
SELECT lsm.compact() AS live_entries_written;

SELECT sst_id, level, count(*) AS entries FROM lsm.sstable GROUP BY 1, 2;
SELECT 50 AS key, * FROM lsm.get(50);     -- 0 rows: tombstone AND old versions purged
SELECT 42 AS key, * FROM lsm.get(42);     -- the memtable is untouched by compaction

-- Write amplification = total entries written to "disk" / entries written by the user
SELECT user_writes, disk_writes, flushes, compactions,
       round(disk_writes::numeric / user_writes, 2) AS write_amplification
FROM   lsm.stats;

-- -----------------------------------------------------------------------------
-- PART B — PostgreSQL index access methods
-- -----------------------------------------------------------------------------
\echo '=== B1. Hash vs B-tree on long keys (equality only) ==='
DROP TABLE IF EXISTS urls;
CREATE TABLE urls (url text);
INSERT INTO urls
SELECT 'https://example.com/articles/' || md5(g::text) || '/' || md5((g * 7)::text)
FROM   generate_series(1, 200000) g;
CREATE INDEX urls_btree ON urls USING btree (url);
CREATE INDEX urls_hash  ON urls USING hash  (url);
ANALYZE urls;

SELECT indexrelid::regclass AS index, pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM   pg_index WHERE indrelid = 'urls'::regclass;

EXPLAIN (COSTS OFF)
SELECT * FROM urls WHERE url = 'https://example.com/articles/c4ca4238a0b923820dcc509a6f75849b/8f14e45fceea167a5a36dedd4bea2543';

\echo '=== B2. GIN: inverted index for arrays, jsonb and full-text search ==='
DROP TABLE IF EXISTS posts;
CREATE TABLE posts (id int PRIMARY KEY, tags text[], meta jsonb, body text);
INSERT INTO posts
SELECT g,
       CASE g % 4 WHEN 0 THEN ARRAY['db','sql']   WHEN 1 THEN ARRAY['btree','index']
                  WHEN 2 THEN ARRAY['lsm','rocksdb'] ELSE ARRAY['mvcc','sql'] END,
       jsonb_build_object('author', 'user' || (g % 50), 'lang', (ARRAY['en','ar','de'])[1 + g % 3]),
       'post ' || g || ' about ' || (ARRAY['write ahead logging','buffer pool eviction',
                                         'b-tree page splits','snapshot isolation'])[1 + g % 4]
FROM   generate_series(1, 100000) g;

CREATE INDEX posts_tags_gin ON posts USING gin (tags);
CREATE INDEX posts_meta_gin ON posts USING gin (meta jsonb_path_ops);
CREATE INDEX posts_fts_gin  ON posts USING gin (to_tsvector('english', body));
ANALYZE posts;

EXPLAIN (COSTS OFF) SELECT count(*) FROM posts WHERE tags @> ARRAY['lsm'];
EXPLAIN (COSTS OFF) SELECT count(*) FROM posts WHERE meta @> '{"author":"user7","lang":"ar"}';
EXPLAIN (COSTS OFF) SELECT count(*) FROM posts
                    WHERE to_tsvector('english', body) @@ to_tsquery('english', 'snapshot & isolation');

SELECT count(*) AS lsm_posts FROM posts WHERE tags @> ARRAY['lsm'];

\echo '=== B3. GiST: exclusion constraint = "no two bookings may overlap" ==='
DROP TABLE IF EXISTS bookings;
CREATE TABLE bookings (
    room   int,
    during tstzrange,
    EXCLUDE USING gist (during WITH &&)     -- one room for simplicity; use btree_gist for (room WITH =, during WITH &&)
);
INSERT INTO bookings VALUES (101, tstzrange('2026-12-01 10:00+00', '2026-12-01 12:00+00'));
INSERT INTO bookings VALUES (101, tstzrange('2026-12-01 12:00+00', '2026-12-01 13:00+00'));  -- ok: touches, no overlap
\echo '--- the next insert overlaps and MUST fail with a conflicting key error:'
\set ON_ERROR_STOP off
INSERT INTO bookings VALUES (101, tstzrange('2026-12-01 11:30+00', '2026-12-01 12:30+00'));
\set ON_ERROR_STOP on

\echo '=== B4. BRIN: tiny index for naturally ordered data ==='
DROP TABLE IF EXISTS readings;
CREATE TABLE readings (ts timestamptz, sensor int, value double precision);
INSERT INTO readings
SELECT timestamptz '2026-01-01' + g * interval '10 seconds', g % 100, random()
FROM   generate_series(1, 2000000) g;           -- append-only: ts correlates with row order
CREATE INDEX readings_ts_btree ON readings USING btree (ts);
CREATE INDEX readings_ts_brin  ON readings USING brin  (ts) WITH (pages_per_range = 32);
ANALYZE readings;

SELECT attname, correlation FROM pg_stats WHERE tablename = 'readings' AND attname = 'ts';

SELECT indexrelid::regclass AS index, pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM   pg_index WHERE indrelid = 'readings'::regclass;

DROP INDEX readings_ts_btree;
-- "Bitmap Heap Scan ... Recheck Cond ... Rows Removed by Index Recheck": BRIN is lossy
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT avg(value) FROM readings
WHERE  ts BETWEEN '2026-03-01' AND '2026-03-02';

\echo '=== B5. bloom: equality on any subset of many columns ==='
DROP TABLE IF EXISTS wide;
CREATE TABLE wide AS
SELECT (random() * 1000)::int AS c1, (random() * 1000)::int AS c2, (random() * 1000)::int AS c3,
       (random() * 1000)::int AS c4, (random() * 1000)::int AS c5, (random() * 1000)::int AS c6,
       md5(g::text) || md5((g + 1)::text) AS payload          -- make rows realistically wide
FROM   generate_series(1, 500000) g;
CREATE INDEX wide_bloom ON wide USING bloom (c1, c2, c3, c4, c5, c6)
       WITH (length = 80, col1 = 2, col2 = 2, col3 = 2, col4 = 2, col5 = 2, col6 = 2);
ANALYZE wide;

-- One small index serves predicates on ANY combination of columns.
-- A bloom index is always read in full (it is a lossy signature file), so it only pays
-- off when it is much smaller than the table.  Compare the Buffers of both plans:
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT * FROM wide WHERE c2 = 17 AND c5 = 400;

SET enable_bitmapscan = off;   -- the alternative: scan the whole table (~7800 pages)
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT * FROM wide WHERE c2 = 17 AND c5 = 400;
RESET enable_bitmapscan;

SELECT pg_size_pretty(pg_relation_size('wide'))       AS table_size,
       pg_size_pretty(pg_relation_size('wide_bloom')) AS bloom_size;

\echo '=== Done. ==='
