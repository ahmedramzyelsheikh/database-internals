-- =============================================================================
-- Lab 21 — A 2-shard cluster in one server (postgres_fdw): routing, pruning,
--          push-down, async scans, join network costs, a mini lakehouse table format
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/21-distributed-query-processing-and-cloud.sql
-- Creates the databases shard1 and shard2 (dropped and recreated on every run).
-- =============================================================================
\pset pager off
SET client_min_messages = warning;

\echo '=== 0. Two shards (databases), a coordinator, and hash routing ==='
DROP SCHEMA IF EXISTS dq CASCADE;
DROP SERVER IF EXISTS shard1_srv CASCADE;
DROP SERVER IF EXISTS shard2_srv CASCADE;
DROP DATABASE IF EXISTS shard1 WITH (FORCE);
DROP DATABASE IF EXISTS shard2 WITH (FORCE);
CREATE DATABASE shard1;
CREATE DATABASE shard2;
CREATE EXTENSION IF NOT EXISTS postgres_fdw;

SELECT current_setting('port') AS port,
       'port=' || current_setting('port') || ' user=' || current_user AS base \gset

-- On each shard: an orders table (its partition of the data) and a full copy of the
-- small customers table (a replicated "reference table" -> joins with it stay local)
SELECT db, dblink_exec(:'base' || ' dbname=' || db, $ddl$
    CREATE TABLE orders (id bigint, customer_id int, amount numeric(10,2), created date);
    CREATE INDEX ON orders (customer_id);
    CREATE TABLE customers (id int PRIMARY KEY, country text);
    INSERT INTO customers SELECT g, (ARRAY['EG','SA','AE','JO'])[1 + g % 4] FROM generate_series(1, 20000) g;
$ddl$) FROM unnest(ARRAY['shard1', 'shard2']) AS db;

-- The coordinator sees the shards as foreign servers
CREATE SERVER shard1_srv FOREIGN DATA WRAPPER postgres_fdw OPTIONS (dbname 'shard1', port :'port', async_capable 'true');
CREATE SERVER shard2_srv FOREIGN DATA WRAPPER postgres_fdw OPTIONS (dbname 'shard2', port :'port', async_capable 'true');
CREATE USER MAPPING FOR CURRENT_USER SERVER shard1_srv;
CREATE USER MAPPING FOR CURRENT_USER SERVER shard2_srv;

CREATE SCHEMA dq;
-- A hash-partitioned table whose partitions are FOREIGN tables living on the shards
CREATE TABLE dq.orders (id bigint, customer_id int, amount numeric(10,2), created date)
PARTITION BY HASH (customer_id);
CREATE FOREIGN TABLE dq.orders_s1 PARTITION OF dq.orders FOR VALUES WITH (MODULUS 2, REMAINDER 0)
    SERVER shard1_srv OPTIONS (schema_name 'public', table_name 'orders', batch_size '1000');
CREATE FOREIGN TABLE dq.orders_s2 PARTITION OF dq.orders FOR VALUES WITH (MODULUS 2, REMAINDER 1)
    SERVER shard2_srv OPTIONS (schema_name 'public', table_name 'orders', batch_size '1000');
CREATE FOREIGN TABLE dq.customers_s1 (id int, country text) SERVER shard1_srv OPTIONS (schema_name 'public', table_name 'customers');

-- INSERT through the coordinator: every row is ROUTED to its shard by hash(customer_id)
INSERT INTO dq.orders
SELECT g, 1 + (g * 7) % 20000, round((random() * 1000)::numeric, 2), date '2026-01-01' + (g % 300)
FROM   generate_series(1, 400000) g;

SELECT db, (SELECT n FROM dblink(:'base' || ' dbname=' || db, 'SELECT count(*) FROM orders') AS t(n bigint)) AS rows_on_shard
FROM   unnest(ARRAY['shard1', 'shard2']) AS db;
SELECT dblink_exec(:'base' || ' dbname=' || db, 'ANALYZE orders') FROM unnest(ARRAY['shard1', 'shard2']) AS db;
ANALYZE dq.orders;

\echo '=== 1. Shard pruning: a key lookup touches ONE shard ==='
EXPLAIN (VERBOSE, COSTS OFF) SELECT * FROM dq.orders WHERE customer_id = 42;

