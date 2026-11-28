-- =============================================================================
-- Lab 07 — Inside the optimizer: statistics, estimates and costs
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/07-query-optimization.sql
-- =============================================================================
\pset pager off
SET client_min_messages = warning;
SET max_parallel_workers_per_gather = 0;   -- keep cost formulas simple
SELECT setseed(0.42);                      -- reproducible random data

\echo '=== 0. Data with skew and correlated columns ==='
DROP TABLE IF EXISTS people CASCADE;
CREATE TABLE people (
    id      int PRIMARY KEY,
    country text,
    city    text,              -- functionally dependent on country
    score   double precision,  -- continuous, uniform 0..1000 -> histogram
    status  text               -- heavily skewed
);

INSERT INTO people
SELECT g, c.country, c.city, random() * 1000,
       CASE WHEN g % 1000 = 0 THEN 'banned' WHEN g % 10 = 0 THEN 'inactive' ELSE 'active' END
FROM   generate_series(1, 500000) g
CROSS  JOIN LATERAL (
    SELECT * FROM (VALUES ('EG','Cairo'), ('EG','Alexandria'), ('US','New York'),
                          ('US','Chicago'), ('DE','Berlin'), ('DE','Munich'),
                          ('JP','Tokyo'), ('JP','Osaka'), ('BR','Sao Paulo'), ('BR','Rio'))
           AS v(country, city)
    OFFSET (g % 10) LIMIT 1          -- each city = 10% of rows, each country = 20%
) c;

CREATE INDEX people_status ON people (status);
CREATE INDEX people_score  ON people (score);
ANALYZE people;

\echo '=== 1. What ANALYZE stored (pg_stats) ==='
SELECT attname, null_frac, n_distinct, most_common_vals, most_common_freqs, correlation
FROM   pg_stats WHERE tablename = 'people' AND attname IN ('country', 'city', 'status');

SELECT attname, n_distinct, array_length(histogram_bounds::text::float8[], 1) AS histogram_bounds,
       (histogram_bounds::text::float8[])[1:5] AS first_bounds
FROM   pg_stats WHERE tablename = 'people' AND attname = 'score';

\echo '=== 2. Estimate an equality on an MCV value by hand ==='
-- planner: rows = reltuples * most_common_freq('inactive')
SELECT c.reltuples::bigint AS reltuples,
       s.most_common_freqs[array_position(s.most_common_vals::text::text[], 'inactive')] AS freq,
       round(c.reltuples * s.most_common_freqs[array_position(s.most_common_vals::text::text[], 'inactive')]) AS my_estimate
FROM   pg_class c, pg_stats s
WHERE  c.relname = 'people' AND s.tablename = 'people' AND s.attname = 'status';

EXPLAIN SELECT * FROM people WHERE status = 'inactive';   -- compare "rows="

\echo '=== 3. Estimate a range predicate from the histogram by hand ==='
-- selectivity(score < 250) = (full buckets below 250 + fraction of the partial bucket) / #buckets
WITH h AS (
    SELECT b, i, lead(b) OVER (ORDER BY i) AS nb, count(*) OVER () - 1 AS nbuckets
    FROM   pg_stats, unnest(histogram_bounds::text::float8[]) WITH ORDINALITY AS u(b, i)
    WHERE  tablename = 'people' AND attname = 'score'
)
SELECT round((((i - 1) + (250 - b) / (nb - b)) / nbuckets)::numeric, 5)  AS selectivity,
       round(((SELECT reltuples FROM pg_class WHERE relname = 'people')
             * ((i - 1) + (250 - b) / (nb - b)) / nbuckets)::numeric)  AS my_estimate
FROM   h WHERE b <= 250 AND nb > 250;

EXPLAIN SELECT * FROM people WHERE score < 250;            -- compare "rows="
SELECT count(*) AS actual FROM people WHERE score < 250;

\echo '=== 4. The cost of a sequential scan, reproduced exactly ==='
-- cost = relpages * seq_page_cost + reltuples * (cpu_tuple_cost + cpu_operator_cost per qual)
SELECT relpages, reltuples::bigint,
       relpages * current_setting('seq_page_cost')::float8
     + reltuples * current_setting('cpu_tuple_cost')::float8                         AS cost_no_filter,
       relpages * current_setting('seq_page_cost')::float8
     + reltuples * (current_setting('cpu_tuple_cost')::float8
                  + current_setting('cpu_operator_cost')::float8)                   AS cost_one_filter
