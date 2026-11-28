-- =============================================================================
-- Lab 08 — Transactions and isolation anomalies, reproduced deterministically
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/08-transactions-and-isolation.sql
--
-- Session A = this psql session.
-- Session B = a second connection opened with dblink; B(...) runs SQL in it.
-- Some steps are EXPECTED to fail (serialization errors); they are marked.
-- =============================================================================
\pset pager off
SET client_min_messages = warning;

\echo '=== 0. Setup: accounts, doctors, and a second session "B" ==='
DROP TABLE IF EXISTS acct, doctors;
CREATE TABLE acct (id int PRIMARY KEY, owner text, balance int, version int DEFAULT 1);
INSERT INTO acct (id, owner, balance) VALUES (1, 'alice', 100), (2, 'bob', 100);

CREATE TABLE doctors (name text PRIMARY KEY, on_call boolean);
INSERT INTO doctors VALUES ('alice', true), ('bob', true);

-- open session B (same server, same database)
SELECT 'port=' || current_setting('port') || ' dbname=' || current_database()
       || ' user=' || current_user AS conninfo \gset
SELECT dblink_disconnect('b') WHERE 'b' = ANY (dblink_get_connections());
SELECT dblink_connect('b', :'conninfo');

-- helpers: run a command in B, read one integer / one text value from B
CREATE OR REPLACE FUNCTION b_exec(cmd text) RETURNS text
LANGUAGE sql AS $$ SELECT dblink_exec('b', cmd) $$;
CREATE OR REPLACE FUNCTION b_int(q text) RETURNS int
LANGUAGE sql AS $$ SELECT v FROM dblink('b', q) AS t(v int) $$;

\echo '=== 1. Dirty read? Never in PostgreSQL (READ UNCOMMITTED = READ COMMITTED) ==='
SELECT b_exec('BEGIN');
SELECT b_exec('UPDATE acct SET balance = 999 WHERE id = 1');       -- B: uncommitted

BEGIN ISOLATION LEVEL READ UNCOMMITTED;
SELECT balance AS a_sees FROM acct WHERE id = 1;                   -- A: still 100
COMMIT;
SELECT b_exec('ROLLBACK');

\echo '=== 2. Non-repeatable read at READ COMMITTED ==='
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT balance AS a_first_read FROM acct WHERE id = 1;             -- 100
SELECT b_exec('UPDATE acct SET balance = 150 WHERE id = 1');       -- B commits (autocommit)
SELECT balance AS a_second_read FROM acct WHERE id = 1;            -- 150  <- changed!
COMMIT;

\echo '--- same thing at REPEATABLE READ: the snapshot is taken once, at the first query'
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT balance AS a_first_read FROM acct WHERE id = 1;             -- 150
SELECT b_exec('UPDATE acct SET balance = 200 WHERE id = 1');       -- B commits
SELECT balance AS a_second_read FROM acct WHERE id = 1;            -- still 150
COMMIT;
SELECT balance AS after_commit FROM acct WHERE id = 1;             -- 200

\echo '=== 3. Phantoms: REPEATABLE READ in PostgreSQL does not see new rows ==='
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) AS a_count_1 FROM acct WHERE balance >= 100;
SELECT b_exec('INSERT INTO acct (id, owner, balance) VALUES (3, ''carol'', 500)');
SELECT count(*) AS a_count_2 FROM acct WHERE balance >= 100;       -- same as before
COMMIT;
SELECT count(*) AS count_after_commit FROM acct WHERE balance >= 100;

\echo '=== 4. Lost update (application-side read-modify-write at READ COMMITTED) ==='
UPDATE acct SET balance = 100 WHERE id = 2;
-- A and B both read bob's balance, both add to it in "application code"
BEGIN;
SELECT balance FROM acct WHERE id = 2 \gset a_
\echo 'A read balance =' :a_balance
SELECT b_exec('BEGIN');
SELECT b_int('SELECT balance FROM acct WHERE id = 2') AS b_read;
SELECT b_exec('UPDATE acct SET balance = 100 + 10 WHERE id = 2');  -- B deposits 10
SELECT b_exec('COMMIT');
UPDATE acct SET balance = :a_balance + 20 WHERE id = 2;            -- A deposits 20 (stale value!)
COMMIT;
SELECT balance AS bob_should_be_130 FROM acct WHERE id = 2;        -- 120: B's deposit is LOST

