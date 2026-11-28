# 13 — Case Study: MySQL InnoDB Internals

InnoDB has been MySQL's default storage engine since 5.5 (2010). It runs a large share of the
world's OLTP workloads. Its design is the opposite of PostgreSQL's in almost every dimension that
chapters 02–10 discussed, so it is an ideal second case study: **clustered index-organized tables,
in-place updates with undo logs, a midpoint-LRU buffer pool, redo + doublewrite, next-key locking**.

## Learning goals

- Draw InnoDB's in-memory and on-disk architecture and say what each structure is for.
- Describe tablespaces, **segments, extents and pages**, and the 16 KiB page layout.
- Explain the **clustered index**, why secondary indexes store the primary key, and the consequences for PK design.
- Understand the **COMPACT/DYNAMIC row format** with its hidden columns `DB_TRX_ID`, `DB_ROLL_PTR`, `DB_ROW_ID`.
- Explain **MVCC with undo logs and read views**, purge, and the *history list length*.
- Explain **record, gap, next-key and insert-intention locks**, and why REPEATABLE READ blocks phantoms for locking reads.
- Explain the **redo log**, `innodb_flush_log_at_trx_commit`, checkpoints, the **doublewrite buffer** and crash recovery.
- Observe all of it from SQL through `information_schema`, `performance_schema` and `SHOW ENGINE INNODB STATUS`.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. A consistent read walks the undo chain**

```mermaid
flowchart LR
    ROW["clustered index row<br/>balance = 300<br/>DB_TRX_ID = 90"] -->|"DB_ROLL_PTR"| U2["undo record<br/>balance = 200<br/>trx 75"]
    U2 -->|"roll ptr"| U1["undo record<br/>balance = 100<br/>trx 40"]
    RV(["my read view:<br/>trx 90 and 75 not visible,<br/>trx 40 visible"]) -.-> ROW
    RV -.-> U2
    RV -.->|"returns 100"| U1
    PURGE["purge threads delete undo<br/>no read view needs any more"] -.-> U1
```

**2. Next-key locks on an index with keys 10, 20, 30, 40**

```mermaid
flowchart TD
    Q(["A: SELECT ... WHERE id BETWEEN 15 AND 30 FOR UPDATE"])
    Q --> NK1
    Q --> NK2
    subgraph idx ["PRIMARY index, in key order"]
        K10["record 10: free"]
        subgraph NK1 ["next-key lock (10, 20]"]
            G2["gap 10..20"] --> K20["record 20"]
        end
        subgraph NK2 ["next-key lock (20, 30]"]
            G3["gap 20..30"] --> K30["record 30"]
        end
        K40["record 40: free"]
        K10 --> G2
        K30 --> K40
    end
    B1(["B: INSERT id 25"]) -.->|"BLOCKS: gap is locked"| G3
    B2(["B: INSERT id 45"]) -.->|"OK: gap not locked"| K40
    classDef locked fill:#ffebee,stroke:#c62828
    class G2,K20,G3,K30 locked
```

**3. Midpoint-insertion LRU**

```mermaid
flowchart LR
    NEW(["page read from disk"]) -->|"inserted at the midpoint"| OLDH
    subgraph young ["young sublist (5/8): hot pages"]
        YH["head (most recent)"] --- YT["..."]
    end
    subgraph old ["old sublist (3/8)"]
        OLDH["midpoint"] --- OT["tail: evicted first"]
    end
    OLDH -->|"accessed again after<br/>innodb_old_blocks_time (1 s)"| YH
    SCAN(["full table scan"]) -.->|"pages stay in the old<br/>sublist and age out"| OT
```

**4. Crash recovery in InnoDB**

```mermaid
flowchart TD
    START(["mysqld starts after a crash"]) --> DW["Step 1 · doublewrite: restore torn pages<br/>from their intact copies"]
    DW --> REDO["Step 2 · redo: apply the redo log<br/>from the checkpoint LSN"]
    REDO --> OPEN["server accepts connections"]
    OPEN --> UNDO["Step 3 · roll back unfinished transactions<br/>using undo (background)"]
    UNDO --> PURGE["Step 4 · purge old versions"]
```

---

## 1. Architecture

