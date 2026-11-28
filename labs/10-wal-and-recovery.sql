-- =============================================================================
-- Lab 10 — The write-ahead log: LSNs, records, full-page writes, commit modes
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/10-wal-and-recovery.sql
-- Needs: pg_walinspect (PG15+), pageinspect; pg_stat_checkpointer needs PG17+
-- =============================================================================
\pset pager off
SET client_min_messages = warning;

\echo '=== 1. Where is the WAL right now? ==='
SELECT pg_current_wal_insert_lsn()                   AS insert_lsn,     -- next byte to be written
       pg_current_wal_flush_lsn()                    AS flush_lsn,      -- durable up to here
       pg_walfile_name(pg_current_wal_insert_lsn())  AS wal_file,       -- 16 MB segment in pg_wal/
       current_setting('wal_level')                  AS wal_level,
       current_setting('full_page_writes')           AS full_page_writes,
       current_setting('wal_compression')            AS wal_compression;

-- pg_control: the last checkpoint and its REDO point (where crash recovery starts)
SELECT checkpoint_lsn, redo_lsn, redo_wal_file, timeline_id, next_xid, checkpoint_time
FROM   pg_control_checkpoint();

\echo '=== 2. WAL volume per operation ==='
DROP TABLE IF EXISTS w;
CREATE TABLE w (id int PRIMARY KEY, val int, note text) WITH (autovacuum_enabled = off);
CHECKPOINT;

SELECT pg_current_wal_insert_lsn() AS l0 \gset
INSERT INTO w SELECT g, g, 'note ' || g FROM generate_series(1, 10000) g;
SELECT pg_current_wal_insert_lsn() AS l1 \gset
UPDATE w SET val = val + 1;
SELECT pg_current_wal_insert_lsn() AS l2 \gset
DELETE FROM w WHERE id % 2 = 0;
SELECT pg_current_wal_insert_lsn() AS l3 \gset

SELECT 'INSERT 10k rows (+PK index)' AS operation, pg_size_pretty(pg_wal_lsn_diff(:'l1', :'l0')) AS wal
UNION ALL SELECT 'UPDATE 10k rows', pg_size_pretty(pg_wal_lsn_diff(:'l2', :'l1'))
UNION ALL SELECT 'DELETE 5k rows',  pg_size_pretty(pg_wal_lsn_diff(:'l3', :'l2'));

-- Summary by resource manager / record type for the UPDATE
SELECT "resource_manager/record_type" AS record, count,
       pg_size_pretty(record_size) AS record_bytes, pg_size_pretty(fpi_size) AS full_page_image_bytes,
       round(combined_size_percentage::numeric, 1) AS pct_of_total
FROM   pg_get_wal_stats(:'l1', :'l2', true)
WHERE  count > 0 ORDER BY combined_size DESC LIMIT 8;

\echo '=== 3. Decode the WAL records of one small transaction ==='
SELECT pg_current_wal_insert_lsn() AS s \gset
BEGIN;
INSERT INTO w VALUES (100001, 1, 'hello wal');
UPDATE w SET note = 'hello again' WHERE id = 100001;
COMMIT;
SELECT pg_current_wal_insert_lsn() AS e \gset

-- Heap INSERT, B-tree INSERT_LEAF, Heap HOT_UPDATE, Transaction COMMIT ...
SELECT start_lsn, xid, resource_manager AS rmgr, record_type, record_length AS len,
       fpi_length AS fpi, left(description, 60) AS description
FROM   pg_get_wal_records_info(:'s', :'e')
WHERE  resource_manager <> 'Standby'
ORDER  BY start_lsn;

-- Block references: which page each record touched (rel file, fork, block)
SELECT start_lsn, resource_manager AS rmgr, record_type, relfilenode, relforknumber AS fork,
       relblocknumber AS block, block_fpi_length AS fpi_bytes
FROM   pg_get_wal_block_info(:'s', :'e')
ORDER  BY start_lsn;

\echo '=== 4. Full-page writes: the first change of a page after a checkpoint logs the whole page ==='
CHECKPOINT;
SELECT pg_current_wal_insert_lsn() AS f0 \gset
UPDATE w SET val = val + 1 WHERE id = 1;          -- first touch of this page since the checkpoint
SELECT pg_current_wal_insert_lsn() AS f1 \gset
UPDATE w SET val = val + 1 WHERE id = 1;          -- same page again
SELECT pg_current_wal_insert_lsn() AS f2 \gset

