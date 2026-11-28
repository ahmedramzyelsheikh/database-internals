-- =============================================================================
-- Lab 09 — MVCC, VACUUM, HOT, locks and deadlocks in PostgreSQL
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/09-concurrency-control-mvcc.sql
-- Session A = this psql session, session B = a dblink connection (see Lab 08).
-- =============================================================================
\pset pager off
SET client_min_messages = warning;

\echo '=== 0. Setup ==='
DROP TABLE IF EXISTS mv;
CREATE TABLE mv (id int PRIMARY KEY, indexed_col int, payload text)
WITH (autovacuum_enabled = off, fillfactor = 70);   -- 30% free space per page for HOT
CREATE INDEX mv_indexed ON mv (indexed_col);
INSERT INTO mv SELECT g, g, 'row ' || g FROM generate_series(1, 10000) g;
VACUUM ANALYZE mv;

SELECT 'port=' || current_setting('port') || ' dbname=' || current_database()
       || ' user=' || current_user AS conninfo \gset
SELECT dblink_disconnect('b') WHERE 'b' = ANY (dblink_get_connections());
SELECT dblink_connect('b', :'conninfo');
SELECT dblink_exec('b', 'SET application_name = ''session_b''');

\echo '=== 1. Transaction IDs and snapshots ==='
-- A snapshot = xmin:xmax:xip  (xids < xmin finished, >= xmax not started, xip = in progress)
SELECT pg_current_snapshot() AS snapshot_nothing_running;
SELECT dblink_exec('b', 'BEGIN');
-- B gets an XID (assigned lazily: on its first write, or on request like here)
SELECT * FROM dblink('b', 'SELECT pg_current_xact_id()::text') AS t(b_xid text);
-- xmax is "latest completed XID + 1", so B (the newest XID) is simply >= xmax.
-- Let a NEWER transaction commit (A, in autocommit): now B must appear in the xip list.
SELECT pg_current_xact_id() AS a_autocommit_xid;
SELECT pg_current_snapshot() AS snapshot_while_b_runs;   -- xmin:xmax:B  -> B is "in progress"
SELECT dblink_exec('b', 'COMMIT');
SELECT pg_current_snapshot() AS snapshot_after_b_commits;

\echo '=== 2. Versions on the page: INSERT, UPDATE, row lock ==='
SELECT ctid, xmin, xmax, * FROM mv WHERE id = 1;

BEGIN;
UPDATE mv SET payload = 'v2' WHERE id = 1;
UPDATE mv SET payload = 'v3' WHERE id = 1;
SELECT ctid, xmin, xmax, * FROM mv WHERE id = 1;

-- All three versions are on page 0, chained through t_ctid (oldest -> newest).
-- The page had free space (fillfactor 70) and no indexed column changed -> HOT updates.
SELECT lp, lp_flags, t_xmin, t_xmax, t_ctid,
       (t_infomask2 & 16384) > 0 AS hot_updated,     -- HEAP_HOT_UPDATED: newer version is heap-only
       (t_infomask2 & 32768) > 0 AS heap_only        -- HEAP_ONLY_TUPLE: no index entry points here
FROM   heap_page_items(get_raw_page('mv', 0))
WHERE  lp = 1 OR t_xmin::text = pg_current_xact_id()::text
ORDER  BY lp;
COMMIT;

-- After commit, the next reader prunes the dead versions: lp 1 becomes a REDIRECT
-- (lp_flags 2) to the newest version, the middle version's slot is freed.
SELECT count(*) FROM mv WHERE id <= 100;
SELECT lp, lp_flags, lp_off AS redirect_to_or_offset, t_xmin, t_ctid
FROM   heap_page_items(get_raw_page('mv', 0))
WHERE  lp = 1 OR lp_flags IN (0, 2) OR t_xmin::text::bigint > (SELECT xmin::text::bigint FROM mv WHERE id = 2)
ORDER  BY lp;

-- A row lock is not stored in a lock table: it is written into the tuple's xmax
BEGIN;
SELECT * FROM mv WHERE id = 2 FOR UPDATE;
SELECT pg_current_xact_id() AS my_xid, xmax AS row_xmax FROM mv WHERE id = 2;
SELECT locktype, relation::regclass, mode, granted
FROM   pg_locks WHERE pid = pg_backend_pid() ORDER BY locktype, relation::regclass::text;
COMMIT;

\echo '=== 3. HOT vs non-HOT updates ==='
VACUUM mv;
BEGIN;
UPDATE mv SET payload = payload || '!' WHERE id BETWEEN 100 AND 109;     -- non-indexed column
UPDATE mv SET indexed_col = -indexed_col WHERE id BETWEEN 200 AND 209;    -- indexed column
-- this backend's not-yet-flushed statistics are visible immediately
-- (the totals also include the 2 HOT updates from section 2)
SELECT n_tup_upd, n_tup_hot_upd FROM pg_stat_xact_user_tables WHERE relname = 'mv';
COMMIT;
-- After pruning, the root of each HOT chain becomes an LP_REDIRECT (lp_flags = 2):
-- the index keeps pointing at the old slot, which forwards to the newest version.
VACUUM mv;
SELECT lp_flags, CASE lp_flags WHEN 0 THEN 'unused' WHEN 1 THEN 'normal'
                               WHEN 2 THEN 'redirect' WHEN 3 THEN 'dead' END AS meaning,
       count(*)
FROM   generate_series(0, pg_relation_size('mv') / 8192 - 1) AS blk,
       heap_page_items(get_raw_page('mv', blk::int))