FROM   pg_class WHERE relname = 'people';

EXPLAIN SELECT * FROM people;
EXPLAIN SELECT * FROM people WHERE country = 'EG';

\echo '=== 5. Correlated columns break the independence assumption ==='
-- Truth: Cairo is always in EG -> 10% of rows.  Planner: 20% * 10% = 2%  (5x too low)
EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF)
SELECT * FROM people WHERE country = 'EG' AND city = 'Cairo';

-- GROUP BY on both columns: planner multiplies n_distinct too (5 * 10 = 50 groups, real: 10)
EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF)
SELECT country, city, count(*) FROM people GROUP BY country, city;

-- Fix: teach the planner about the dependency
CREATE STATISTICS people_country_city (dependencies, ndistinct, mcv) ON country, city FROM people;
ANALYZE people;

SELECT statistics_name, attnames, dependencies, n_distinct
FROM   pg_stats_ext WHERE statistics_name = 'people_country_city';

EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF)
SELECT * FROM people WHERE country = 'EG' AND city = 'Cairo';     -- now ~50000

EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF)
SELECT country, city, count(*) FROM people GROUP BY country, city; -- now ~10 groups

\echo '=== 6. The cost model decides between index and sequential scan ==='
-- score is uncorrelated with physical order -> index scan = random I/O
SELECT attname, correlation FROM pg_stats WHERE tablename = 'people' AND attname IN ('id', 'score');

SET random_page_cost = 4;      -- spinning-disk default -> Bitmap Heap Scan
EXPLAIN SELECT * FROM people WHERE score BETWEEN 100 AND 300;
SET random_page_cost = 1.1;    -- SSD / cached data   -> plain Index Scan becomes cheaper
EXPLAIN SELECT * FROM people WHERE score BETWEEN 100 AND 300;
RESET random_page_cost;

\echo '=== 7. Join order search ==='
DROP TABLE IF EXISTS t_small, t_medium, t_large;
CREATE TABLE t_small  AS SELECT g AS id FROM generate_series(1, 100) g;
CREATE TABLE t_medium AS SELECT g AS id, g % 100 + 1 AS small_id FROM generate_series(1, 10000) g;
CREATE TABLE t_large  AS SELECT g AS id, g % 10000 + 1 AS medium_id FROM generate_series(1, 300000) g;
ANALYZE t_small, t_medium, t_large;

-- The query is written in a BAD order: t_large x t_small first (no join predicate
-- between them = a 30-million-row cross product), t_medium last.
-- The planner ignores the written order and searches all orders (DP over subsets):
EXPLAIN (COSTS ON)
SELECT count(*) FROM t_large l CROSS JOIN t_small s
                    JOIN t_medium m ON m.id = l.medium_id AND m.small_id = s.id;

-- join_collapse_limit = 1 forces the order written in the query: compare total cost!
SET join_collapse_limit = 1;
EXPLAIN (COSTS ON)
SELECT count(*) FROM t_large l CROSS JOIN t_small s
                    JOIN t_medium m ON m.id = l.medium_id AND m.small_id = s.id;
RESET join_collapse_limit;

SELECT name, setting FROM pg_settings
WHERE  name IN ('geqo', 'geqo_threshold', 'join_collapse_limit', 'from_collapse_limit');

\echo '=== 8. Prepared statements: custom vs generic plans on skewed data ==='
PREPARE by_status(text) AS SELECT count(*) FROM people WHERE status = $1;

SET plan_cache_mode = force_custom_plan;   -- re-plan with the real value every time
EXPLAIN EXECUTE by_status('banned');       -- 0.1%: estimate ~500 rows (from the MCV list)
EXPLAIN EXECUTE by_status('active');       -- 90%:  estimate ~450000 rows

SET plan_cache_mode = force_generic_plan;  -- one plan for all values: "status = $1"
EXPLAIN EXECUTE by_status('banned');       -- estimate = reltuples / n_distinct = 166667 for ANY value
RESET plan_cache_mode;
DEALLOCATE by_status;

\echo '=== Done. ==='