```text
 ┌──────────────────────────────── In memory ───────────────────────────────────┐
 │  Buffer pool (innodb_buffer_pool_size, often 50–75 % of RAM)                  │
 │   ├─ LRU list: young sublist (5/8) ◀── midpoint ──▶ old sublist (3/8)         │
 │   ├─ flush list (dirty pages ordered by oldest modification LSN)              │
 │   ├─ free list                                                                │
 │   ├─ change buffer (part of the pool; buffered secondary-index changes)       │
 │   └─ adaptive hash index (optional hash on hot B-tree pages)                  │
 │  Log buffer (innodb_log_buffer_size) ──▶ redo log                             │
 └───────────────────────────────────────────────────────────────────────────────┘
        │ page cleaner threads (flush)     │ log writer / flusher threads
        ▼                                  ▼
 ┌──────────────────────────────── On disk ─────────────────────────────────────┐
 │  System tablespace  ibdata1   (data dictionary buffers, change buffer)        │
 │  File-per-table     db/table.ibd   (clustered index + secondary indexes)      │
 │  General tablespaces, temporary tablespaces (ibtmp1, #innodb_temp/)           │
 │  Undo tablespaces   undo_001, undo_002 …   (rollback segments → undo logs)    │
 │  Redo log           #innodb_redo/#ib_redoN   (innodb_redo_log_capacity)       │
 │  Doublewrite files  #ib_16384_0.dblwr …                                       │
 └───────────────────────────────────────────────────────────────────────────────┘
```

Background threads: **page cleaners** (flush dirty pages, adaptive flushing), **purge** (remove
delete-marked records and obsolete undo), **log writer / flusher / checkpointer** (lock-free redo design since 8.0), **I/O threads**.

---

## 2. Tablespaces, segments, extents, pages

- **Page** = 16 KiB (`innodb_page_size`: 4/8/16/32/64 KiB, fixed at initialization).
- **Extent** = 64 contiguous pages = 1 MiB, the unit of allocation for large segments.
- **Segment** = a set of extents (plus up to 32 individual "fragment" pages). **Each index has two segments**:
  one for its **leaf** pages and one for its **non-leaf** pages, so leaf pages stay physically clustered for range scans.
- Bookkeeping pages: `FSP_HDR` / `XDES` (extent descriptors), `INODE` (segment descriptors), `IBUF_BITMAP`.

### The INDEX page (16 KiB)

```text
 ┌─────────────────────────────┐ 0
 │ FIL header (38 B)           │  checksum · page no · prev/next page (doubly linked per level)
 │                             │  · LSN of last modification · page type · space id
 ├─────────────────────────────┤ 38
 │ INDEX page header (56 B)    │  #dir slots · heap top · #records · garbage · level · index id …
 ├─────────────────────────────┤ 94
 │ infimum + supremum records  │  virtual min / max records (26 B)
 ├─────────────────────────────┤
 │ user records  ──▶           │  singly linked list in KEY order (next-record offsets),
 │                             │  stored in insertion order in the heap
 │       free space            │
 │           ◀── page directory│  slots pointing at every 4th–8th record → binary search
 ├─────────────────────────────┤ 16376
 │ FIL trailer (8 B)           │  checksum + low 32 bits of LSN (torn-page detection)
 └─────────────────────────────┘ 16384
```

Compare with PostgreSQL's slotted page (Chapter 02): InnoDB doesn't keep one slot per record. It keeps a
**sparse page directory**, binary-searches it, then walks a short linked list.

---

## 3. The clustered index and the row format

Every InnoDB table **is** a B+Tree (the *clustered index*) whose leaves hold the full rows:

1. the `PRIMARY KEY`, else
2. the first `UNIQUE` index whose columns are all `NOT NULL`, else
3. a hidden `GEN_CLUST_INDEX` on a 6-byte `DB_ROW_ID`.

**Secondary indexes store the primary-key columns** (not a physical address). Consequences:

- A secondary lookup is **two B-tree descents**: secondary → PK value → clustered index (a "bookmark lookup").
  Unless the index is *covering* (`EXPLAIN` shows `Using index`).
