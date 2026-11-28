-- =============================================================================
-- Lab 01 — Architecture: looking at the DBMS from the inside
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/01-architecture.sql
-- =============================================================================
\pset pager off
\echo '=== 1. Version and the processes that make up the server ==='
SELECT version();

-- One row per backend (client connection) and per background process.
SELECT pid, backend_type, state
FROM   pg_stat_activity
ORDER  BY backend_type;

\echo '=== 2. Key memory / storage settings ==='
SELECT name, setting, unit, short_desc
FROM   pg_settings
WHERE  name IN ('block_size', 'shared_buffers', 'work_mem', 'maintenance_work_mem',
                'wal_buffers', 'wal_level', 'max_connections', 'io_method',
                'effective_cache_size', 'random_page_cost', 'seq_page_cost')
ORDER  BY name;

\echo '=== 3. The catalog is just tables: describe a table using the catalog ==='
DROP TABLE IF EXISTS customers, orders CASCADE;
CREATE TABLE customers (id int PRIMARY KEY, name text NOT NULL, country text);
CREATE TABLE orders (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_id int REFERENCES customers(id),
    total       numeric(10,2),
    created_at  timestamptz DEFAULT now()
);

INSERT INTO customers
SELECT g, 'customer ' || g, (ARRAY['EG','US','DE','JP'])[1 + g % 4]
FROM   generate_series(1, 10000) g;

INSERT INTO orders (customer_id, total, created_at)
SELECT 1 + (random() * 9999)::int,
       round((random() * 500)::numeric, 2),
       now() - random() * interval '90 days'
FROM   generate_series(1, 200000);

CREATE INDEX ON orders (created_at);
ANALYZE customers, orders;

-- pg_class = relations, pg_attribute = columns, pg_type = types
SELECT a.attnum, a.attname, t.typname, t.typlen, t.typalign, a.attnotnull
FROM   pg_attribute a
JOIN   pg_type t ON t.oid = a.atttypid
WHERE  a.attrelid = 'orders'::regclass AND a.attnum > 0
ORDER  BY a.attnum;

-- Where does the table live on disk?  ($PGDATA/base/<db oid>/<relfilenode>)
SELECT relname, oid, relfilenode, relpages, reltuples::bigint,
       pg_relation_filepath(oid) AS file,
       pg_size_pretty(pg_relation_size(oid)) AS size
FROM   pg_class
WHERE  relname IN ('customers', 'orders', 'orders_pkey', 'orders_created_at_idx');

\echo '=== 4. One query through every layer ==='
-- Planning time      -> parser + rewriter + optimizer
-- Buffers: hit/read  -> buffer manager
-- Index Scan / Hash  -> access methods + executor
EXPLAIN (ANALYZE, BUFFERS, SETTINGS)
SELECT o.id, c.name, o.total
FROM   orders o JOIN customers c ON c.id = o.customer_id
WHERE  o.created_at >= now() - interval '1 day'
ORDER  BY o.total DESC
LIMIT  10;

\echo '=== 5. An UPDATE also touches the WAL (log manager) ==='
EXPLAIN (ANALYZE, BUFFERS, WAL)
UPDATE orders SET total = total + 1 WHERE id = 42;