\echo '--- fix 1: let the database do the arithmetic (re-evaluated on the newest version)'
UPDATE acct SET balance = 100 WHERE id = 2;
SELECT b_exec('UPDATE acct SET balance = balance + 10 WHERE id = 2');
UPDATE acct SET balance = balance + 20 WHERE id = 2;
SELECT balance AS bob_is_130 FROM acct WHERE id = 2;

\echo '--- fix 2: optimistic concurrency control with a version column'
UPDATE acct SET balance = 100, version = 1 WHERE id = 2;
SELECT balance AS a_balance, version AS a_version FROM acct WHERE id = 2 \gset
SELECT b_exec('UPDATE acct SET balance = balance + 10, version = version + 1 WHERE id = 2 AND version = 1');
UPDATE acct SET balance = :a_balance + 20, version = version + 1
WHERE  id = 2 AND version = :a_version;                            -- UPDATE 0 -> conflict detected
SELECT balance, version FROM acct WHERE id = 2;                    -- 110: app must re-read and retry

\echo '=== 5. REPEATABLE READ refuses to overwrite a concurrent update ==='
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT balance FROM acct WHERE id = 1;                             -- snapshot taken
SELECT b_exec('UPDATE acct SET balance = balance - 50 WHERE id = 1');
\echo '--- EXPECTED ERROR: could not serialize access due to concurrent update'
\set ON_ERROR_STOP off
UPDATE acct SET balance = balance + 1 WHERE id = 1;
\set ON_ERROR_STOP on
ROLLBACK;                                                          -- the app must retry

\echo '=== 6. Write skew: "at least one doctor must stay on call" ==='
\echo '--- 6a. REPEATABLE READ (snapshot isolation) ALLOWS it'
UPDATE doctors SET on_call = true;
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT b_exec('BEGIN ISOLATION LEVEL REPEATABLE READ');
SELECT count(*) AS a_sees_on_call FROM doctors WHERE on_call;                       -- 2
SELECT b_int('SELECT count(*)::int FROM doctors WHERE on_call') AS b_sees_on_call;  -- 2
UPDATE doctors SET on_call = false WHERE name = 'alice';           -- A: "bob is still there"
SELECT b_exec('UPDATE doctors SET on_call = false WHERE name = ''bob''');   -- B: "alice is still there"
SELECT b_exec('COMMIT');
COMMIT;
SELECT count(*) AS doctors_on_call_now FROM doctors WHERE on_call;          -- 0  <- invariant broken!

\echo '--- 6b. SERIALIZABLE (SSI) detects the rw-dependency cycle and aborts one transaction'
UPDATE doctors SET on_call = true;
BEGIN ISOLATION LEVEL SERIALIZABLE;
SELECT b_exec('BEGIN ISOLATION LEVEL SERIALIZABLE');
SELECT count(*) AS a_sees_on_call FROM doctors WHERE on_call;
SELECT b_int('SELECT count(*)::int FROM doctors WHERE on_call') AS b_sees_on_call;
UPDATE doctors SET on_call = false WHERE name = 'alice';
SELECT b_exec('UPDATE doctors SET on_call = false WHERE name = ''bob''');
SELECT b_exec('COMMIT');                                           -- B commits first: OK
\echo '--- EXPECTED ERROR: could not serialize access due to read/write dependencies'
\set ON_ERROR_STOP off
COMMIT;
\set ON_ERROR_STOP on
SELECT name, on_call FROM doctors ORDER BY name;                   -- alice is still on call

-- SSI tracks reads with SIREAD predicate locks:
SELECT b_exec('BEGIN ISOLATION LEVEL SERIALIZABLE');
SELECT b_int('SELECT count(*)::int FROM doctors WHERE on_call');
SELECT locktype, relation::regclass, mode, granted
FROM   pg_locks WHERE mode = 'SIReadLock';
SELECT b_exec('COMMIT');

\echo '=== 7. Savepoints: partial rollback inside a transaction ==='
BEGIN;
UPDATE acct SET balance = balance - 30 WHERE id = 1;
SAVEPOINT before_fee;
UPDATE acct SET balance = balance - 1000 WHERE id = 1;             -- oops
ROLLBACK TO SAVEPOINT before_fee;
COMMIT;
SELECT id, balance FROM acct WHERE id = 1;

SELECT dblink_disconnect('b');
\echo '=== Done. ==='