- A large PK (e.g., `VARCHAR(255)` or random UUID strings) bloats **every** secondary index.
- Rows don't move when updated, and secondary indexes don't change unless their columns or the PK change.
  This is the big contrast with PostgreSQL, where a non-HOT update touches every index (Chapter 09).
- Insert order matters: **monotonic PKs** (AUTO_INCREMENT, UUIDv7, `UUID_TO_BIN(uuid, 1)`) append to the right edge.
  Random PKs split pages everywhere and leave them ~half full (`MERGE_THRESHOLD` is 50 % by default).

### DYNAMIC / COMPACT record layout (DYNAMIC is the default)

```text
 [var-length field lengths (reverse order)] [NULL bitmap] [5-byte record header] │ PK cols │ DB_TRX_ID (6) │ DB_ROLL_PTR (7) │ other cols
                                             ▲ delete-mark flag, n_owned,         │                 ▲ last txn that modified the row
                                               heap_no, record type, next offset │                   ▲ pointer to its undo record
```

- `DB_TRX_ID`: ID of the last transaction that inserted/updated the row.
- `DB_ROLL_PTR`: points into the **undo log** at the record that can rebuild the previous version.
- **Long columns** (`BLOB`, `TEXT`, long `VARCHAR`) in DYNAMIC format are stored **fully off-page** with a 20-byte pointer
  when they don't fit. COMPACT keeps a 768-byte prefix inline. `COMPRESSED` adds zlib page compression.

---

## 4. Buffer pool

