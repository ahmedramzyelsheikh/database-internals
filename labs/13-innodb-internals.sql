-- =============================================================================
-- Lab 13 — InnoDB internals from SQL (MySQL 8.4 LTS)
-- Run:  docker compose up -d mysql
--       docker compose exec -T mysql mysql -uroot -proot -t lab < labs/13-innodb-internals.sql
-- -t prints tables.  Two-terminal experiments are at the end (section 9).
-- =============================================================================
SELECT '=== 0. Setup ===' AS section;
SET SESSION cte_max_recursion_depth = 1000000;
SELECT VERSION() AS version,
       @@innodb_page_size AS page_size, @@innodb_buffer_pool_size DIV 1048576 AS buffer_pool_mb,
       @@transaction_isolation AS isolation, @@innodb_flush_log_at_trx_commit AS flush_at_commit,
       @@innodb_redo_log_capacity DIV 1048576 AS redo_capacity_mb,
       @@innodb_doublewrite AS doublewrite, @@innodb_adaptive_hash_index AS ahi,
       @@innodb_change_buffering AS change_buffering;

DROP TABLE IF EXISTS orders_seq, orders_uuid, accounts, lock_demo, flush_test;

SELECT '=== 1. Every table is a clustered B+Tree: find it in the data dictionary ===' AS section;
CREATE TABLE orders_seq (
    id          BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,   -- monotonic key: appends at the right edge
    customer_id INT NOT NULL,
    status      VARCHAR(10) NOT NULL,
    amount      DECIMAL(10,2) NOT NULL,
    note        VARCHAR(100),
    KEY idx_customer (customer_id),
    KEY idx_status_amount (status, amount)
) ENGINE = InnoDB;

INSERT INTO orders_seq (customer_id, status, amount, note)
WITH RECURSIVE seq (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < 200000)
SELECT n % 5000, ELT(1 + n % 4, 'new', 'paid', 'shipped', 'done'), (n % 1000) / 10, CONCAT('order ', n)
FROM   seq;
ANALYZE TABLE orders_seq;

SELECT t.NAME AS table_name, t.SPACE, t.ROW_FORMAT, i.NAME AS index_name, i.INDEX_ID,
       i.PAGE_NO AS root_page, i.TYPE   -- TYPE 3 = clustered (+unique), 0 = secondary
FROM   information_schema.INNODB_TABLES  t
JOIN   information_schema.INNODB_INDEXES i ON i.TABLE_ID = t.TABLE_ID
WHERE  t.NAME = 'lab/orders_seq';

SELECT SPACE, NAME, FILE_SIZE DIV 1048576 AS file_mb, ALLOCATED_SIZE DIV 1048576 AS allocated_mb,
       ROW_FORMAT, SPACE_TYPE
FROM   information_schema.INNODB_TABLESPACES WHERE NAME = 'lab/orders_seq';

-- Hidden columns of the clustered index: DB_TRX_ID, DB_ROLL_PTR (and DB_ROW_ID without a PK)
SELECT i.NAME AS index_name, f.POS, f.NAME AS field
FROM   information_schema.INNODB_INDEXES i
JOIN   information_schema.INNODB_FIELDS  f ON f.INDEX_ID = i.INDEX_ID
JOIN   information_schema.INNODB_TABLES  t ON t.TABLE_ID = i.TABLE_ID
WHERE  t.NAME = 'lab/orders_seq' ORDER BY i.INDEX_ID, f.POS;
-- Note: INNODB_FIELDS lists only the declared key fields; a secondary index on (customer_id)
-- physically stores (customer_id, id): the primary key is appended to every secondary entry.

SELECT '=== 2. Size of each index: persistent statistics ===' AS section;
SELECT index_name, stat_name, stat_value,
       CASE stat_name WHEN 'size' THEN stat_value * @@innodb_page_size DIV 1024 END AS kb,
       stat_description
