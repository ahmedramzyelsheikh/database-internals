-- =============================================================================
-- Lab 20 — Group commit, hot rows, split counters, wait events (pgbench from SQL)
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/20-concurrency-and-logging-at-scale.sql
-- Needs superuser and pgbench on the server's PATH (true in the Docker image).
-- Each benchmark runs a few seconds; absolute numbers depend on your disk and CPU.
-- =============================================================================
\pset pager off
SET client_min_messages = warning;

\echo '=== 0. A helper that runs pgbench and reports tps, commits and WAL fsyncs ==='
DROP TABLE IF EXISTS bench_out;
CREATE TABLE bench_out (line text);

CREATE OR REPLACE FUNCTION bench(script text[], clients int, seconds int DEFAULT 4, pgoptions text DEFAULT '')
RETURNS TABLE (clients_ int, tps numeric, commits bigint, wal_fsyncs bigint, commits_per_fsync numeric)
LANGUAGE plpgsql AS $$
DECLARE c0 bigint; c1 bigint; f0 bigint; f1 bigint; prog text;
BEGIN
    -- write the pgbench script to a file on the server (CSV with '|' so backslashes survive)
    EXECUTE format($f$COPY (SELECT unnest(%L::text[])) TO '/tmp/bench.sql' WITH (FORMAT csv, DELIMITER '|')$f$, script);

    PERFORM pg_stat_clear_snapshot();
    SELECT xact_commit INTO c0 FROM pg_stat_database WHERE datname = current_database();
    SELECT coalesce(sum(fsyncs), 0) INTO f0 FROM pg_stat_io WHERE object = 'wal';

    prog := format('PGOPTIONS=%s pgbench -n -h /var/run/postgresql -U postgres -c %s -j %s -T %s -f /tmp/bench.sql %s 2>&1',
                   quote_literal(pgoptions), clients, least(clients, 4), seconds, current_database());
    TRUNCATE bench_out;
    EXECUTE format('COPY bench_out FROM PROGRAM %L', prog);

    PERFORM pg_sleep(1.2);                 -- let the pgbench backends' statistics be flushed
    PERFORM pg_stat_clear_snapshot();
    SELECT xact_commit INTO c1 FROM pg_stat_database WHERE datname = current_database();
    SELECT coalesce(sum(fsyncs), 0) INTO f1 FROM pg_stat_io WHERE object = 'wal';

    clients_ := clients;
    tps := (SELECT round(substring(line FROM 'tps = ([0-9.]+)')::numeric) FROM bench_out WHERE line LIKE 'tps =%' LIMIT 1);
    commits := c1 - c0;  wal_fsyncs := f1 - f0;
    commits_per_fsync := round(commits::numeric / nullif(wal_fsyncs, 0), 1);
    RETURN NEXT;
END $$;

DROP TABLE IF EXISTS gc_log;
CREATE TABLE gc_log (id bigserial PRIMARY KEY, v int);

\echo '=== 1. Group commit: one fsync can make many transactions durable ==='
-- each transaction = one tiny INSERT + COMMIT (synchronous_commit = on)
SELECT * FROM bench(ARRAY['INSERT INTO gc_log (v) VALUES (1);'], 1)
UNION ALL
SELECT * FROM bench(ARRAY['INSERT INTO gc_log (v) VALUES (1);'], 16);
-- 1 client: ~1 commit per fsync, so tps is capped by fsyncs/second (see lab 19).
-- 16 clients: a backend that flushes WAL also flushes everyone else's commit records.

\echo '--- commit_delay: wait up to 1 ms for more committers before flushing'
SELECT 'commit_delay=1000us' AS setting, b.*
FROM   bench(ARRAY['INSERT INTO gc_log (v) VALUES (1);'], 16, 4, '-c commit_delay=1000 -c commit_siblings=2') b;

\echo '=== 2. A hot row serializes everyone ==='
DROP TABLE IF EXISTS counters;
CREATE TABLE counters (id int PRIMARY KEY, n bigint NOT NULL DEFAULT 0) WITH (fillfactor = 50);
INSERT INTO counters SELECT g, 0 FROM generate_series(1, 10000) g;
VACUUM ANALYZE counters;

SELECT 'one hot row'      AS workload, b.* FROM bench(ARRAY['UPDATE counters SET n = n + 1 WHERE id = 1;'], 16, 4, '-c synchronous_commit=off') b
UNION ALL
SELECT '10000 rows, random', b.* FROM bench(ARRAY['\set id random(1, 10000)',
                                                  'UPDATE counters SET n = n + 1 WHERE id = :id;'], 16, 4, '-c synchronous_commit=off') b;
-- synchronous_commit=off removes fsync from the picture so only ROW-LOCK contention remains.

\echo '=== 3. Split counter (Doppel-style): one logical counter, 32 physical rows ==='
DROP TABLE IF EXISTS split_counter;
CREATE TABLE split_counter (slot int PRIMARY KEY, n bigint NOT NULL DEFAULT 0) WITH (fillfactor = 50);
INSERT INTO split_counter SELECT g, 0 FROM generate_series(0, 31) g;
VACUUM ANALYZE split_counter;

SELECT 'split counter (32 slots)' AS workload, b.*
FROM   bench(ARRAY['\set s random(0, 31)',
                   'UPDATE split_counter SET n = n + 1 WHERE slot = :s;'], 16, 4, '-c synchronous_commit=off') b;

-- Reading the logical value = summing the slots (the price paid on the read side)
SELECT (SELECT n FROM counters WHERE id = 1) AS hot_row_value,
       (SELECT sum(n) FROM split_counter)    AS split_counter_value;

\echo '=== 4. Wait events: where contention shows up in PostgreSQL ==='
SELECT type, count(*) AS events FROM pg_wait_events GROUP BY type ORDER BY events DESC;

SELECT type, name, left(description, 70) AS description
FROM   pg_wait_events
WHERE  (type = 'LWLock' AND name IN ('WALWrite', 'WALInsert', 'BufferContent', 'LockManager', 'ProcArray', 'XactSLRU'))
   OR  (type = 'Lock'   AND name IN ('tuple', 'transactionid'))
   OR  (type = 'IO'     AND name IN ('WalSync', 'WalWrite'))
ORDER  BY type, name;
-- During the hot-row run, sessions sit in Lock:transactionid / Lock:tuple;
-- during group commit, in IO:WalSync and LWLock:WALWrite.  Sample pg_stat_activity to see it live.

\echo '=== Done. ==='
