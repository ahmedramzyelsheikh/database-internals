-- =============================================================================
-- Lab 17 — Join-enumeration cost, GEQO, subquery unnesting, rewrites,
--          materialized views, sampling-based cardinality estimation
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/17-advanced-query-optimization.sql
-- =============================================================================
\pset pager off
SET client_min_messages = warning;
SET max_parallel_workers_per_gather = 0;
SELECT setseed(0.17);

\echo '=== 1. Planning time explodes with the number of joined relations ==='
-- 14 small tables; joining them all on the SAME column puts every id in one equivalence
-- class, so ANY pair is joinable: the query graph is a CLIQUE (worst case for DP).
DO $$ BEGIN
    FOR i IN 1..14 LOOP
        EXECUTE format('DROP TABLE IF EXISTS jt%s', i);
        EXECUTE format('CREATE TABLE jt%s AS SELECT g AS id FROM generate_series(1, %s) g', i, 100 * i);
        EXECUTE format('ANALYZE jt%s', i);
    END LOOP;
END $$;

CREATE OR REPLACE FUNCTION planning_ms(n int) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE q text; plan json;
BEGIN
    SELECT 'SELECT count(*) FROM ' || string_agg('jt' || i, ', ' ORDER BY i)
        || ' WHERE ' || string_agg('jt1.id = jt' || i || '.id', ' AND ' ORDER BY i) FILTER (WHERE i > 1)
    INTO q FROM generate_series(1, n) i;
    EXECUTE 'EXPLAIN (SUMMARY, FORMAT JSON) ' || q INTO plan;
    RETURN round((plan -> 0 ->> 'Planning Time')::numeric, 2);
END $$;

SET join_collapse_limit = 20; SET from_collapse_limit = 20;   -- let the planner see all relations
SET geqo_threshold = 12;                                       -- default: GEQO from 12 relations on
SELECT n, planning_ms(n) AS planning_ms,
       CASE WHEN n >= 12 THEN 'GEQO (genetic)' ELSE 'exhaustive DP' END AS search,
       (power(3, n) - power(2, n + 1) + 1) / 2 AS clique_csg_cmp_pairs
FROM   generate_series(2, 14) n;

SET geqo = off;                                  -- force exhaustive search past the threshold
SELECT 12 AS n, planning_ms(12) AS planning_ms_exhaustive_dp;
RESET geqo; RESET geqo_threshold; RESET join_collapse_limit; RESET from_collapse_limit;

\echo '=== 2. csg-cmp pairs = minimum DP work, by query-graph shape ==='
SELECT n,
       (power(n, 3) - n) / 6                    AS chain,
       (n - 1) * power(2, n - 2)                AS star,
       (power(3, n) - power(2, n + 1) + 1) / 2  AS clique
FROM   unnest(ARRAY[5, 10, 15, 20]) n;

\echo '=== 3. Unnesting a correlated scalar subquery ==='
DROP TABLE IF EXISTS u_customers, u_orders;
CREATE TABLE u_customers AS SELECT g AS id, 'c' || g AS name FROM generate_series(1, 20000) g;
CREATE TABLE u_orders AS
SELECT g AS id, 1 + (random() * 19999)::int AS customer_id, round((random() * 1000)::numeric, 2) AS amount
FROM   generate_series(1, 400000) g;
ANALYZE u_customers, u_orders;

-- Naive: the subquery is a SubPlan executed once per customer (loops=20000), each a full scan
-- of u_orders filtered by customer -> 20000 x 400000 rows examined.  Limit to 300 customers here.
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY ON)
SELECT c.id, (SELECT max(o.amount) FROM u_orders o WHERE o.customer_id = c.id) AS max_amount
FROM   u_customers c WHERE c.id <= 300;

-- Unnested by hand: aggregate once, then join.  A LEFT JOIN keeps customers with no orders
-- (avoiding Kim's "COUNT bug"-style mistake of dropping them).
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY ON)
SELECT c.id, m.max_amount
FROM   u_customers c
LEFT   JOIN (SELECT customer_id, max(amount) AS max_amount FROM u_orders GROUP BY customer_id) m
       ON m.customer_id = c.id
WHERE  c.id <= 300;
-- Compare "Execution Time": the unnested version scans u_orders once, for ALL customers,
-- and is still far faster than the SubPlan for 300.

