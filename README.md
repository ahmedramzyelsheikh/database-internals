<div align="center">

# Database Internals

**How a relational database really works, from the bytes on disk to distributed consensus.**

A study guide built on classic textbooks and research papers, with SQL labs you can run against PostgreSQL.

![PostgreSQL](https://img.shields.io/badge/PostgreSQL-18-336791?logo=postgresql&logoColor=white)
![SQL](https://img.shields.io/badge/labs-runnable%20SQL-orange)
![Docker](https://img.shields.io/badge/lab-docker%20compose-2496ED?logo=docker&logoColor=white)
![Chapters](https://img.shields.io/badge/chapters-22-success)

</div>

---

## Why this repository?

Most developers use databases every day as a black box. This repository opens the box.
Each chapter explains **one component** of a DBMS, using the theory from the standard
references (Petrov, Kleppmann, Silberschatz, Gray & Reuter, Hellerstein & Stonebraker, the
CMU database course and the original papers). It then **proves it with SQL** on a real
PostgreSQL server: we read raw pages with `pageinspect`, watch the buffer pool with
`pg_buffercache`, walk a B+Tree by hand, reproduce the planner's estimates, trigger isolation
anomalies and decode WAL records.

> Every lab in `labs/` runs start to finish with stop-on-error: chapters 01–11 and 14–22 on PostgreSQL 18.7 (Docker; 01–11 also on 19), chapter 12 on SQLite 3.53, chapter 13 on MySQL 8.4.13 (Docker).

---

## Contents

| # | Chapter | Key ideas | Lab |
|---|---------|-----------|-----|
| 01 | [Architecture of a DBMS](chapters/01-architecture/README.md) | components, life of a query, process models | [`01-architecture.sql`](labs/01-architecture.sql) |
| 02 | [Storage: Files, Pages & Tuples](chapters/02-storage-and-pages/README.md) | heap files, slotted pages, tuple headers, alignment, TOAST, FSM/VM, row vs column | [`02-storage-and-pages.sql`](labs/02-storage-and-pages.sql) |
| 03 | [The Buffer Pool](chapters/03-buffer-pool/README.md) | frames, pins, dirty pages, LRU/CLOCK/LRU-K/2Q/ARC, ring buffers, `mmap` | [`03-buffer-pool.sql`](labs/03-buffer-pool.sql) |
| 04 | [B+Tree Indexes](chapters/04-btree-indexes/README.md) | fan-out, splits, B-link trees, dedup, covering/partial indexes, skip scan | [`04-btree-indexes.sql`](labs/04-btree-indexes.sql) |
| 05 | [LSM-Trees & Other Indexes](chapters/05-lsm-and-other-indexes/README.md) | memtables, SSTables, compaction, amplification, Bloom filters, Hash/GIN/GiST/BRIN | [`05-lsm-and-other-indexes.sql`](labs/05-lsm-and-other-indexes.sql) |
| 06 | [Query Execution](chapters/06-query-execution/README.md) | Volcano, vectorized, compiled; external sort; hash/merge/NL joins; parallelism | [`06-query-execution.sql`](labs/06-query-execution.sql) |
| 07 | [Query Optimization](chapters/07-query-optimization/README.md) | System R DP, Cascades, cost model, statistics, cardinality estimation | [`07-query-optimization.sql`](labs/07-query-optimization.sql) |
| 08 | [Transactions & Isolation](chapters/08-transactions-and-isolation/README.md) | ACID, anomalies, ANSI levels and their critique, snapshot isolation, write skew | [`08-transactions-and-isolation.sql`](labs/08-transactions-and-isolation.sql) |
| 09 | [Concurrency Control & MVCC](chapters/09-concurrency-control-mvcc/README.md) | 2PL, deadlocks, OCC, MVCC designs, SSI, VACUUM, HOT, wraparound | [`09-concurrency-control-mvcc.sql`](labs/09-concurrency-control-mvcc.sql) |
| 10 | [WAL & Crash Recovery](chapters/10-wal-and-recovery/README.md) | write-ahead logging, ARIES, checkpoints, full-page writes, group commit | [`10-wal-and-recovery.sql`](labs/10-wal-and-recovery.sql) |
| 11 | [Distributed Databases](chapters/11-distributed-databases/README.md) | replication, partitioning/sharding, 2PC, consensus (Paxos/Raft), CAP/PACELC | [`11-distributed-databases.sql`](labs/11-distributed-databases.sql) |

**Case studies: one engine, end to end**

| # | Chapter | Key ideas | Lab |
|---|---------|-----------|-----|
| 12 | [SQLite Internals](chapters/12-sqlite-internals/README.md) | file header, table vs index b-trees, record format, VDBE bytecode, rollback journal vs WAL, NGQP planner | [`12-sqlite-internals.sql`](labs/12-sqlite-internals.sql) (sqlite3 CLI) |
| 13 | [MySQL InnoDB Internals](chapters/13-innodb-internals/README.md) | clustered index, pages/extents/segments, undo-based MVCC, next-key locks, midpoint LRU, redo + doublewrite | [`13-innodb-internals.sql`](labs/13-innodb-internals.sql) (MySQL 8.4) |

**Part III: Advanced topics** (graduate courses: CMU 15-721, TUM moderndbs, BU CS 561, Harvard CS 265, Wisconsin CS 764, Stanford CS 245 …; see **[COURSES.md](COURSES.md)**)

| # | Chapter | Key ideas | Lab |
|---|---------|-----------|-----|
| 14 | [Columnar Storage & Compression](chapters/14-columnar-storage-and-compression/README.md) | Parquet/ORC/Arrow, dictionary/RLE/FOR/delta, FSST, ALP, zone maps, late materialization | [`14-columnar-storage-and-compression.sql`](labs/14-columnar-storage-and-compression.sql) |
| 15 | [Vectorization, Compilation & Scheduling](chapters/15-vectorization-and-compilation/README.md) | CPU costs, selection vectors, SIMD, produce/consume, adaptive execution, morsels, JIT | [`15-vectorization-and-compilation.sql`](labs/15-vectorization-and-compilation.sql) |
| 16 | [Advanced Joins & Aggregation](chapters/16-advanced-joins-and-aggregation/README.md) | hash tables, radix joins, worst-case optimal joins, Bloom SIP, Memoize, window functions | [`16-advanced-joins-and-aggregation.sql`](labs/16-advanced-joins-and-aggregation.sql) |
| 17 | [Advanced Query Optimization](chapters/17-advanced-query-optimization/README.md) | Cascades internals, DPccp/DPhyp, subquery unnesting, materialized views, learned optimizers | [`17-advanced-query-optimization.sql`](labs/17-advanced-query-optimization.sql) |
| 18 | [Adaptive & Learned Indexes, Filters](chapters/18-adaptive-and-learned-indexes/README.md) | database cracking, RMI/PGM, cuckoo/xor/ribbon filters, Roaring bitmaps | [`18-adaptive-and-learned-indexes.sql`](labs/18-adaptive-and-learned-indexes.sql) |
| 19 | [Modern Hardware & In-Memory DBs](chapters/19-modern-hardware-and-in-memory-databases/README.md) | caches/TLB/NUMA, NVMe & FTL, fsync, H-Store/Hekaton/HyPer, LeanStore/Umbra | [`19-modern-hardware-and-in-memory-databases.sql`](labs/19-modern-hardware-and-in-memory-databases.sql) |
| 20 | [Concurrency & Logging at Scale](chapters/20-concurrency-and-logging-at-scale/README.md) | Silo, TicToc, hot spots & escrow, latch-free/OLC, MVCC GC, Aether, command logging | [`20-concurrency-and-logging-at-scale.sql`](labs/20-concurrency-and-logging-at-scale.sql) |
| 21 | [Distributed Queries & Cloud-Native DBs](chapters/21-distributed-query-processing-and-cloud/README.md) | shuffle/broadcast joins, Spark/Dremel, Snowflake, Aurora, Neon, Iceberg/Delta | [`21-distributed-query-processing-and-cloud.sql`](labs/21-distributed-query-processing-and-cloud.sql) |
| 22 | [Vector Search](chapters/22-vector-search/README.md) | embeddings, curse of dimensionality, IVF, PQ, HNSW, DiskANN, filtered search | [`22-vector-search.sql`](labs/22-vector-search.sql) |

📚 **[REFERENCES.md](REFERENCES.md)**: the curated bibliography (books, papers, courses, docs).
🎓 **[COURSES.md](COURSES.md)**: which chapters cover which university course, with study paths.
📖 **[GLOSSARY.md](GLOSSARY.md)**: definitions of every term used in the chapters.

---

## Quick start

```bash
git clone https://github.com/ahmedramzyelsheikh/database-internals.git
cd database-internals

docker compose up -d db                           # PostgreSQL 18 with all lab extensions
docker compose exec db psql -U postgres -d lab    # interactive shell

# run a full lab
docker compose exec db psql -U postgres -d lab -f /labs/04-btree-indexes.sql

# chapter 13: MySQL 8.4 / InnoDB
docker compose up -d mysql
docker compose exec -T mysql mysql -uroot -proot -t lab < labs/13-innodb-internals.sql

# chapter 12: SQLite (needs the sqlite3 CLI)
sqlite3 /tmp/lab12.db ".read labs/12-sqlite-internals.sql"
```

The container has no volume, so `docker compose down && docker compose up -d db` gives you a fresh database.
It listens on **port 55432** so it won't clash with a local PostgreSQL.

<details>
<summary><b>Without Docker</b></summary>

Any PostgreSQL ≥ 18 works (a few labs use PG18 features such as `uuidv7()`, skip scan and
`pg_buffercache_evict_relation()`). Create a database, run [`labs/00-setup.sql`](labs/00-setup.sql)
to install the contrib extensions, and set these in `postgresql.conf` for chapters 10–11:

```ini
wal_level = logical
max_prepared_transactions = 10
shared_preload_libraries = 'pg_stat_statements'
track_io_timing = on
```
</details>

---

## How to study each chapter

1. **Read** the chapter README: concepts, diagrams, comparisons across PostgreSQL, MySQL/InnoDB, SQLite, Oracle, RocksDB.
2. **Run** the lab: every section prints an `=== n. ... ===` header and comments explain what to look for.
3. **Break things**: change a parameter, a data distribution or an isolation level, and predict the result before you run it.
4. **Do the exercises** at the end of each chapter.
5. **Go to the source**: each chapter ends with the book chapters and papers it is built on.

### Suggested learning paths

| Goal | Path |
|------|------|
| *Backend developer: write faster queries* | 01 → 02 → 04 → 06 → 07 → 08 |
| *DBA / SRE: operate PostgreSQL well* | 02 → 03 → 09 → 10 → 11 |
| *Database engineer: build a DBMS* | all chapters in order + CMU 15-445 projects |
| *Distributed systems* | 08 → 09 → 10 → 11 → 20 → 21 + Part II of Petrov + DDIA |
| *Analytical engines (OLAP)* | 02 → 06 → 14 → 15 → 16 → 17 → 21 (CMU 15-721 order) |
| *Storage engines & data structures* | 02 → 03 → 04 → 05 → 18 → 19 (BU CS 561, Harvard CS 265) |
| *AI / retrieval systems* | 05 → 14 → 18 → 22 |

More paths, mapped to university courses, are in [COURSES.md](COURSES.md).

---

## The map of a database system

```text
 SQL ─▶ Parser ─▶ Rewriter ─▶ Optimizer ──────▶ Executor ──────────────────────────────┐
                              (ch. 07)          (ch. 06)                               │
                                                   │                                   │
               ┌───────────────────────────────────┴────────────────────────┐          │
               │                Transactional Storage Manager                │          │
               │  Access methods: heap (02) · B+Tree (04) · LSM/GIN/BRIN (05)│          │
               │  Buffer manager (03) · Lock manager / MVCC (08, 09)         │          │
               │  Log manager / Recovery (10)                                │          │
               └────────────────────────────┬────────────────────────────────┘          │
                                            ▼                                          │
                                 Disk: data files + WAL           Replication (11) ◀───┘
```

---

## Core references

The full annotated list is in **[REFERENCES.md](REFERENCES.md)**. The backbone:

| Book | Authors | Used for |
|------|---------|----------|
| *Database Internals* (O'Reilly, 2019) | Alex Petrov | storage engines, B-Trees, LSM, distributed systems |
| *Designing Data-Intensive Applications*, 2nd ed. (O'Reilly, 2026) | Martin Kleppmann, Chris Riccomini | storage, replication, sharding, transactions, consensus |
| *Database System Concepts*, 7th ed. (McGraw-Hill, 2019) | Silberschatz, Korth, Sudarshan | the textbook view of every chapter |
| *Database Management Systems*, 3rd ed. (2003) | Ramakrishnan, Gehrke | storage, indexing, query evaluation |
| *Transaction Processing: Concepts and Techniques* (1992) | Jim Gray, Andreas Reuter | transactions, locking, recovery |
| *Architecture of a Database System* (FnT DB, 2007) | Hellerstein, Stonebraker, Hamilton | the overall architecture |
| *Readings in Database Systems* ("Red Book"), 5th ed. (2015) | Bailis, Hellerstein, Stonebraker | the papers that matter, with commentary |
| *PostgreSQL 14 Internals* (2023, free) | Egor Rogov | PostgreSQL MVCC, buffers, WAL, locks, planner |
| CMU 15-445/645 *Intro to Database Systems* | Andy Pavlo | lectures and projects for every chapter |

---

## Repository layout

```text
database-internals/
├── README.md                 ← you are here
├── REFERENCES.md             ← annotated bibliography
├── COURSES.md                ← university courses mapped to chapters
├── GLOSSARY.md               ← terms A–Z
├── docker-compose.yml        ← PostgreSQL 18 lab environment
├── chapters/
│   └── NN-topic/README.md    ← theory, diagrams, comparisons, exercises, further reading
└── labs/
    ├── 00-setup.sql          ← installs pageinspect, pg_buffercache, pg_walinspect, …
    └── NN-topic.sql          ← runnable, commented SQL for each chapter
```

## Contributing

Corrections and new labs are welcome. Please keep every claim traceable to a reference, and
make sure labs run start-to-finish on a fresh container (`psql -v ON_ERROR_STOP=1 -f labs/NN.sql`).

<div align="center">

**If this helped you understand databases a little better, give it a ⭐.**

</div>
