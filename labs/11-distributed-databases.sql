-- =============================================================================
-- Lab 11 — Building blocks of distributed databases, on one PostgreSQL node
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/11-distributed-databases.sql
-- Needs: wal_level = logical, max_prepared_transactions > 0 (set in docker-compose.yml)
-- =============================================================================
\pset pager off
SET client_min_messages = warning;

\echo '=== 1. Range partitioning (time) with partition pruning ==='
DROP TABLE IF EXISTS events CASCADE;
CREATE TABLE events (
    id         bigint,
    created_at date NOT NULL,
    user_id    int,
    amount     numeric(10,2)
) PARTITION BY RANGE (created_at);

CREATE TABLE events_2026_q1 PARTITION OF events FOR VALUES FROM ('2026-01-01') TO ('2026-04-01');
CREATE TABLE events_2026_q2 PARTITION OF events FOR VALUES FROM ('2026-04-01') TO ('2026-07-01');
CREATE TABLE events_2026_q3 PARTITION OF events FOR VALUES FROM ('2026-07-01') TO ('2026-10-01');
CREATE TABLE events_default PARTITION OF events DEFAULT;

INSERT INTO events
SELECT g, date '2026-01-01' + (g % 300), g % 1000, (g % 500)::numeric
FROM   generate_series(1, 300000) g;
ANALYZE events;

-- Where did the rows go?  (tableoid = the partition that physically holds the row)
SELECT tableoid::regclass AS partition, count(*), min(created_at), max(created_at)
FROM   events GROUP BY 1 ORDER BY 1;

-- Only ONE partition is scanned: the planner pruned the others
EXPLAIN (COSTS OFF)
SELECT sum(amount) FROM events WHERE created_at BETWEEN '2026-05-01' AND '2026-05-31';

-- Runtime pruning also works with parameters
PREPARE ev(date) AS SELECT count(*) FROM events WHERE created_at = $1;
SET plan_cache_mode = force_generic_plan;
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF) EXECUTE ev('2026-08-15');  -- "Subplans Removed: 3"
RESET plan_cache_mode;
DEALLOCATE ev;

-- Dropping old data = dropping a partition: instant, no VACUUM, no bloat
ALTER TABLE events DETACH PARTITION events_2026_q1;
DROP TABLE events_2026_q1;

\echo '=== 2. Hash partitioning (the single-node analogue of sharding) ==='
DROP TABLE IF EXISTS users_sharded CASCADE;
CREATE TABLE users_sharded (id int PRIMARY KEY, name text) PARTITION BY HASH (id);
CREATE TABLE users_shard_0 PARTITION OF users_sharded FOR VALUES WITH (MODULUS 4, REMAINDER 0);
CREATE TABLE users_shard_1 PARTITION OF users_sharded FOR VALUES WITH (MODULUS 4, REMAINDER 1);
CREATE TABLE users_shard_2 PARTITION OF users_sharded FOR VALUES WITH (MODULUS 4, REMAINDER 2);
CREATE TABLE users_shard_3 PARTITION OF users_sharded FOR VALUES WITH (MODULUS 4, REMAINDER 3);
INSERT INTO users_sharded SELECT g, 'user ' || g FROM generate_series(1, 100000) g;
ANALYZE users_sharded;

SELECT tableoid::regclass AS shard, count(*) FROM users_sharded GROUP BY 1 ORDER BY 1;  -- even spread

-- Point lookup -> one shard.  Range query -> must ask EVERY shard (scatter/gather).
EXPLAIN (COSTS OFF) SELECT * FROM users_sharded WHERE id = 4242;
EXPLAIN (COSTS OFF) SELECT count(*) FROM users_sharded WHERE id BETWEEN 100 AND 200;

-- Partition-wise aggregation: when grouping by the partition key, each partition
-- (shard) aggregates on its own and the results are simply appended: no global shuffle.
SET enable_partitionwise_aggregate = on;
EXPLAIN (COSTS OFF) SELECT created_at, sum(amount) FROM events GROUP BY created_at;
RESET enable_partitionwise_aggregate;

\echo '=== 3. Consistent hashing vs hash-mod-N when a node is added ==='
DROP TABLE IF EXISTS ring;
CREATE TABLE ring (node text, vnode int, pos int);
-- 3 physical nodes x 64 virtual nodes each, placed on a 32-bit hash ring
INSERT INTO ring SELECT 'node' || n, v, hashtext('node' || n || '#' || v)
FROM   generate_series(1, 3) n, generate_series(1, 64) v;

CREATE OR REPLACE FUNCTION ring_owner(k text) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT coalesce(
        (SELECT node FROM ring WHERE pos >= hashtext(k) ORDER BY pos LIMIT 1),
        (SELECT node FROM ring ORDER BY pos LIMIT 1))            -- wrap around the ring
$$;