SELECT pg_wal_lsn_diff(:'f1', :'f0') AS bytes_first_update_after_checkpoint,
       pg_wal_lsn_diff(:'f2', :'f1') AS bytes_second_update;

SELECT record_type, record_length, fpi_length
FROM   pg_get_wal_records_info(:'f0', :'f2')
WHERE  resource_manager = 'Heap';

\echo '=== 5. The pageLSN: every page remembers the last WAL record applied to it ==='
SELECT lsn AS page_lsn FROM page_header(get_raw_page('w', (SELECT (ctid::text::point)[0]::int FROM w WHERE id = 1)));
SELECT max(end_lsn) AS last_heap_record_end_lsn, max(start_lsn) AS last_heap_record_start_lsn
FROM   pg_get_wal_records_info(:'f1', :'f2') WHERE resource_manager = 'Heap';
-- page_lsn = END position of the last record that modified the page:
-- during redo, a record is applied only if page_lsn < record LSN  (=> idempotent redo)

\echo '=== 6. Logged vs UNLOGGED tables ==='
DROP TABLE IF EXISTS logged_t, unlogged_t;
CREATE TABLE logged_t (id int, payload text);
CREATE UNLOGGED TABLE unlogged_t (id int, payload text);

SELECT pg_current_wal_insert_lsn() AS u0 \gset
INSERT INTO logged_t SELECT g, md5(g::text) FROM generate_series(1, 100000) g;
SELECT pg_current_wal_insert_lsn() AS u1 \gset
INSERT INTO unlogged_t SELECT g, md5(g::text) FROM generate_series(1, 100000) g;
SELECT pg_current_wal_insert_lsn() AS u2 \gset

SELECT pg_size_pretty(pg_wal_lsn_diff(:'u1', :'u0')) AS wal_logged_table,
       pg_size_pretty(pg_wal_lsn_diff(:'u2', :'u1')) AS wal_unlogged_table;
-- The price: an unlogged table is TRUNCATED after a crash and is not replicated.

\echo '=== 7. synchronous_commit: durability vs latency ==='
DROP TABLE IF EXISTS commits;
CREATE TABLE commits (id int);

-- 500 tiny transactions, each with its own COMMIT (procedures/DO blocks may commit)
CREATE OR REPLACE PROCEDURE many_commits(n int) LANGUAGE plpgsql AS $$
BEGIN
    FOR i IN 1..n LOOP
        INSERT INTO commits VALUES (i);
        COMMIT;
    END LOOP;
END $$;

SET synchronous_commit = on;     -- wait for the WAL flush (fsync) at every commit
SELECT clock_timestamp() AS t0 \gset
CALL many_commits(500);
SELECT round(extract(epoch FROM clock_timestamp() - :'t0'::timestamptz) * 1000) AS ms_sync_on;

SET synchronous_commit = off;    -- acknowledge before the flush; WAL writer flushes soon after
SELECT clock_timestamp() AS t0 \gset
CALL many_commits(500);
SELECT round(extract(epoch FROM clock_timestamp() - :'t0'::timestamptz) * 1000) AS ms_sync_off;
RESET synchronous_commit;
-- With "off", a crash can lose the last ~3 x wal_writer_delay of commits, but never corrupts data.

\echo '=== 8. Instance-wide WAL and checkpoint statistics ==='
SELECT wal_records, wal_fpi, pg_size_pretty(wal_bytes) AS wal_bytes, wal_buffers_full
FROM   pg_stat_wal;

SELECT num_timed, num_requested, num_done, buffers_written,
       round(write_time::numeric) AS write_ms, round(sync_time::numeric) AS sync_ms
FROM   pg_stat_checkpointer;      -- PG17+

SELECT name, setting, unit FROM pg_settings
WHERE  name IN ('checkpoint_timeout', 'max_wal_size', 'checkpoint_completion_target',
                'wal_buffers', 'wal_writer_delay', 'commit_delay', 'synchronous_commit')
ORDER  BY name;

\echo '=== Done. To watch crash recovery, see the README of chapter 10. ==='