- **Midpoint insertion LRU**: a newly read page enters at the head of the **old** sublist (`innodb_old_blocks_pct` = 37 %).
  It is promoted to the young sublist only if accessed again more than `innodb_old_blocks_time` (1000 ms) later.
  This protects the hot set from full scans (InnoDB's answer to *sequential flooding*, Chapter 03).
- **Flush list** ordered by oldest modification LSN; the checkpoint can advance only as dirty pages are flushed.
  **Adaptive flushing** sizes flushing to the redo generation rate.
- **Read-ahead**: linear (sequential access within an extent) and random.
- **Multiple instances** (`innodb_buffer_pool_instances`) reduce mutex contention. **Dump/load** at shutdown/startup warms the cache.
- **Change buffer**: caches inserts/delete-marks to *secondary* index pages that are not in memory and merges them later
  (`innodb_change_buffering`; the default became `none` in MySQL 8.4).
- **Adaptive Hash Index**: builds hash entries for frequently accessed index pages (default **OFF** since 8.4).

---

## 5. Transactions, undo and MVCC

- Every modification writes an **undo record** into an undo log inside a **rollback segment** (128 per undo tablespace).
  *Insert undo* is discarded at commit; *update undo* stays while some read view may need it.
- A **consistent (non-locking) read** uses a **read view**: `{creator_trx_id, m_ids (active txns), up_limit_id, low_limit_id}`.
  For each row: if `DB_TRX_ID` is visible, return it; otherwise follow `DB_ROLL_PTR` into undo and rebuild
  older versions until one is visible.
- `REPEATABLE READ` (default): the read view is created at the **first consistent read** and kept for the transaction.
  `READ COMMITTED`: a new read view per statement.
- **Locking reads and DML** (`SELECT … FOR UPDATE / FOR SHARE`, `UPDATE`, `DELETE`) read the **latest committed** version,
  not the snapshot. That's why InnoDB's RR is not plain Snapshot Isolation, and why some anomalies differ from PostgreSQL (see Hermitage).
- **Purge** threads remove delete-marked rows and undo records no read view needs. A long-running transaction keeps old
  undo alive, so the **history list length** grows and reads walking long version chains get slower. (Compare PostgreSQL's
  *xmin horizon* problem: same root cause, different symptom.)
- Secondary index records carry no transaction IDs. A page-level `PAGE_MAX_TRX_ID` lets most reads skip the clustered-index visibility check.

---

## 6. Locking

| Lock | Locks | Purpose |
|------|-------|---------|
| **Table IS / IX** | intention at table level | multi-granularity (Chapter 09) |
| **Record lock** (`REC_NOT_GAP`) | one index record | protect the row |
| **Gap lock** (`GAP`) | the open interval *before* a record | stop inserts into the gap (phantoms); gap locks don't conflict with each other |
| **Next-key lock** (default `X` / `S`) | record + the gap before it | the default for locking reads/DML at RR |
| **Insert intention** (`INSERT_INTENTION`) | a gap, by an inserter | concurrent inserts into the same gap at different positions don't block |
| **AUTO-INC** | table-level, short | with `innodb_autoinc_lock_mode = 2` (default since 8.0) only a lightweight mutex |

- Locks are taken on **index records**, so a `WHERE` on an unindexed column under `FOR UPDATE` locks (almost) every row.
- A unique-index equality on an existing row takes just a record lock. Ranges and non-unique indexes take next-key and gap locks.
- `READ COMMITTED` disables most gap locking (only FK and duplicate checks keep them) and uses *semi-consistent reads* for `UPDATE`.
- **Deadlocks** are detected immediately (`innodb_deadlock_detect`) and the transaction with the fewest changed rows is rolled back.
  Otherwise waits end after `innodb_lock_wait_timeout` (50 s). See them in `SHOW ENGINE INNODB STATUS` (`LATEST DETECTED DEADLOCK`)
  and `performance_schema.data_locks` / `data_lock_waits`.

---

## 7. Redo log, doublewrite and recovery

- **Redo** is physiological (Chapter 10), written by **mini-transactions (mtr)** that atomically modify pages and append records
  to the log buffer. Each page stores its last LSN (`FIL_PAGE_LSN`).
- **`innodb_flush_log_at_trx_commit`**:
  `1` = write + fsync at every commit (durable, the default);
  `2` = write to the OS at commit, fsync about once per second (an OS crash can lose ~1 s);
  `0` = write + fsync about once per second (a mysqld crash can lose ~1 s).
- **Redo capacity** (`innodb_redo_log_capacity`, 8.0.30+, resizable online) bounds how far the checkpoint may lag.
  Too small means aggressive flushing and stalls.
- **Fuzzy checkpoints** advance the checkpoint LSN to the oldest modification in the flush list.
- **Doublewrite buffer**: pages are first written to the doublewrite area, fsynced, then written in place. After a crash a **torn page**
  is restored from its doublewrite copy. (PostgreSQL solves the same problem with full-page writes.)
- **Crash recovery**: (1) restore torn pages from doublewrite, (2) **redo** from the checkpoint LSN (parallel apply),
  (3) **roll back** incomplete transactions using undo (in the background, after the server opens), (4) purge.
- The **binary log** (`binlog`) is a separate *logical* log for replication and PITR. Redo and binlog are kept consistent with
  an internal **two-phase commit** (XA between the binlog and InnoDB), with `sync_binlog = 1` for full durability.

---

## 8. InnoDB vs PostgreSQL at a glance

| Concern | InnoDB | PostgreSQL |
|---------|--------|------------|
| Table organization | clustered B+Tree on PK | heap + secondary indexes (TIDs) |
| Secondary index points to | primary-key value | physical TID |
| UPDATE | in place + undo record | new tuple version (HOT if possible) |
| Old versions live in | undo tablespaces | the table itself |
| Cleanup | purge threads (automatic) | VACUUM / autovacuum |
| Default isolation | REPEATABLE READ (snapshot + locking reads see latest) | READ COMMITTED |
| Serializable | 2PL (plain SELECT → `FOR SHARE`) | SSI |
| Phantom protection | next-key / gap locks | snapshots (RR); SSI predicate locks |
| Torn pages | doublewrite buffer | full-page writes in WAL |
| Recovery | redo + undo rollback | redo only |
| Buffer replacement | midpoint LRU (young/old) | clock-sweep with usage count + rings |
| Page size | 16 KiB | 8 KiB |
| Cache | `O_DIRECT`, big buffer pool | buffered I/O + OS cache |

---

## 9. Lab

```bash
docker compose up -d mysql
docker compose exec -T mysql mysql -uroot -proot lab < labs/13-innodb-internals.sql
# or interactively:
docker compose exec mysql mysql -uroot -proot lab
```

The [lab](../../labs/13-innodb-internals.sql) (MySQL 8.4 LTS) will:

1. find tables, indexes, root pages and tablespaces in `information_schema.INNODB_*`;
2. measure the clustered index and secondary indexes with `mysql.innodb_index_stats` and `INNODB_BUFFER_PAGE`;
3. compare **AUTO_INCREMENT vs random-UUID primary keys** (page count, fill factor);
4. see **covering vs non-covering** secondary lookups and **hash joins** in `EXPLAIN ANALYZE`;
5. inspect **record, gap and next-key locks** of your own transaction in `performance_schema.data_locks`;
6. read the buffer pool's **young/old** lists and hit rate;
7. measure **redo bytes per operation** and the cost of `innodb_flush_log_at_trx_commit = 1` vs `2`;
8. watch the **history list length** and try **instant DDL**.

Two-terminal experiments (blocking, phantoms, deadlocks) are at the end of the lab as copy-paste steps.

## 10. Exercises

1. A table has `PRIMARY KEY (uuid CHAR(36))` and 5 secondary indexes. Estimate the extra space versus `BIGINT AUTO_INCREMENT`.
2. Under RR, transaction A runs `SELECT * FROM t WHERE id BETWEEN 10 AND 20 FOR UPDATE`. Which inserts by B block? (Hint: next-key locks extend to the next existing record.)
3. Why is `innodb_flush_log_at_trx_commit = 2` safe against a mysqld crash but not an OS crash?
4. A reporting query runs for 2 hours at RR. What happens to the history list length, and to the speed of other queries?
5. Explain why an `UPDATE` that changes only a non-indexed column is cheaper in InnoDB than in PostgreSQL without HOT.

## 11. Further reading

- MySQL 8.4 Reference Manual, *The InnoDB Storage Engine*: [Architecture](https://dev.mysql.com/doc/refman/8.4/en/innodb-architecture.html) · [Buffer Pool](https://dev.mysql.com/doc/refman/8.4/en/innodb-buffer-pool.html) · [Clustered and Secondary Indexes](https://dev.mysql.com/doc/refman/8.4/en/innodb-index-types.html) · [Physical Structure of an InnoDB Index](https://dev.mysql.com/doc/refman/8.4/en/innodb-physical-structure.html) · [Row Formats](https://dev.mysql.com/doc/refman/8.4/en/innodb-row-format.html) · [Multi-Versioning](https://dev.mysql.com/doc/refman/8.4/en/innodb-multi-versioning.html) · [Locking](https://dev.mysql.com/doc/refman/8.4/en/innodb-locking.html) · [Locks Set by Different SQL Statements](https://dev.mysql.com/doc/refman/8.4/en/innodb-locks-set.html) · [Redo Log](https://dev.mysql.com/doc/refman/8.4/en/innodb-redo-log.html) · [Doublewrite Buffer](https://dev.mysql.com/doc/refman/8.4/en/innodb-doublewrite-buffer.html) · [Undo Logs](https://dev.mysql.com/doc/refman/8.4/en/innodb-undo-logs.html).
- Jeremy Cole — [InnoDB internals series](https://blog.jcole.us/innodb/) (space files, page and record structure, B+Tree, undo) and the `innodb_ruby` tool. *(The best visual explanation of the on-disk format.)*
- Baron Schwartz, Peter Zaitsev, Vadim Tkachenko — **High Performance MySQL**, 3rd ed. (O'Reilly 2012); Silvia Botros, Jeremy Tinley — **High Performance MySQL**, 4th ed. (O'Reilly 2021).
- 姜承尧 (Jiang Chengyao) — **MySQL技术内幕: InnoDB存储引擎** (*MySQL Internals: InnoDB Storage Engine*), 2nd ed., 2013, a classic source-level book.
- MySQL Server Team blog — *MySQL 8.0: New Lock-free, Scalable WAL Design* (2018) and posts on the redo log, doublewrite and instant DDL.
- Percona blog — articles on history list length, purge, gap locking and the change buffer.
- Source: [github.com/mysql/mysql-server](https://github.com/mysql/mysql-server), `storage/innobase/` (`btr/`, `buf/`, `lock/`, `log/`, `row/`, `trx/`).
- M. Kleppmann — [Hermitage](https://github.com/ept/hermitage): InnoDB vs PostgreSQL isolation anomalies, test by test.
