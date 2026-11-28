-- =============================================================================
-- Lab 14 — Build a column store in SQL: DSM, encodings, PAX row groups, zone maps
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/14-columnar-storage-and-compression.sql
-- =============================================================================
\pset pager off
SET client_min_messages = warning;
SET max_parallel_workers_per_gather = 0;
SELECT setseed(0.14);

\echo '=== 0. Source data: 1M sales rows (row store = NSM) ==='
DROP SCHEMA IF EXISTS col CASCADE;
CREATE SCHEMA col;

CREATE TABLE col.sales_nsm AS
SELECT g                                                          AS id,
       timestamptz '2026-01-01' + g * interval '7 seconds'        AS sold_at,   -- increasing
       (ARRAY['Cairo','Giza','Alexandria','Riyadh','Jeddah','Dubai','Doha','Amman'])
           [1 + floor(random() * 8)::int]                         AS city,      -- 8 distinct
       1000 + floor(random() * 50)::int                           AS store_id,  -- 1000..1049
       round((random() * 500)::numeric, 2)                        AS amount,
       floor(random() * 5)::int                                   AS quantity   -- 0..4
FROM   generate_series(1, 1000000) g;
VACUUM ANALYZE col.sales_nsm;

SELECT pg_size_pretty(pg_relation_size('col.sales_nsm')) AS row_store_size;

\echo '=== 1. DSM: one table per column (position, value) ==='
CREATE TABLE col.c_amount   AS SELECT id AS pos, amount   FROM col.sales_nsm;
CREATE TABLE col.c_city     AS SELECT id AS pos, city     FROM col.sales_nsm;
CREATE TABLE col.c_quantity AS SELECT id AS pos, quantity FROM col.sales_nsm;
VACUUM ANALYZE col.c_amount, col.c_city, col.c_quantity;

-- SUM(amount) only needs ONE column: compare pages read
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY OFF) SELECT sum(amount) FROM col.sales_nsm;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY OFF) SELECT sum(amount) FROM col.c_amount;
-- (In PostgreSQL every DSM row still pays a 24-byte tuple header + the position column.
--  Real column stores store positions implicitly and values densely, so the win is much larger.)

\echo '=== 2. Dictionary encoding (order-preserving) ==='
CREATE TABLE col.dict_city AS
SELECT (row_number() OVER (ORDER BY city) - 1)::smallint AS code, city
FROM   (SELECT DISTINCT city FROM col.sales_nsm) d;
SELECT * FROM col.dict_city ORDER BY code;

CREATE TABLE col.c_city_codes AS
SELECT s.id AS pos, d.code
FROM   col.sales_nsm s JOIN col.dict_city d USING (city);

SELECT sum(pg_column_size(city))   AS bytes_as_text,
       count(*) * 2                AS bytes_as_smallint_codes,
       count(*) * 3 / 8            AS bytes_bitpacked_3bit_codes   -- 8 values -> 3 bits
FROM   col.sales_nsm;

-- Predicates run on the CODES: translate the constant once, then compare integers.
-- Order preservation makes ranges work too: city BETWEEN 'Cairo' AND 'Doha' -> code BETWEEN 1 AND 2
SELECT min(code), max(code) FROM col.dict_city WHERE city BETWEEN 'Cairo' AND 'Doha';
SELECT count(*) AS rows_cairo_to_doha FROM col.c_city_codes
WHERE  code BETWEEN (SELECT min(code) FROM col.dict_city WHERE city >= 'Cairo')
                AND (SELECT max(code) FROM col.dict_city WHERE city <= 'Doha');

\echo '=== 3. Run-length encoding: worthless unsorted, excellent sorted ==='
-- number of runs = number of positions where the value differs from the previous one
WITH unsorted AS (
    SELECT code, lag(code) OVER (ORDER BY pos) AS prev FROM col.c_city_codes
), sorted AS (
    SELECT code, lag(code) OVER (ORDER BY code, pos) AS prev FROM col.c_city_codes
)
SELECT (SELECT count(*) FROM unsorted WHERE prev IS DISTINCT FROM code) AS runs_unsorted,
       (SELECT count(*) FROM sorted   WHERE prev IS DISTINCT FROM code) AS runs_sorted,
       1000000                                                         AS values;

-- The RLE representation of the sorted column: (value, run length)
SELECT d.city, r.code, r.run_length
FROM  (SELECT code, count(*) AS run_length FROM col.c_city_codes GROUP BY code) r
JOIN   col.dict_city d USING (code) ORDER BY r.code;

-- COUNT ... GROUP BY on RLE data = sum of run lengths: 8 entries touched instead of 1M rows

\echo '=== 4. Frame of reference + bit-packing, per block of 8192 values ==='
-- bits(x) = number of bits to store values 0..x
CREATE FUNCTION col.bits(x bigint) RETURNS int LANGUAGE sql IMMUTABLE AS
$$ SELECT CASE WHEN x <= 0 THEN 0 ELSE floor(log(2, x))::int + 1 END $$;

WITH blocks AS (
    SELECT (id - 1) / 8192 AS blk, min(store_id) AS base, max(store_id) AS mx, count(*) AS n
    FROM   col.sales_nsm GROUP BY 1
)
SELECT col.bits(1049)                                       AS bits_plain_int,
       max(col.bits(mx - base))                             AS bits_after_for,
       pg_size_pretty(sum(n) * 4)                           AS size_int4,
       pg_size_pretty(sum(n * col.bits(mx - base) / 8 + 4)) AS size_for_bitpacked   -- +4 bytes base/block