FROM   mysql.innodb_index_stats
WHERE  database_name = 'lab' AND table_name = 'orders_seq'
  AND  stat_name IN ('size', 'n_leaf_pages', 'n_diff_pfx01')
ORDER  BY index_name, stat_name;

SELECT '=== 3. AUTO_INCREMENT vs random UUID primary key ===' AS section;
CREATE TABLE orders_uuid (
    id          BINARY(16) PRIMARY KEY,                      -- random UUIDv4: inserts land everywhere
    customer_id INT NOT NULL,
    status      VARCHAR(10) NOT NULL,
    amount      DECIMAL(10,2) NOT NULL,
    note        VARCHAR(100),
    KEY idx_customer (customer_id)
) ENGINE = InnoDB;

-- 16-byte keys in random order, like UUIDv4.  (MySQL's UUID() is v1: its leading bytes are the
-- LOW bits of the timestamp, so it is random-ordered too; UUID_TO_BIN(UUID(), 1) swaps them.)
INSERT INTO orders_uuid
WITH RECURSIVE seq (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < 200000)
SELECT UNHEX(MD5(n)), n % 5000, 'new', (n % 1000) / 10, CONCAT('order ', n)
FROM   seq ORDER BY n;                       -- insertion order != key order -> splits everywhere
ANALYZE TABLE orders_uuid;

SELECT table_name, index_name, stat_value AS pages,
       stat_value * @@innodb_page_size DIV 1048576 AS mb
FROM   mysql.innodb_index_stats
WHERE  database_name = 'lab' AND table_name IN ('orders_seq', 'orders_uuid')
  AND  index_name IN ('PRIMARY', 'idx_customer') AND stat_name = 'size'
ORDER  BY index_name, table_name;
-- Random keys: more PRIMARY pages (half-full after splits), and a BIGGER idx_customer,
-- because every secondary entry carries the 16-byte PK instead of an 8-byte BIGINT.

-- Fill factor of leaf pages currently cached in the buffer pool
SELECT TABLE_NAME, INDEX_NAME, COUNT(*) AS cached_pages,
       ROUND(AVG(DATA_SIZE) / @@innodb_page_size * 100, 1) AS avg_fill_pct,
       ROUND(AVG(NUMBER_RECORDS)) AS avg_records_per_page
FROM   information_schema.INNODB_BUFFER_PAGE
WHERE  TABLE_NAME IN ('`lab`.`orders_seq`', '`lab`.`orders_uuid`') AND PAGE_TYPE = 'INDEX'
  AND  INDEX_NAME = 'PRIMARY'
GROUP  BY TABLE_NAME, INDEX_NAME;

-- Rebuilding sorts the rows and refills the pages (like a bulk load, Chapter 04)
OPTIMIZE TABLE orders_uuid;
ANALYZE TABLE orders_uuid;
SELECT table_name, stat_value AS primary_pages_after_rebuild
FROM   mysql.innodb_index_stats
WHERE  database_name = 'lab' AND table_name = 'orders_uuid' AND index_name = 'PRIMARY' AND stat_name = 'size';

SELECT '=== 4. Clustered vs secondary lookups, covering indexes, hash joins ===' AS section;
EXPLAIN FORMAT=TREE SELECT * FROM orders_seq WHERE id = 4242;                 -- PK lookup: done once at optimization ("const")
EXPLAIN FORMAT=TREE SELECT * FROM orders_seq WHERE customer_id = 42;          -- secondary -> PK -> clustered
EXPLAIN FORMAT=TREE SELECT id FROM orders_seq WHERE customer_id = 42;         -- covering: PK is IN the secondary
EXPLAIN FORMAT=TREE SELECT status, SUM(amount) FROM orders_seq
                    WHERE status = 'paid' AND amount > 50 GROUP BY status;     -- covering (status, amount)

-- Hash join (8.0.18+) when there is no index on the join column
EXPLAIN ANALYZE
SELECT COUNT(*) FROM orders_seq s JOIN orders_uuid u ON u.note = s.note WHERE s.id <= 1000;

