-- =============================================================================
-- Lab 12 — SQLite internals: file header, b-trees, bytecode, planner, WAL, freelist
-- Run with the official sqlite3 CLI (it ships the dbstat and sqlite_dbpage tables):
--     sqlite3 /tmp/lab12.db ".read labs/12-sqlite-internals.sql"
-- Use a FILE database (not :memory:) so there is a real file, journal and WAL.
-- =============================================================================
.headers on
.mode box
PRAGMA journal_mode = DELETE;
PRAGMA foreign_keys = OFF;
DROP TABLE IF EXISTS t_rowid;
DROP TABLE IF EXISTS t_ipk;
DROP TABLE IF EXISTS t_norowid;
DROP TABLE IF EXISTS blobs;
DROP TABLE IF EXISTS loose;
DROP TABLE IF EXISTS strict_t;
DROP TABLE IF EXISTS a;
DROP TABLE IF EXISTS b;
DROP TABLE IF EXISTS header_demo;
DROP TABLE IF EXISTS sqlite_stat1;
VACUUM;

.print '=== 1. The 100-byte database header, decoded byte by byte ==='
PRAGMA user_version = 12;
PRAGMA application_id = 1146045524;        -- 0x444F4454 = "DODT" in ASCII
CREATE TABLE header_demo (x INT);          -- an empty file has no schema yet; give it one

SELECT CAST(substr(data, 1, 15) AS TEXT) AS magic_string
FROM   sqlite_dbpage WHERE pgno = 1;

-- Big-endian integers: convert each field's hex digits to a number with a recursive CTE
WITH f(field, off, len) AS (VALUES
        ('page_size', 16, 2), ('write_version (1=journal,2=WAL)', 18, 1),
        ('read_version', 19, 1), ('reserved_bytes_per_page', 20, 1),
        ('file_change_counter', 24, 4), ('database_size_pages', 28, 4),
        ('first_freelist_trunk', 32, 4), ('freelist_pages', 36, 4),
        ('schema_cookie', 40, 4), ('schema_format', 44, 4),
        ('text_encoding (1=UTF-8)', 56, 4), ('user_version', 60, 4),
        ('application_id', 68, 4), ('sqlite_version_number', 96, 4)),
     h AS (SELECT field, off, hex(substr((SELECT data FROM sqlite_dbpage WHERE pgno = 1), off + 1, len)) AS hx
           FROM f),
     d(field, off, hx, i, v) AS (
           SELECT field, off, hx, 1, 0 FROM h
           UNION ALL
           SELECT field, off, hx, i + 1, v * 16 + instr('0123456789ABCDEF', substr(hx, i, 1)) - 1
           FROM d WHERE i <= length(hx))
SELECT off AS byte_offset, field, hx AS raw_hex, v AS value
FROM   d WHERE i = length(hx) + 1 ORDER BY off;

-- The same facts through PRAGMAs
SELECT * FROM pragma_page_size, pragma_page_count, pragma_freelist_count,
              pragma_schema_version, pragma_user_version, pragma_encoding;

.print '=== 2. Three ways to store the same table ==='
-- (a) implicit rowid + a separate UNIQUE index for "id INT PRIMARY KEY"
CREATE TABLE t_rowid   (id INT PRIMARY KEY, cat INT, score INT, name TEXT);
-- (b) INTEGER PRIMARY KEY = alias of the rowid: the table b-tree IS the PK index
CREATE TABLE t_ipk     (id INTEGER PRIMARY KEY, cat INT, score INT, name TEXT);
-- (c) WITHOUT ROWID: stored as an index b-tree clustered on the PRIMARY KEY (like InnoDB)
CREATE TABLE t_norowid (id INTEGER PRIMARY KEY, cat INT, score INT, name TEXT) WITHOUT ROWID;

WITH RECURSIVE g(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM g WHERE n < 100000)
INSERT INTO t_ipk SELECT n, n % 5, n % 1000, 'name-' || n FROM g;
INSERT INTO t_rowid   SELECT * FROM t_ipk;
INSERT INTO t_norowid SELECT * FROM t_ipk;

-- The catalog: every table and index is a b-tree with a root page
SELECT type, name, tbl_name, rootpage FROM sqlite_schema ORDER BY rootpage;

-- Root page type byte: 0x0D table leaf, 0x05 table interior, 0x0A index leaf, 0x02 index interior
SELECT s.name, s.rootpage,
       hex(substr(p.data, CASE WHEN s.rootpage = 1 THEN 101 ELSE 1 END, 1)) AS page_type_byte
FROM   sqlite_schema s JOIN sqlite_dbpage p ON p.pgno = s.rootpage
ORDER  BY s.rootpage;

.print '=== 3. Map every b-tree with dbstat: depth, page types, fill factor ==='
SELECT name,
       count(*)                                           AS pages,
       sum(pagetype = 'internal')                         AS interior,
       sum(pagetype = 'leaf')                             AS leaves,
       sum(pagetype = 'overflow')                         AS overflow,
       max(length(path) - length(replace(path, '/', ''))) AS depth,
       round(100.0 * sum(pgsize - unused) / sum(pgsize), 1) AS pct_used
FROM   dbstat
WHERE  name IN ('t_rowid', 'sqlite_autoindex_t_rowid_1', 't_ipk', 't_norowid')
GROUP  BY name ORDER BY name;
-- t_rowid needs TWO b-trees (table + autoindex); t_ipk and t_norowid need one.

