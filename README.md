<div align="center">

# Database Internals

**How a relational database really works, from the bytes on disk to distributed consensus.**

A study guide built on classic textbooks and research papers, with SQL labs you can run against PostgreSQL.

![PostgreSQL](https://img.shields.io/badge/PostgreSQL-18-336791?logo=postgresql&logoColor=white)
![SQL](https://img.shields.io/badge/labs-runnable%20SQL-orange)
![Docker](https://img.shields.io/badge/lab-docker%20compose-2496ED?logo=docker&logoColor=white)
![Chapters](https://img.shields.io/badge/chapters-13-success)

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

> Every lab in `labs/` runs start to finish with stop-on-error: chapters 01–11 on PostgreSQL 18.7 (Docker) and 19, chapter 12 on SQLite 3.53, chapter 13 on MySQL 8.4.13 (Docker).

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

📚 **[REFERENCES.md](REFERENCES.md)**: the curated bibliography (books, papers, courses, docs).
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
| *Distributed systems* | 08 → 09 → 10 → 11 + Part II of Petrov + DDIA |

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