\echo '=== 2. Push-down: ship the query to the data ==='
-- (a) A pushable filter: only matching rows cross the "network"
EXPLAIN (ANALYZE, VERBOSE, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT count(*) FROM dq.orders WHERE amount > 990;

-- (b) A VOLATILE expression cannot be evaluated remotely: EVERY row is shipped, then filtered
EXPLAIN (ANALYZE, VERBOSE, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT count(*) FROM dq.orders WHERE amount > 990 + random() * 0;

-- (c) Aggregation by the shard key: each shard aggregates, only groups come back
SET enable_partitionwise_aggregate = on;
EXPLAIN (ANALYZE, VERBOSE, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT customer_id, sum(amount) FROM dq.orders GROUP BY customer_id;
RESET enable_partitionwise_aggregate;

-- (d) A join between two tables on the SAME shard.  With local estimates only, the coordinator
--     pulls both tables and joins them itself:
ANALYZE dq.customers_s1;
EXPLAIN (VERBOSE, COSTS OFF)
SELECT c.country, count(*) FROM dq.orders_s1 o JOIN dq.customers_s1 c ON c.id = o.customer_id GROUP BY c.country;
--     Asking the shard for its own cost estimates (EXPLAIN on the remote side) reveals that
--     shipping the whole join + aggregate is far cheaper: one Foreign Scan, 4 rows back.
ALTER SERVER shard1_srv OPTIONS (ADD use_remote_estimate 'true');
EXPLAIN (VERBOSE, COSTS OFF)
SELECT c.country, count(*) FROM dq.orders_s1 o JOIN dq.customers_s1 c ON c.id = o.customer_id GROUP BY c.country;
ALTER SERVER shard1_srv OPTIONS (DROP use_remote_estimate);

\echo '=== 3. Asynchronous execution: both shards work at the same time ==='
EXPLAIN (ANALYZE, VERBOSE, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT * FROM dq.orders WHERE amount > 999.5;
-- "Async Foreign Scan" under the Append: requests go to both shards before waiting for either

\echo '=== 4. Network cost of distributed join strategies ==='
-- fact 1 TB, dimension 2 GB, 50 nodes; bytes moved over the network
WITH p(nodes, fact_gb, dim_gb) AS (VALUES (50, 1000.0, 2.0))
SELECT 'co-located (both partitioned on the join key)' AS strategy, 0::numeric AS gb_moved FROM p
UNION ALL SELECT 'broadcast the dimension',      (nodes - 1) * dim_gb FROM p
UNION ALL SELECT 'repartition the dimension only', dim_gb * (nodes - 1) / nodes FROM p
UNION ALL SELECT 'repartition both sides',         (fact_gb + dim_gb) * (nodes - 1) / nodes FROM p
ORDER BY gb_moved;
-- Broadcast stays cheaper than repartitioning both sides while (N-1)*|dim| < |fact| + |dim|.

\echo '=== 5. A mini lakehouse table format: snapshots, time travel, optimistic commits ==='
CREATE TABLE dq.tf_files (                    -- "manifest entries": one row per immutable data file
    file_id      int PRIMARY KEY,
    added_in     int NOT NULL,                -- snapshot that added the file
    removed_in   int,                         -- snapshot that logically deleted it (compaction, DELETE)
    min_day      date, max_day date,          -- column statistics for skipping
    row_count    int
);
CREATE TABLE dq.tf_snapshots (snapshot_id int PRIMARY KEY, parent int, operation text);
CREATE TABLE dq.tf_current (tbl text PRIMARY KEY, snapshot_id int);   -- the catalog pointer

INSERT INTO dq.tf_snapshots VALUES (1, NULL, 'append'), (2, 1, 'append');
INSERT INTO dq.tf_files VALUES
    (1, 1, NULL, '2026-01-01', '2026-01-31', 1000), (2, 1, NULL, '2026-02-01', '2026-02-28', 1000),
    (3, 2, NULL, '2026-03-01', '2026-03-31', 1000);
INSERT INTO dq.tf_current VALUES ('sales', 2);

-- Atomic commit = compare-and-swap on the catalog pointer
CREATE FUNCTION dq.tf_commit(expected_parent int, new_snapshot int, op text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE dq.tf_current SET snapshot_id = new_snapshot WHERE tbl = 'sales' AND snapshot_id = expected_parent;
    IF NOT FOUND THEN
        RETURN format('CONFLICT: current snapshot is no longer %s -> re-read, check conflicts, retry', expected_parent);
    END IF;
    INSERT INTO dq.tf_snapshots VALUES (new_snapshot, expected_parent, op);
    RETURN format('committed snapshot %s (parent %s)', new_snapshot, expected_parent);
END $$;

-- Writers A and B both read snapshot 2 and prepare new files.  A commits first.
INSERT INTO dq.tf_files VALUES (4, 3, NULL, '2026-04-01', '2026-04-30', 1000);     -- A's new file
SELECT dq.tf_commit(2, 3, 'append (writer A)') AS writer_a;
INSERT INTO dq.tf_files VALUES (5, 4, NULL, '2026-05-01', '2026-05-31', 1000);     -- B's new file
SELECT dq.tf_commit(2, 4, 'append (writer B)') AS writer_b_first_try;             -- conflict
SELECT dq.tf_commit(3, 4, 'append (writer B, rebased)') AS writer_b_retry;        -- appends don't conflict: retry succeeds

-- Compaction: replace files 1 and 2 by one file 6, in snapshot 5
INSERT INTO dq.tf_files VALUES (6, 5, NULL, '2026-01-01', '2026-02-28', 2000);
UPDATE dq.tf_files SET removed_in = 5 WHERE file_id IN (1, 2);
SELECT dq.tf_commit(4, 5, 'replace (compaction)') AS compaction;

-- Time travel: the files visible in any snapshot
SELECT s.snapshot_id, s.operation,
       array_agg(f.file_id ORDER BY f.file_id) AS live_files, sum(f.row_count) AS rows
FROM   dq.tf_snapshots s
JOIN   dq.tf_files f ON f.added_in <= s.snapshot_id AND (f.removed_in IS NULL OR f.removed_in > s.snapshot_id)
GROUP  BY s.snapshot_id, s.operation ORDER BY s.snapshot_id;

-- Planning a query on the CURRENT snapshot with file skipping: WHERE day >= '2026-04-15'
SELECT f.file_id, f.min_day, f.max_day,
       CASE WHEN f.max_day >= '2026-04-15' THEN 'read' ELSE 'skipped (stats)' END AS decision
FROM   dq.tf_files f, dq.tf_current c
WHERE  f.added_in <= c.snapshot_id AND (f.removed_in IS NULL OR f.removed_in > c.snapshot_id)
ORDER  BY f.file_id;

\echo '=== Done. (DROP DATABASE shard1, shard2 to clean up) ==='