\echo '=== 4. Which subqueries PostgreSQL unnests by itself ==='
EXPLAIN (COSTS OFF) SELECT * FROM u_customers c
WHERE EXISTS (SELECT 1 FROM u_orders o WHERE o.customer_id = c.id AND o.amount > 999);   -- semi-join (here: unique-ify + join)
EXPLAIN (COSTS OFF) SELECT * FROM u_customers c
WHERE NOT EXISTS (SELECT 1 FROM u_orders o WHERE o.customer_id = c.id);                  -- Anti Join
EXPLAIN (COSTS OFF) SELECT * FROM u_customers c
WHERE c.id NOT IN (SELECT o.customer_id FROM u_orders o);                                -- SubPlan (hashed)

-- Why NOT IN cannot become an anti-join: one NULL makes it return NOTHING
SELECT count(*) AS not_in_without_null FROM u_customers WHERE id NOT IN (SELECT 1);
SELECT count(*) AS not_in_with_null    FROM u_customers WHERE id NOT IN (SELECT NULL::int);
SELECT count(*) AS not_exists_with_null FROM u_customers c
WHERE  NOT EXISTS (SELECT 1 FROM (SELECT NULL::int AS x) s WHERE s.x = c.id);

\echo '=== 5. Rewrites: outer-join simplification and transitive predicates ==='
CREATE INDEX ON u_orders (customer_id);
ANALYZE u_orders;

-- LEFT JOIN + a WHERE that rejects NULLs on the right side => planned as an INNER join
EXPLAIN (COSTS OFF)
SELECT * FROM u_customers c LEFT JOIN u_orders o ON o.customer_id = c.id
WHERE  o.amount > 990;

-- c.id = o.customer_id AND c.id = 42  ==>  o.customer_id = 42 is derived (see Index Cond)
EXPLAIN (COSTS OFF)
SELECT * FROM u_customers c JOIN u_orders o ON o.customer_id = c.id WHERE c.id = 42;

-- Join elimination: a LEFT JOIN to a unique key whose columns are never used disappears
ALTER TABLE u_customers ADD PRIMARY KEY (id);
EXPLAIN (COSTS OFF)
SELECT o.id, o.amount FROM u_orders o LEFT JOIN u_customers c ON c.id = o.customer_id;

\echo '=== 6. Materialized views ==='
DROP MATERIALIZED VIEW IF EXISTS mv_customer_totals;
CREATE MATERIALIZED VIEW mv_customer_totals AS
SELECT customer_id, count(*) AS orders, sum(amount) AS total FROM u_orders GROUP BY customer_id;
CREATE UNIQUE INDEX ON mv_customer_totals (customer_id);   -- required for REFRESH ... CONCURRENTLY
ANALYZE mv_customer_totals;

-- Querying the base table vs the view (PostgreSQL never rewrites one into the other for you)
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY ON)
SELECT total FROM (SELECT customer_id, sum(amount) AS total FROM u_orders GROUP BY customer_id) t WHERE customer_id = 777;
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY ON)
SELECT total FROM mv_customer_totals WHERE customer_id = 777;

-- The view is stale until refreshed; CONCURRENTLY keeps it readable during the refresh,
-- at the price of computing a diff (it is NOT incremental maintenance: it recomputes everything)
INSERT INTO u_orders VALUES (400001, 777, 5000);
SELECT total AS stale_total FROM mv_customer_totals WHERE customer_id = 777;
REFRESH MATERIALIZED VIEW CONCURRENTLY mv_customer_totals;
SELECT total AS fresh_total FROM mv_customer_totals WHERE customer_id = 777;

\echo '=== 7. Sampling beats the independence assumption on a correlated join ==='
DROP TABLE IF EXISTS s_users, s_events;
CREATE TABLE s_users  AS SELECT g AS id, CASE WHEN g % 10 = 0 THEN 'premium' ELSE 'free' END AS plan
FROM   generate_series(1, 100000) g;
-- premium users generate 20x more events: plan and event volume are correlated across the join
CREATE TABLE s_events AS
SELECT u.id AS user_id, e AS seq FROM s_users u,
       generate_series(1, CASE WHEN u.plan = 'premium' THEN 40 ELSE 2 END) e;
ANALYZE s_users, s_events;

-- Planner: |events| x sel(plan = premium) = 580K x 10% -> ~58K.  Truth: 400K (7x more).
EXPLAIN SELECT count(*) FROM s_events e JOIN s_users u ON u.id = e.user_id WHERE u.plan = 'premium';
SELECT count(*) AS true_rows FROM s_events e JOIN s_users u ON u.id = e.user_id WHERE u.plan = 'premium';

-- Estimate from a 1% Bernoulli sample of the big side, scaled up
SELECT round(count(*) * 100) AS sample_estimate
FROM   s_events e TABLESAMPLE BERNOULLI (1) REPEATABLE (7)
JOIN   s_users u ON u.id = e.user_id WHERE u.plan = 'premium';

\echo '=== Done. ==='