-- The path of each page: '/' is the root, '/000/' its first child, ...
SELECT name, path, pageno, pagetype, ncell, payload, unused
FROM   dbstat WHERE name = 't_ipk' ORDER BY path LIMIT 6;

.print '=== 4. Overflow pages for large values ==='
CREATE TABLE blobs (id INTEGER PRIMARY KEY, data BLOB);
INSERT INTO blobs VALUES (1, randomblob(20000)), (2, randomblob(100));
SELECT name, pagetype, count(*) AS pages FROM dbstat WHERE name = 'blobs' GROUP BY pagetype;
-- 20000 bytes on 4096-byte pages: ~4000 bytes stay in the leaf, the rest is a chain of ~4 overflow pages

.print '=== 5. VDBE bytecode: the program SQLite actually runs ==='
EXPLAIN SELECT name FROM t_ipk WHERE id = 42;
-- OpenRead (open a cursor on the root page) -> SeekRowid -> Column -> ResultRow -> Halt

.print '=== 6. Query plans ==='
EXPLAIN QUERY PLAN SELECT name FROM t_ipk   WHERE id = 42;     -- USING INTEGER PRIMARY KEY (rowid=?)
EXPLAIN QUERY PLAN SELECT name FROM t_rowid WHERE id = 42;     -- index lookup, then table lookup by rowid
EXPLAIN QUERY PLAN SELECT name FROM t_norowid WHERE id = 42;   -- USING PRIMARY KEY (clustered)

CREATE INDEX t_ipk_cat_name ON t_ipk (cat, name);
EXPLAIN QUERY PLAN SELECT name FROM t_ipk WHERE cat = 3;       -- USING COVERING INDEX
EXPLAIN QUERY PLAN SELECT * FROM t_ipk ORDER BY score;         -- USE TEMP B-TREE FOR ORDER BY

-- A join without any useful index: SQLite builds an AUTOMATIC (transient) index
CREATE TABLE a (x INT, payload TEXT);
CREATE TABLE b (x INT, payload TEXT);
WITH RECURSIVE g(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM g WHERE n < 5000)
INSERT INTO a SELECT n, 'a' || n FROM g;
INSERT INTO b SELECT x, 'b' || x FROM a;
EXPLAIN QUERY PLAN SELECT count(*) FROM a JOIN b ON a.x = b.x;

-- Skip-scan: index on (cat, score), query only on score.  Needs statistics first.
CREATE INDEX t_ipk_cat_score ON t_ipk (cat, score);
EXPLAIN QUERY PLAN SELECT count(*) FROM t_ipk WHERE score = 7;  -- before ANALYZE: full scan
ANALYZE;
SELECT tbl, idx, stat FROM sqlite_stat1 WHERE tbl = 't_ipk';     -- "rows  avg-rows-per-cat  avg-rows-per-(cat,score)"
EXPLAIN QUERY PLAN SELECT count(*) FROM t_ipk WHERE score = 7;  -- (ANY(cat) AND score=?)  = skip-scan

.print '=== 7. WAL mode: appending frames instead of overwriting pages ==='
PRAGMA journal_mode = WAL;
PRAGMA wal_autocheckpoint = 0;           -- disable auto-checkpoint for the demo
UPDATE t_ipk SET name = upper(name) WHERE id <= 20000;
-- busy | log = frames in the WAL | checkpointed = frames copied back to the db file
PRAGMA wal_checkpoint(PASSIVE);
UPDATE t_ipk SET name = lower(name) WHERE id <= 20000;
PRAGMA wal_checkpoint(TRUNCATE);         -- copy everything back and truncate the WAL to 0 bytes
PRAGMA wal_autocheckpoint = 1000;
PRAGMA journal_mode = DELETE;

.print '=== 8. The freelist and VACUUM ==='
SELECT page_count, freelist_count FROM pragma_page_count, pragma_freelist_count;
DELETE FROM t_rowid WHERE id <= 80000;
DELETE FROM t_norowid;
SELECT page_count, freelist_count FROM pragma_page_count, pragma_freelist_count;   -- file did NOT shrink
VACUUM;
SELECT page_count, freelist_count FROM pragma_page_count, pragma_freelist_count;   -- rebuilt and compacted

.print '=== 9. Dynamic typing: type affinity vs STRICT ==='
CREATE TABLE loose (i INTEGER, t TEXT, n NUMERIC, r REAL, x);
INSERT INTO loose VALUES ('123', 123, '1e3', '4', '123');
INSERT INTO loose VALUES ('abc', 4.5, 'xyz', 'abc', 7);
SELECT i, typeof(i), t, typeof(t), n, typeof(n), r, typeof(r), x, typeof(x) FROM loose;

CREATE TABLE strict_t (i INTEGER, t TEXT) STRICT;
INSERT INTO strict_t VALUES ('123', 'ok');        -- '123' is losslessly convertible: accepted as 123
SELECT i, typeof(i) FROM strict_t;
.print '--- the next statement is EXPECTED to fail: cannot store TEXT value in INTEGER column'
INSERT INTO strict_t VALUES ('abc', 'fails');

.print '=== Done. Also try:  .dbinfo   .schema   .expert   .eqp on   in the sqlite3 shell ==='