SELECT '=== 5. Locks: record, gap and next-key locks of YOUR transaction ===' AS section;
CREATE TABLE lock_demo (id INT PRIMARY KEY, k INT, v VARCHAR(10), KEY idx_k (k)) ENGINE = InnoDB;
INSERT INTO lock_demo VALUES (10, 10, 'a'), (20, 20, 'b'), (30, 30, 'c'), (40, 40, 'd');

-- (a) equality on the PRIMARY KEY of an existing row -> a single record lock
START TRANSACTION;
SELECT * FROM lock_demo WHERE id = 20 FOR UPDATE;
SELECT OBJECT_NAME, INDEX_NAME, LOCK_TYPE, LOCK_MODE, LOCK_DATA
FROM   performance_schema.data_locks
WHERE  OBJECT_NAME = 'lock_demo' AND THREAD_ID = PS_CURRENT_THREAD_ID()
ORDER  BY LOCK_TYPE, LOCK_DATA;
-- TABLE IX  +  RECORD X,REC_NOT_GAP on 20
ROLLBACK;

-- (b) a RANGE on the primary key -> next-key locks (record + gap before it)
START TRANSACTION;
SELECT * FROM lock_demo WHERE id BETWEEN 15 AND 30 FOR UPDATE;
SELECT INDEX_NAME, LOCK_MODE, LOCK_DATA
FROM   performance_schema.data_locks
WHERE  OBJECT_NAME = 'lock_demo' AND THREAD_ID = PS_CURRENT_THREAD_ID() AND LOCK_TYPE = 'RECORD'
ORDER  BY LOCK_DATA;
-- X on 20 and 30 = next-key locks: (10,20] and (20,30]  ->  inserting 15 or 25 now blocks
ROLLBACK;

-- (c) equality on a NON-unique index -> next-key lock + a GAP lock after it + PK record lock
START TRANSACTION;
SELECT * FROM lock_demo WHERE k = 20 FOR UPDATE;
SELECT INDEX_NAME, LOCK_MODE, LOCK_DATA
FROM   performance_schema.data_locks
WHERE  OBJECT_NAME = 'lock_demo' AND THREAD_ID = PS_CURRENT_THREAD_ID() AND LOCK_TYPE = 'RECORD'
ORDER  BY INDEX_NAME, LOCK_DATA;
-- idx_k: X on (20,20) and X,GAP on (30,30)   PRIMARY: X,REC_NOT_GAP on 20
ROLLBACK;

-- (d) the same statement at READ COMMITTED: no gap locks
SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
SELECT * FROM lock_demo WHERE k = 20 FOR UPDATE;
SELECT INDEX_NAME, LOCK_MODE, LOCK_DATA
FROM   performance_schema.data_locks
WHERE  OBJECT_NAME = 'lock_demo' AND THREAD_ID = PS_CURRENT_THREAD_ID() AND LOCK_TYPE = 'RECORD'
ORDER  BY INDEX_NAME, LOCK_DATA;
ROLLBACK;
SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ;

-- (e) no usable index -> every scanned record gets locked
START TRANSACTION;
SELECT * FROM lock_demo WHERE v = 'b' FOR UPDATE;
SELECT INDEX_NAME, LOCK_MODE, LOCK_DATA
FROM   performance_schema.data_locks
WHERE  OBJECT_NAME = 'lock_demo' AND THREAD_ID = PS_CURRENT_THREAD_ID() AND LOCK_TYPE = 'RECORD'
ORDER  BY LOCK_DATA;
-- X on 10, 20, 30, 40 and on "supremum pseudo-record": the whole table is locked
ROLLBACK;

SELECT '=== 6. The buffer pool: young/old lists and hit rate ===' AS section;
SELECT POOL_ID, POOL_SIZE, FREE_BUFFERS, DATABASE_PAGES, OLD_DATABASE_PAGES,
       MODIFIED_DATABASE_PAGES AS dirty_pages, PAGES_MADE_YOUNG, PAGES_NOT_MADE_YOUNG, HIT_RATE