DROP TABLE IF EXISTS placement;
CREATE TABLE placement AS
SELECT 'key' || g AS k, ring_owner('key' || g) AS ring_before,
       'node' || (1 + abs(hashtext('key' || g)) % 3) AS mod_before
FROM   generate_series(1, 20000) g;

SELECT ring_before AS node, count(*) AS keys FROM placement GROUP BY 1 ORDER BY 1;

-- Add node4 to the cluster
INSERT INTO ring SELECT 'node4', v, hashtext('node4#' || v) FROM generate_series(1, 64) v;

SELECT round(100.0 * count(*) FILTER (WHERE ring_owner(k) <> ring_before) / count(*), 1)
           AS pct_moved_consistent_hashing,          -- ~25%: only what node4 takes over
       round(100.0 * count(*) FILTER (WHERE 'node' || (1 + abs(hashtext(k)) % 4) <> mod_before) / count(*), 1)
           AS pct_moved_mod_n                        -- ~75%: almost everything reshuffles
FROM   placement;

\echo '=== 4. Logical decoding: the change stream behind logical replication & CDC ==='
SELECT pg_drop_replication_slot('lab_slot') FROM pg_replication_slots WHERE slot_name = 'lab_slot';
SELECT slot_name, lsn FROM pg_create_logical_replication_slot('lab_slot', 'test_decoding');

DROP TABLE IF EXISTS cdc_demo;
CREATE TABLE cdc_demo (id int PRIMARY KEY, status text);
INSERT INTO cdc_demo VALUES (1, 'new'), (2, 'new');
BEGIN;
UPDATE cdc_demo SET status = 'paid' WHERE id = 1;
DELETE FROM cdc_demo WHERE id = 2;
COMMIT;

-- Every committed change, in commit order, decoded from the WAL (Chapter 10)
SELECT lsn, xid, data FROM pg_logical_slot_get_changes('lab_slot', NULL, NULL);

-- A slot remembers its position: WAL is retained until the consumer confirms it.
-- An abandoned slot fills the disk and pins the xmin horizon -> always monitor:
SELECT slot_name, plugin, active, restart_lsn, confirmed_flush_lsn,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal
FROM   pg_replication_slots;
SELECT pg_drop_replication_slot('lab_slot');

-- The higher-level API (needs a second server to subscribe from):
--   CREATE PUBLICATION pub FOR TABLE cdc_demo;
--   CREATE SUBSCRIPTION sub CONNECTION 'host=... dbname=lab' PUBLICATION pub;   -- on the replica

\echo '=== 5. Two-phase commit: the participant side ==='
DROP TABLE IF EXISTS ledger;
CREATE TABLE ledger (account int PRIMARY KEY, balance int);
INSERT INTO ledger VALUES (1, 100), (2, 100);

-- Phase 1: the coordinator asks us to PREPARE.  After this we have voted YES:
-- the transaction survives crashes and restarts, and still holds its locks.
BEGIN;
UPDATE ledger SET balance = balance - 30 WHERE account = 1;
PREPARE TRANSACTION 'transfer-42';

SELECT gid, prepared, owner, database FROM pg_prepared_xacts;

-- The in-doubt transaction is detached from any session but still holds a row lock:
SELECT locktype, mode, granted, pid IS NULL AS held_by_prepared_xact
FROM   pg_locks WHERE locktype = 'transactionid' AND pid IS NULL;

SELECT 'port=' || current_setting('port') || ' dbname=' || current_database()
       || ' user=' || current_user AS conninfo \gset
SELECT dblink_disconnect('b') WHERE 'b' = ANY (dblink_get_connections());
SELECT dblink_connect('b', :'conninfo');
SELECT dblink_exec('b', 'SET lock_timeout = ''500ms''');
SET client_min_messages = notice;
-- Another session that needs the row BLOCKS (here: times out) until the coordinator decides
SELECT dblink_exec('b', 'UPDATE ledger SET balance = balance + 1 WHERE account = 1', false) AS other_session;
SET client_min_messages = warning;

-- Phase 2: the coordinator's decision arrives
COMMIT PREPARED 'transfer-42';            -- (or ROLLBACK PREPARED 'transfer-42')
SELECT * FROM ledger ORDER BY account;
SELECT count(*) AS still_prepared FROM pg_prepared_xacts;
SELECT dblink_disconnect('b');

\echo '=== 6. Quorums: which (N, W, R) give consistent reads? ==='
SELECT n, w, r,
       (w + r > n)  AS read_sees_latest_write,     -- read and write quorums overlap
       (2 * w > n)  AS no_conflicting_writes,      -- two write quorums overlap
       n - w        AS write_failures_tolerated,
       n - r        AS read_failures_tolerated
FROM   (VALUES (3), (5)) AS t(n),
       generate_series(1, n) AS w,
       generate_series(1, n) AS r
WHERE  w + r IN (n, n + 1) OR (w, r) IN ((n, 1), (1, n))
ORDER  BY n, w, r;

\echo '=== Done. ==='
