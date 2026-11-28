-- =============================================================================
-- Lab 02 — Storage: files, pages and tuples
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/02-storage-and-pages.sql
-- Needs: pageinspect, pg_freespacemap, pg_visibility (installed by 00-setup.sql)
-- =============================================================================
\pset pager off
SET client_min_messages = warning;

\echo '=== 1. A table is a file of 8 KiB pages ==='
DROP TABLE IF EXISTS accounts;
CREATE TABLE accounts (
    id      int PRIMARY KEY,
    owner   text NOT NULL,
    balance numeric(12,2) NOT NULL
) WITH (autovacuum_enabled = off);   -- keep autovacuum from changing pages under us

INSERT INTO accounts
SELECT g, 'owner_' || g, 1000
FROM   generate_series(1, 1000) g;

SELECT current_setting('block_size')                         AS block_size,
       pg_relation_filepath('accounts')                      AS file,
       pg_relation_size('accounts')                          AS bytes,
       pg_relation_size('accounts') / current_setting('block_size')::int AS pages;

-- ctid = (block number, line pointer).  It is the physical address of a tuple.
SELECT ctid, * FROM accounts ORDER BY id LIMIT 5;

-- How many tuples ended up in each page?
SELECT (ctid::text::point)[0]::int AS block, count(*) AS tuples
FROM   accounts GROUP BY 1 ORDER BY 1;

\echo '=== 2. The page header of block 0 ==='
-- lower = end of line-pointer array, upper = start of tuple data.
-- free space on the page = upper - lower.
SELECT lsn, checksum, flags, lower, upper, special, pagesize, version, prune_xid,
       upper - lower AS free_bytes
FROM   page_header(get_raw_page('accounts', 0));

\echo '=== 3. Line pointers and tuple headers on block 0 (first 5) ==='
-- lp_off = byte offset of the tuple inside the page (tuples grow from the END),
-- lp_len = tuple length, t_xmin = inserting transaction, t_xmax = 0 (alive).
SELECT lp, lp_off, lp_flags, lp_len, t_xmin, t_xmax, t_ctid, t_hoff
FROM   heap_page_items(get_raw_page('accounts', 0))
ORDER  BY lp
LIMIT  5;

\echo '=== 4. UPDATE = insert a new version + mark the old one dead (MVCC) ==='
SELECT ctid, xmin, xmax, * FROM accounts WHERE id = 1;

BEGIN;
UPDATE accounts SET balance = balance + 50 WHERE id = 1;

-- The visible row has moved to a new ctid (block 0 was full, so it went to the last page) ...
SELECT ctid, xmin, xmax, * FROM accounts WHERE id = 1;

-- ... while the old version is still physically on block 0, with xmax = our XID and
-- t_ctid pointing at the new version.  lp_flags 1 = LP_NORMAL.
SELECT lp, lp_flags, t_xmin, t_xmax, t_ctid
FROM   heap_page_items(get_raw_page('accounts', 0))
WHERE  lp = 1;
COMMIT;

-- Once no snapshot can see the old version any more, the next reader of the (full)
-- page "prunes" it opportunistically: the tuple's space is reclaimed and the line
-- pointer becomes LP_DEAD (lp_flags 3) until VACUUM sets it free.
SELECT count(*) FROM accounts WHERE id BETWEEN 1 AND 157;
SELECT lp, lp_flags, lp_len, t_xmin, t_xmax, t_ctid
FROM   heap_page_items(get_raw_page('accounts', 0))
WHERE  lp = 1;

\echo '=== 5. Alignment padding: column order changes the size of every row ==='
SELECT pg_column_size(ROW(true, 1::bigint, true, 2::bigint)) AS bool_bigint_bool_bigint,
       pg_column_size(ROW(1::bigint, 2::bigint, true, true)) AS bigint_bigint_bool_bool;