GROUP  BY lp_flags ORDER BY lp_flags;

\echo '=== 4. Bloat and VACUUM ==='
UPDATE mv SET payload = payload || '+';           -- every row gets a new version
UPDATE mv SET payload = payload || '+';
SELECT pg_size_pretty(pg_relation_size('mv')) AS size,
       tuple_count, dead_tuple_count, round(dead_tuple_percent::numeric, 1) AS dead_pct
FROM   pgstattuple('mv');

VACUUM mv;                                        -- reclaims space for reuse, file keeps its size
SELECT pg_size_pretty(pg_relation_size('mv')) AS size,
       tuple_count, dead_tuple_count, round(free_percent::numeric, 1) AS free_pct
FROM   pgstattuple('mv');

VACUUM FULL mv;                                   -- rewrites the table (ACCESS EXCLUSIVE lock!)
SELECT pg_size_pretty(pg_relation_size('mv')) AS size_after_vacuum_full;

\echo '=== 5. A long-running transaction pins the xmin horizon ==='
SELECT dblink_exec('b', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
SELECT * FROM dblink('b', 'SELECT count(*) FROM mv') AS t(n bigint);   -- B takes a snapshot

DELETE FROM mv WHERE id <= 5000;
VACUUM mv;                                         -- cannot remove rows B might still see
SELECT dead_tuple_count AS dead_while_b_is_open FROM pgstattuple('mv');

SELECT pid, application_name, state, backend_xmin, age(backend_xmin) AS xmin_age
FROM   pg_stat_activity WHERE application_name = 'session_b';

SELECT dblink_exec('b', 'COMMIT');
VACUUM mv;
SELECT dead_tuple_count AS dead_after_b_commits FROM pgstattuple('mv');

\echo '=== 6. Lock waits, SKIP LOCKED and NOWAIT ==='
BEGIN;
UPDATE mv SET payload = 'locked by A' WHERE id = 6000;

-- B tries to update the same row: it blocks.  Send it asynchronously.
SELECT dblink_send_query('b', 'UPDATE mv SET payload = ''B was here'' WHERE id = 6000');
SELECT pg_sleep(0.3);
SELECT pid, wait_event_type, wait_event, pg_blocking_pids(pid) = ARRAY[pg_backend_pid()] AS blocked_by_a
FROM   pg_stat_activity WHERE application_name = 'session_b';
COMMIT;                                            -- A releases -> B proceeds
SELECT * FROM dblink_get_result('b') AS t(status text);   -- B's result: UPDATE 1
SELECT * FROM dblink_get_result('b') AS t(status text);   -- empty set: connection is free again
SELECT payload FROM mv WHERE id = 6000;             -- B's update applied after A's

-- A job queue: SKIP LOCKED lets workers grab different rows without waiting
BEGIN;
SELECT id FROM mv WHERE id BETWEEN 6001 AND 6005 ORDER BY id LIMIT 2 FOR UPDATE;   -- A takes 6001, 6002
SELECT * FROM dblink('b', 'SELECT id FROM mv WHERE id BETWEEN 6001 AND 6005 ORDER BY id LIMIT 2
                           FOR UPDATE SKIP LOCKED') AS t(id int);                  -- B gets 6003, 6004
SET client_min_messages = notice;
-- NOWAIT fails immediately instead of waiting (remote error shown as a NOTICE):
SELECT dblink_exec('b', 'SELECT * FROM mv WHERE id = 6001 FOR UPDATE NOWAIT', false) AS b_result;
SET client_min_messages = warning;
COMMIT;

\echo '=== 7. A real deadlock ==='
SELECT dblink_exec('b', 'SET deadlock_timeout = ''200ms''');   -- B will run the detector first
BEGIN;
UPDATE mv SET payload = 'A1' WHERE id = 7001;                   -- A locks 7001
SELECT dblink_exec('b', 'BEGIN');
SELECT dblink_exec('b', 'UPDATE mv SET payload = ''B2'' WHERE id = 7002');   -- B locks 7002
SELECT dblink_send_query('b', 'UPDATE mv SET payload = ''B1'' WHERE id = 7001'); -- B waits for A
UPDATE mv SET payload = 'A2' WHERE id = 7002;                   -- A waits for B -> cycle!
-- after 200 ms B detects the cycle and is aborted; A's update then succeeds
COMMIT;
SET client_min_messages = notice;
SELECT * FROM dblink_get_result('b', false) AS t(status text);   -- NOTICE: deadlock detected
SELECT * FROM dblink_get_result('b', false) AS t(status text);   -- drain: empty set
SET client_min_messages = warning;
SELECT dblink_exec('b', 'ROLLBACK');
SELECT id, payload FROM mv WHERE id IN (7001, 7002) ORDER BY id;   -- A won
-- (pg_stat_database.deadlocks counts these, once B's backend flushes its statistics)

\echo '=== 8. Transaction ID age and freezing ==='
SELECT datname, datfrozenxid, age(datfrozenxid) AS xid_age,
       current_setting('autovacuum_freeze_max_age') AS freeze_max_age
FROM   pg_database ORDER BY xid_age DESC;

SELECT relname, relfrozenxid, age(relfrozenxid) AS age FROM pg_class WHERE relname = 'mv';
VACUUM (FREEZE) mv;
SELECT relname, relfrozenxid, age(relfrozenxid) AS age FROM pg_class WHERE relname = 'mv';
SELECT all_visible, all_frozen, count(*) FROM pg_visibility_map('mv') GROUP BY 1, 2;

SELECT dblink_disconnect('b');
\echo '=== Done. ==='