FROM   information_schema.INNODB_BUFFER_POOL_STATS;

SELECT ROUND(100 * (1 - r.v / NULLIF(q.v, 0)), 3) AS hit_ratio_pct,
       r.v AS disk_reads, q.v AS logical_reads
FROM   (SELECT VARIABLE_VALUE v FROM performance_schema.global_status
        WHERE VARIABLE_NAME = 'Innodb_buffer_pool_reads') r,
       (SELECT VARIABLE_VALUE v FROM performance_schema.global_status
        WHERE VARIABLE_NAME = 'Innodb_buffer_pool_read_requests') q;

SELECT @@innodb_old_blocks_pct AS old_sublist_pct, @@innodb_old_blocks_time AS old_blocks_time_ms,
       @@innodb_read_ahead_threshold AS linear_read_ahead_threshold;

-- Which tables own the cached pages?
SELECT TABLE_NAME, COUNT(*) AS pages, SUM(IS_OLD = 'YES') AS in_old_sublist,
       SUM(OLDEST_MODIFICATION > 0) AS dirty
FROM   information_schema.INNODB_BUFFER_PAGE_LRU
WHERE  TABLE_NAME LIKE '`lab`.%'
GROUP  BY TABLE_NAME ORDER BY pages DESC;

SELECT '=== 7. Redo log: bytes per operation and commit durability ===' AS section;
SELECT VARIABLE_NAME, VARIABLE_VALUE FROM performance_schema.global_status
WHERE  VARIABLE_NAME IN ('Innodb_redo_log_current_lsn', 'Innodb_redo_log_checkpoint_lsn',
                         'Innodb_redo_log_flushed_to_disk_lsn', 'Innodb_redo_log_logical_size',
                         'Innodb_redo_log_physical_size', 'Innodb_redo_log_capacity_resized');

SELECT VARIABLE_VALUE INTO @lsn0 FROM performance_schema.global_status WHERE VARIABLE_NAME = 'Innodb_redo_log_current_lsn';
UPDATE orders_seq SET amount = amount + 1 WHERE id <= 10000;
SELECT VARIABLE_VALUE INTO @lsn1 FROM performance_schema.global_status WHERE VARIABLE_NAME = 'Innodb_redo_log_current_lsn';
UPDATE orders_seq SET note = CONCAT(note, '!') WHERE id <= 10000;
SELECT VARIABLE_VALUE INTO @lsn2 FROM performance_schema.global_status WHERE VARIABLE_NAME = 'Innodb_redo_log_current_lsn';
SELECT @lsn1 - @lsn0 AS redo_bytes_update_amount_10k_rows,
       @lsn2 - @lsn1 AS redo_bytes_update_note_10k_rows;

-- innodb_flush_log_at_trx_commit = 1 (fsync per commit) vs 2 (fsync ~once per second)
CREATE TABLE flush_test (id INT PRIMARY KEY) ENGINE = InnoDB;
DROP PROCEDURE IF EXISTS many_commits;
DELIMITER //
CREATE PROCEDURE many_commits(IN start_id INT, IN n INT)
BEGIN
    DECLARE i INT DEFAULT 0;
    WHILE i < n DO
        INSERT INTO flush_test VALUES (start_id + i);   -- autocommit: one transaction per row
        SET i = i + 1;
    END WHILE;
END //
DELIMITER ;

SET GLOBAL innodb_flush_log_at_trx_commit = 1;
SET @t := NOW(6);  CALL many_commits(0, 2000);
SELECT TIMESTAMPDIFF(MICROSECOND, @t, NOW(6)) DIV 1000 AS ms_flush_at_commit_1;