FROM   blocks;

\echo '=== 5. Delta encoding of timestamps ==='
WITH d AS (
    SELECT extract(epoch FROM sold_at - lag(sold_at) OVER (ORDER BY id))::bigint AS delta
    FROM   col.sales_nsm
)
SELECT min(delta), max(delta), count(DISTINCT delta) AS distinct_deltas,
       '8 bytes/value -> ' || col.bits(max(delta)) || ' bits/value, or ONE RLE run' AS result
FROM   d WHERE delta IS NOT NULL;

\echo '=== 6. PAX: column segments per 8192-row group, compressed by TOAST ==='
CREATE TABLE col.sales_pax (
    row_group int PRIMARY KEY,
    n         int,
    amount    numeric[],
    city_code smallint[],
    quantity  int[],
    store_id  int[]
);
ALTER TABLE col.sales_pax ALTER COLUMN amount    SET COMPRESSION pglz;
ALTER TABLE col.sales_pax ALTER COLUMN city_code SET COMPRESSION pglz;
ALTER TABLE col.sales_pax ALTER COLUMN quantity  SET COMPRESSION pglz;
ALTER TABLE col.sales_pax ALTER COLUMN store_id  SET COMPRESSION pglz;

INSERT INTO col.sales_pax
SELECT (s.id - 1) / 8192, count(*),
       array_agg(s.amount ORDER BY s.id), array_agg(c.code ORDER BY s.id),
       array_agg(s.quantity ORDER BY s.id), array_agg(s.store_id ORDER BY s.id)
FROM   col.sales_nsm s JOIN col.c_city_codes c ON c.pos = s.id
GROUP  BY 1;

SELECT pg_size_pretty(pg_total_relation_size('col.sales_nsm')) AS nsm_total,
       pg_size_pretty(pg_total_relation_size('col.sales_pax')) AS pax_total;

-- Per-column compressed sizes: low-entropy columns compress best
SELECT 'amount' AS column_segment, pg_size_pretty(sum(pg_column_size(amount))) AS stored,
       round(sum(pg_column_size(amount)) * 100.0 / sum(n * 8), 1) AS pct_of_8_bytes_per_value
FROM col.sales_pax
UNION ALL SELECT 'city_code', pg_size_pretty(sum(pg_column_size(city_code))),
       round(sum(pg_column_size(city_code)) * 100.0 / sum(n * 8), 1) FROM col.sales_pax
UNION ALL SELECT 'quantity',  pg_size_pretty(sum(pg_column_size(quantity))),
       round(sum(pg_column_size(quantity)) * 100.0 / sum(n * 8), 1) FROM col.sales_pax
UNION ALL SELECT 'store_id',  pg_size_pretty(sum(pg_column_size(store_id))),
       round(sum(pg_column_size(store_id)) * 100.0 / sum(n * 8), 1) FROM col.sales_pax;

-- Same with lz4 (faster to decompress, usually slightly larger)
CREATE TABLE col.sales_pax_lz4 (LIKE col.sales_pax);
ALTER TABLE col.sales_pax_lz4 ALTER COLUMN amount    SET COMPRESSION lz4;
ALTER TABLE col.sales_pax_lz4 ALTER COLUMN city_code SET COMPRESSION lz4;
ALTER TABLE col.sales_pax_lz4 ALTER COLUMN quantity  SET COMPRESSION lz4;
ALTER TABLE col.sales_pax_lz4 ALTER COLUMN store_id  SET COMPRESSION lz4;
INSERT INTO col.sales_pax_lz4 SELECT * FROM col.sales_pax;
SELECT pg_size_pretty(pg_total_relation_size('col.sales_pax'))     AS pax_pglz,
       pg_size_pretty(pg_total_relation_size('col.sales_pax_lz4')) AS pax_lz4;

-- A query that touches one column only de-TOASTs that column's segments
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT sum(q) FROM col.sales_pax, unnest(quantity) AS q;

\echo '=== 7. Zone maps: skip row groups whose [min, max] cannot match ==='
CREATE TABLE col.zone_map AS
SELECT (id - 1) / 8192 AS row_group, min(amount) AS amount_min, max(amount) AS amount_max,
       min(sold_at) AS ts_min, max(sold_at) AS ts_max
FROM   col.sales_nsm GROUP BY 1;

-- Predicate on a CLUSTERED column (sold_at increases with id): almost every group is skipped
SELECT count(*) FILTER (WHERE ts_max >= '2026-02-01' AND ts_min < '2026-02-02') AS groups_to_read,
       count(*) AS total_groups
FROM   col.zone_map;

-- Predicate on an UNCLUSTERED column (random amount): ~85% of groups overlap, little is skipped
SELECT count(*) FILTER (WHERE amount_max >= 499.90) AS groups_to_read, count(*) AS total_groups
FROM   col.zone_map;

-- Sort the data by amount and rebuild the zone map: now the same predicate skips almost everything
CREATE TABLE col.zone_map_sorted AS
WITH s AS (SELECT amount, row_number() OVER (ORDER BY amount) AS rn FROM col.sales_nsm)
SELECT (rn - 1) / 8192 AS row_group, min(amount) AS amount_min, max(amount) AS amount_max
FROM   s GROUP BY 1;
SELECT count(*) FILTER (WHERE amount_max >= 499.90) AS groups_to_read_after_sorting, count(*) AS total_groups
FROM   col.zone_map_sorted;

\echo '=== Done. ==='
