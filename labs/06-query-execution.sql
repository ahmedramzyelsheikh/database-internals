-- =============================================================================
-- Lab 06 — Query execution: scans, sorts, aggregates, joins, parallelism
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/06-query-execution.sql
-- =============================================================================
\pset pager off
SET client_min_messages = warning;
SET jit = off;                          -- keep timings comparable

\echo '=== 0. Data: customers (50k) and orders (1M) ==='
DROP TABLE IF EXISTS q_orders, q_customers;
CREATE TABLE q_customers (id int PRIMARY KEY, name text, country text);
CREATE TABLE q_orders (id int PRIMARY KEY, customer_id int, amount numeric(10,2), note text);

INSERT INTO q_customers
SELECT g, 'customer ' || g, (ARRAY['EG','US','DE','JP','BR'])[1 + g % 5]
FROM   generate_series(1, 50000) g;

INSERT INTO q_orders
SELECT g, 1 + (g::bigint * 7919) % 50000, round((random() * 1000)::numeric, 2), md5(g::text)
FROM   generate_series(1, 1000000) g;

CREATE INDEX q_orders_customer ON q_orders (customer_id);
CREATE INDEX q_orders_amount   ON q_orders (amount);
VACUUM ANALYZE q_customers, q_orders;

\echo '=== 1. Access path depends on selectivity ==='
-- ~0.0005% of rows (5 rows) -> Index Scan or a tiny Bitmap scan
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT * FROM q_orders WHERE amount = 500.00;

-- ~1% of rows -> Bitmap Index Scan + Bitmap Heap Scan (each heap page read once)
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT * FROM q_orders WHERE amount BETWEEN 100 AND 110;

-- ~50% of rows -> Seq Scan (random I/O would cost more than reading everything)
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT * FROM q_orders WHERE amount > 500;

\echo '=== 2. The three join algorithms on the same query ==='
-- Join 1000 orders to their customers.
SET max_parallel_workers_per_gather = 0;

-- (a) the optimizer's own choice
EXPLAIN (ANALYZE, COSTS ON, TIMING OFF)
SELECT o.id, c.name FROM q_orders o JOIN q_customers c ON c.id = o.customer_id
WHERE  o.id <= 1000;

-- (b) force a HASH JOIN
SET enable_nestloop = off; SET enable_mergejoin = off;
EXPLAIN (ANALYZE, COSTS ON, TIMING OFF)
SELECT o.id, c.name FROM q_orders o JOIN q_customers c ON c.id = o.customer_id
WHERE  o.id <= 1000;
RESET enable_nestloop; RESET enable_mergejoin;

-- (c) force a MERGE JOIN
SET enable_nestloop = off; SET enable_hashjoin = off;
EXPLAIN (ANALYZE, COSTS ON, TIMING OFF)
SELECT o.id, c.name FROM q_orders o JOIN q_customers c ON c.id = o.customer_id
WHERE  o.id <= 1000;
RESET enable_nestloop; RESET enable_hashjoin;

-- (d) force a NESTED LOOP (index nested loop on q_customers_pkey)
SET enable_hashjoin = off; SET enable_mergejoin = off;
EXPLAIN (ANALYZE, COSTS ON, TIMING OFF)
SELECT o.id, c.name FROM q_orders o JOIN q_customers c ON c.id = o.customer_id
WHERE  o.id <= 1000;
RESET enable_hashjoin; RESET enable_mergejoin;

-- Now join EVERYTHING: hash join wins clearly.  Look at Buckets/Batches/Memory Usage.
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
SELECT c.country, count(*) FROM q_orders o JOIN q_customers c ON c.id = o.customer_id
GROUP  BY c.country;

\echo '=== 3. External merge sort: spill to disk, then fit in memory ==='
SET work_mem = '1MB';
EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF)
SELECT * FROM q_orders ORDER BY note;           -- "Sort Method: external merge  Disk: ..."

SET work_mem = '256MB';
EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF)
SELECT * FROM q_orders ORDER BY note;           -- "Sort Method: quicksort  Memory: ..."

-- Top-N heapsort: ORDER BY ... LIMIT keeps only N tuples in a heap
EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF)
SELECT * FROM q_orders ORDER BY note LIMIT 10;  -- "Sort Method: top-N heapsort"
RESET work_mem;

\echo '=== 4. Hash aggregate / hash join with multiple batches ==='
SET work_mem = '1MB';
EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF)
SELECT note, count(*) FROM q_orders GROUP BY note;      -- HashAggregate "Batches: N  Disk Usage"

SET enable_mergejoin = off;
EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF)
SELECT count(*) FROM q_orders a JOIN q_orders b ON a.note = b.note;  -- Hash "Batches: N"
RESET enable_mergejoin;
RESET work_mem;

-- Sort-based aggregation when input is already ordered by the group key
EXPLAIN (COSTS OFF)
SELECT customer_id, count(*) FROM q_orders WHERE customer_id < 100 GROUP BY customer_id;

\echo '=== 5. Parallel query: Gather + partial aggregates ==='
RESET max_parallel_workers_per_gather;
SET max_parallel_workers_per_gather = 4;
SET parallel_setup_cost = 0; SET parallel_tuple_cost = 0;   -- encourage parallelism for the demo
EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF)
SELECT count(*), avg(amount) FROM q_orders;
-- Look for: Finalize Aggregate -> Gather (Workers Launched: N) -> Partial Aggregate -> Parallel Seq Scan
RESET parallel_setup_cost; RESET parallel_tuple_cost; RESET max_parallel_workers_per_gather;

\echo '=== 6. Pipelining: LIMIT stops the scan early ==='
-- "actual rows=5" on the Seq Scan: only the first few tuples were ever pulled
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, SUMMARY OFF)
SELECT * FROM q_orders LIMIT 5;

-- A pipeline breaker (Sort) must consume ALL input before emitting the first row.
-- (DESC NULLS LAST does not match the ascending index read backwards, so a sort is needed.)
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, SUMMARY OFF)
SELECT * FROM q_orders ORDER BY amount DESC NULLS LAST LIMIT 5;
-- ... unless an index already delivers the order (Index Scan Backward, 5 rows pulled):
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, SUMMARY OFF)
SELECT * FROM q_orders ORDER BY amount DESC LIMIT 5;

\echo '=== 7. Semi-join and anti-join ==='
EXPLAIN (COSTS OFF)
SELECT * FROM q_customers c WHERE EXISTS (SELECT 1 FROM q_orders o WHERE o.customer_id = c.id AND o.amount > 999);

EXPLAIN (COSTS OFF)
SELECT * FROM q_customers c WHERE NOT EXISTS (SELECT 1 FROM q_orders o WHERE o.customer_id = c.id);

\echo '=== Done. ==='