SET GLOBAL innodb_flush_log_at_trx_commit = 2;
SET @t := NOW(6);  CALL many_commits(100000, 2000);
SELECT TIMESTAMPDIFF(MICROSECOND, @t, NOW(6)) DIV 1000 AS ms_flush_at_commit_2;
SET GLOBAL innodb_flush_log_at_trx_commit = 1;     -- restore the durable default

SELECT '=== 8. Undo, purge and instant DDL ===' AS section;
SELECT TABLESPACE_NAME, FILE_NAME, ENGINE FROM information_schema.FILES WHERE FILE_TYPE = 'UNDO LOG';

SELECT NAME, COUNT AS value, STATUS, COMMENT
FROM   information_schema.INNODB_METRICS
WHERE  NAME IN ('trx_rseg_history_len', 'purge_del_mark_records', 'purge_upd_exist_or_extern_records');

-- Active transactions and their undo usage (run while another session has an open transaction)
SELECT trx_id, trx_state, trx_started, trx_isolation_level, trx_rows_modified, trx_rows_locked, trx_lock_structs
FROM   information_schema.INNODB_TRX;

-- INSTANT ADD COLUMN: only metadata changes, no table rebuild (8.0.29+: any position)
ALTER TABLE orders_seq ADD COLUMN channel VARCHAR(10) DEFAULT 'web', ALGORITHM = INSTANT;
SELECT NAME, TOTAL_ROW_VERSIONS FROM information_schema.INNODB_TABLES WHERE NAME = 'lab/orders_seq';
ALTER TABLE orders_seq DROP COLUMN channel, ALGORITHM = INSTANT;

SELECT '=== Done. Now try the two-terminal experiments below. ===' AS section;

-- =============================================================================
-- 9. TWO-TERMINAL EXPERIMENTS  (open two clients:  docker compose exec mysql mysql -uroot -proot lab)
-- =============================================================================
-- 9a. Gap locks block phantoms (REPEATABLE READ)
--   A: START TRANSACTION; SELECT * FROM lock_demo WHERE id BETWEEN 15 AND 30 FOR UPDATE;
--   B: INSERT INTO lock_demo VALUES (25, 25, 'x');       -- BLOCKS (gap (20,30) is locked)
--   B: INSERT INTO lock_demo VALUES (45, 45, 'y');       -- ok   (outside the locked gaps)
--   C: SELECT * FROM performance_schema.data_lock_waits;  -- who waits for whom
--   A: ROLLBACK;                                          -- B's insert proceeds
--
-- 9b. Consistent read vs locking read in the same RR transaction
--   A: START TRANSACTION; SELECT v FROM lock_demo WHERE id = 10;          -- 'a' (read view created)
--   B: UPDATE lock_demo SET v = 'NEW' WHERE id = 10;                      -- autocommit
--   A: SELECT v FROM lock_demo WHERE id = 10;                             -- still 'a'   (snapshot via undo)
--   A: SELECT v FROM lock_demo WHERE id = 10 FOR SHARE;                   -- 'NEW'       (latest committed!)
--   A: COMMIT;
--
-- 9c. History list length grows while a read view is open
--   A: START TRANSACTION WITH CONSISTENT SNAPSHOT;
--   B: UPDATE orders_seq SET amount = amount + 1;   (repeat a few times)
--   B: SELECT COUNT FROM information_schema.INNODB_METRICS WHERE NAME = 'trx_rseg_history_len';   -- grows
--   A: COMMIT;   -- purge catches up, the value drops again
--
-- 9d. Deadlock
--   A: START TRANSACTION; UPDATE lock_demo SET v = 'A' WHERE id = 10;
--   B: START TRANSACTION; UPDATE lock_demo SET v = 'B' WHERE id = 20;
--   A: UPDATE lock_demo SET v = 'A' WHERE id = 20;      -- waits for B
--   B: UPDATE lock_demo SET v = 'B' WHERE id = 10;      -- ERROR 1213: Deadlock found ... (B rolled back)
--   A: COMMIT;   then:  SHOW ENGINE INNODB STATUS\G   -> "LATEST DETECTED DEADLOCK"