DROP TABLE IF EXISTS pad_bad, pad_good;
CREATE TABLE pad_bad  (a boolean, b bigint, c boolean, d bigint, e boolean, f bigint);
CREATE TABLE pad_good (b bigint, d bigint, f bigint, a boolean, c boolean, e boolean);
INSERT INTO pad_bad  SELECT true, g, false, g, true, g FROM generate_series(1, 100000) g;
INSERT INTO pad_good SELECT g, g, g, true, false, true FROM generate_series(1, 100000) g;

SELECT 'pad_bad'  AS tbl, pg_size_pretty(pg_relation_size('pad_bad'))  AS size
UNION ALL
SELECT 'pad_good',        pg_size_pretty(pg_relation_size('pad_good'));

SELECT round(100.0 * (1 - pg_relation_size('pad_good')::numeric
                        / pg_relation_size('pad_bad')), 1) AS percent_saved;

-- The catalog tells you each type's alignment (c=1, s=2, i=4, d=8 bytes)
SELECT typname, typlen, typalign
FROM   pg_type WHERE typname IN ('bool', 'int2', 'int4', 'int8', 'text', 'numeric', 'timestamptz')
ORDER  BY typname;

\echo '=== 6. TOAST: values that do not fit in a page ==='
DROP TABLE IF EXISTS documents;
CREATE TABLE documents (id int PRIMARY KEY, body text);

-- Row 1: 1 MB of random-ish (poorly compressible) text -> stored out-of-line, uncompressed
INSERT INTO documents
SELECT 1, string_agg(md5(g::text), '') FROM generate_series(1, 32768) g;
-- Row 2: 1 MB of highly repetitive text -> compressed first (method = default_toast_compression)
INSERT INTO documents
SELECT 2, repeat('database internals ', 55189);

SELECT c.relname, t.relname AS toast_table,
       pg_size_pretty(pg_relation_size(c.oid))           AS main_size,
       pg_size_pretty(pg_relation_size(c.reltoastrelid)) AS toast_size
FROM   pg_class c JOIN pg_class t ON t.oid = c.reltoastrelid
WHERE  c.relname = 'documents';

SELECT id,
       length(body)                AS logical_bytes,
       pg_column_size(body)        AS stored_bytes,   -- after compression (if any)
       pg_column_compression(body) AS method          -- NULL = not compressed
FROM   documents ORDER BY id;

-- The tuples in the main heap are tiny: 24-byte header + int + 18-byte TOAST pointer.
SELECT lp, lp_len FROM heap_page_items(get_raw_page('documents', 0));

-- The TOAST table holds each value as a chain of ~2 KB chunks (chunk_id = value, chunk_seq = order)
SELECT reltoastrelid::regclass AS toast_rel FROM pg_class WHERE relname = 'documents' \gset
SELECT chunk_id, count(*) AS chunks, sum(length(chunk_data)) AS bytes, max(length(chunk_data)) AS chunk_size
FROM   :toast_rel GROUP BY chunk_id ORDER BY chunk_id;

\echo '=== 7. Free Space Map and Visibility Map ==='
DELETE FROM accounts WHERE id % 2 = 0;      -- half the rows become dead tuples

-- Before VACUUM: the FSM does not know about the space yet; VM bits are 0.
SELECT * FROM pg_freespace('accounts') LIMIT 3;
SELECT * FROM pg_visibility_map('accounts') LIMIT 3;

VACUUM accounts;

-- After VACUUM: dead tuples are reclaimed, the FSM records free space,
-- and pages with only visible tuples get the all_visible bit (enables index-only scans).
SELECT * FROM pg_freespace('accounts') LIMIT 3;
SELECT * FROM pg_visibility_map('accounts') LIMIT 3;

-- pgstattuple gives the same picture as percentages
SELECT tuple_count, dead_tuple_count, round(free_percent::numeric, 1) AS free_pct
FROM   pgstattuple('accounts');

\echo '=== Done. Exercise: compute by hand how many (int,int) rows fit in one page. ==='
