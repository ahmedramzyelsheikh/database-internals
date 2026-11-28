# 01 — The Architecture of a Database System

> *"A DBMS is a large, complex piece of software, and the best way to understand it is to follow a query from the moment it arrives to the moment its result leaves."*
> — paraphrasing Hellerstein, Stonebraker & Hamilton, *Architecture of a Database System* (2007)

## Learning goals

- Name the five major components of a relational DBMS and what each one owns.
- Follow the life of a single `SELECT` and a single `UPDATE` through those components.
- Compare the **process models** used by PostgreSQL, MySQL, SQLite and Oracle.
- Know where each later chapter of this repo fits in the big picture.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. The life of a query: every box is a later chapter**

```mermaid
flowchart TD
    C(["Client"]) -->|"SQL text"| P["Parser"]
    P -->|"parse tree"| A["Analyzer / binder"]
    A -->|"query tree"| R["Rewriter<br/>views, rules, RLS"]
    R --> O["Optimizer<br/>(Ch. 07, 17)"]
    O -->|"plan tree"| E["Executor<br/>(Ch. 06, 15, 16)"]
    E --> AM["Access methods<br/>heap, B+Tree, LSM<br/>(Ch. 02, 04, 05)"]
    AM --> BM["Buffer manager<br/>(Ch. 03)"]
    BM <-->|"8 KiB pages"| D[("Data files")]
    E --> TX["Lock manager / MVCC<br/>(Ch. 08, 09)"]
    E --> LOG["Log manager / WAL<br/>(Ch. 10)"]
    LOG --> W[("WAL files")]
    CAT[("Catalog<br/>pg_class, pg_attribute")] -.-> A
    ST[("Statistics<br/>pg_statistic")] -.-> O
```

**2. An `UPDATE` from statement to durable commit**

```mermaid
sequenceDiagram
    autonumber
    participant C as Client
    participant B as Backend process
    participant L as Lock manager
    participant BP as Buffer pool
    participant W as WAL buffer
    participant D as Disk
    C->>B: UPDATE accounts SET ... WHERE id = 42
    B->>L: row lock on id 42
    B->>BP: pin page, write new tuple version
    B->>W: append WAL record (LSN 0/1A2B)
    Note over BP: page is dirty, NOT written yet
    C->>B: COMMIT
    B->>W: append commit record
    W->>D: fsync WAL up to commit LSN
    D-->>B: durable
    B-->>C: COMMIT OK
    Note over BP,D: later: checkpointer / bgwriter write the page
```

**3. Process models compared**

```mermaid
flowchart TB
    subgraph PG ["PostgreSQL: process per connection"]
        direction LR
        PM["postmaster"] --> B1["backend 1"]
        PM --> B2["backend 2"]
        PM --> BG["checkpointer, bgwriter,<br/>walwriter, autovacuum"]
        B1 & B2 & BG --- SHM[("shared memory<br/>buffers, locks, WAL")]
    end
    subgraph MY ["MySQL: thread per connection"]
        direction LR
        MS["mysqld process"] --> T1["thread 1"]
        MS --> T2["thread 2"]
        MS --> BT["purge, page cleaner,<br/>log writer threads"]
    end
    subgraph SL ["SQLite: embedded library"]
        direction LR
        APP["your application"] --> LIB["sqlite3 library"] --> F[("single .db file")]
    end
    PG ~~~ MY ~~~ SL
```

---

## 1. The big picture

```text
                ┌─────────────────────────────────────────────────────────┐
  client ──SQL──▶  Client Communications Manager  (protocol, auth, session) │
                └──────────────┬──────────────────────────────────────────┘
                               ▼
                ┌──────────────────────────────┐   ┌──────────────────────┐
                │      Process Manager         │   │  Shared Components   │
                │ (admission, workers, sched.) │   │  & Utilities         │
                └──────────────┬───────────────┘   │  • catalog manager   │
                               ▼                   │  • memory manager    │
                ┌──────────────────────────────┐   │  • admin / monitoring│
                │   Relational Query Processor │   │  • replication       │
                │  parser → rewriter →         │   │  • loaders / backup  │
                │  optimizer → executor        │   └──────────────────────┘
                └──────────────┬───────────────┘
                               ▼
                ┌──────────────────────────────────────────────────────────┐
                │              Transactional Storage Manager               │
                │  access methods (heap, B+Tree, LSM, hash …)              │
                │  buffer manager · lock manager · log manager (WAL)       │
                └──────────────┬───────────────────────────────────────────┘
                               ▼
                        files / blocks on disk (OS, SSD, object store)
```

This decomposition is taken from Hellerstein, Stonebraker & Hamilton's monograph and is
the same one taught in CMU 15-445, Berkeley CS186 and Silberschatz's textbook. Every
chapter in this repository zooms into one box:

| Box | Chapter |
|-----|---------|
| Files, pages, tuples | [02 — Storage & Pages](../02-storage-and-pages/README.md) |
| Buffer manager | [03 — Buffer Pool](../03-buffer-pool/README.md) |
| Access methods (B+Tree) | [04 — B+Tree Indexes](../04-btree-indexes/README.md) |
| Access methods (LSM, hash, GIN, BRIN …) | [05 — LSM-Trees & Other Indexes](../05-lsm-and-other-indexes/README.md) |
| Executor | [06 — Query Execution](../06-query-execution/README.md) |
| Optimizer | [07 — Query Optimization](../07-query-optimization/README.md) |
| Transactions & isolation | [08 — Transactions & Isolation](../08-transactions-and-isolation/README.md) |
| Lock manager, MVCC | [09 — Concurrency Control & MVCC](../09-concurrency-control-mvcc/README.md) |
| Log manager, recovery | [10 — WAL & Recovery](../10-wal-and-recovery/README.md) |
| Replication, partitioning | [11 — Distributed Databases](../11-distributed-databases/README.md) |

---

## 2. Life of a query

### 2.1 `SELECT`

```sql
SELECT o.id, c.name, o.total
FROM   orders o JOIN customers c ON c.id = o.customer_id
WHERE  o.created_at >= now() - interval '1 day'
ORDER  BY o.total DESC
LIMIT  10;
```

1. **Connection / protocol** — the client sends a `Query` (simple protocol) or
   `Parse/Bind/Execute` (extended protocol) message. The session already
   authenticated and has a dedicated backend process (PostgreSQL) or thread (MySQL).
2. **Parser** — lexes and parses the text into a *parse tree*; purely syntactic.
3. **Analyzer / binder** — resolves names against the **catalog**
   (`pg_class`, `pg_attribute`, …), checks types and permissions → *query tree*.
4. **Rewriter** — expands views, applies rules and row-level security policies.
5. **Optimizer (planner)** — enumerates join orders, access paths and join
   algorithms, estimates their cost using **statistics** (`pg_statistic`), picks
   the cheapest → *plan tree* (Chapter 07).
6. **Executor** — evaluates the plan; in PostgreSQL each node implements
   `Init / Next / End` (the *Volcano* iterator model, Chapter 06).
7. **Access methods** ask the **buffer manager** for pages; misses become `read()`
   system calls (or asynchronous I/O in PostgreSQL 18).
8. **Visibility** — every tuple is checked against the transaction's **snapshot**
   (MVCC, Chapter 09) before it is returned.

### 2.2 `UPDATE`

An `UPDATE` follows the same path, plus:

- the lock manager takes a **row lock** (and table-level `ROW EXCLUSIVE`),
- the heap access method writes a **new tuple version** (PostgreSQL) or updates in
  place and writes an **undo record** (InnoDB, Oracle),
- the log manager appends a **WAL record** *before* the dirty page may be written
  (write-ahead rule, Chapter 10),
- at `COMMIT`, the WAL is flushed (`fsync`) up to the commit record's LSN — this is
  the moment of **durability**.

You can see most of these stages from SQL:

```sql
-- Parse/plan/execute timing for one statement
EXPLAIN (ANALYZE, BUFFERS, SETTINGS, WAL)
UPDATE accounts SET balance = balance + 1 WHERE id = 42;
```

---

## 3. Process models

| System | Model | Notes |
|--------|-------|-------|
| **PostgreSQL** | *Process per connection* (`postmaster` forks a backend) + background processes (checkpointer, background writer, WAL writer, autovacuum launcher/workers, WAL senders, I/O workers in PG18) | Shared state lives in shared memory (`shared_buffers`, lock table, proc array). Simple and robust; connections are expensive → use a pooler (PgBouncer). |
| **MySQL / InnoDB** | *Thread per connection* (optionally a thread pool) | Background threads: purge, page cleaner, log writer, I/O threads. |
| **Oracle** | Dedicated server processes *or* shared server (dispatcher + pool) | Background processes: DBWn, LGWR, CKPT, SMON, PMON. |
| **SQL Server** | Thread pool with its own user-mode scheduler (SQLOS) | Cooperative scheduling, avoids OS context switches. |
| **SQLite** | *Embedded library* — no server at all | Runs inside the application's process; concurrency via file locks (rollback journal) or WAL mode. |

See the processes from inside PostgreSQL:

```sql
SELECT pid, backend_type, state, wait_event_type, wait_event
FROM   pg_stat_activity
ORDER  BY backend_type;
```

---

## 4. Design dimensions you will meet again and again

| Dimension | Option A | Option B | Where discussed |
|-----------|----------|----------|-----------------|
| Storage layout | Row store (NSM) | Column store (DSM) / PAX | 02 |
| Update strategy | In-place + undo log | Out-of-place (append versions / LSM) | 02, 05, 09 |
| Index structure | B+Tree (read-optimized) | LSM-Tree (write-optimized) | 04, 05 |
| Caching | DBMS buffer pool + `O_DIRECT` | Rely on OS page cache / `mmap` | 03 |
| Execution | Tuple-at-a-time iterator | Vectorized / compiled | 06 |
| Concurrency | Pessimistic (2PL) | Optimistic / MVCC | 09 |
| Recovery | Physiological logging (ARIES) | Logical / command logging | 10 |
| Workload | OLTP (short txns, point lookups) | OLAP (scans, aggregates) | all |

The **RUM conjecture** (Athanassoulis et al., EDBT 2016) states the trade-off nicely: an
access method can optimize for at most two of **R**ead overhead, **U**pdate overhead and
**M**emory/space overhead.

---

## 5. Lab

```bash
docker compose up -d
docker compose exec db psql -U postgres -d lab -f /labs/01-architecture.sql
```

The [lab](../../labs/01-architecture.sql) walks through the catalog, backend processes,
key memory settings and an `EXPLAIN` that touches every layer.

## 6. Exercises

1. Run `EXPLAIN (ANALYZE, BUFFERS)` on a query twice. Why do `shared read` blocks
   turn into `shared hit` blocks on the second run? Which component is responsible?
2. Find the OID and on-disk file of a table using `pg_class` and `pg_relation_filepath()`.
3. Why can't SQLite simply adopt PostgreSQL's process model? What would it lose?
4. List three pieces of state that *must* live in shared memory in a process-per-connection DBMS.

## 7. Further reading

- J. M. Hellerstein, M. Stonebraker, J. Hamilton — **Architecture of a Database System**, *Foundations and Trends in Databases* 1(2), 2007. *(The single best overview; read it first.)*
- A. Petrov — **Database Internals**, O'Reilly 2019, Ch. 1 *Introduction and Overview*.
- A. Silberschatz, H. Korth, S. Sudarshan — **Database System Concepts**, 7th ed., ch. *Database-System Architectures*.
- M. Stonebraker, A. Pavlo — **What Goes Around Comes Around… And Around…**, *SIGMOD Record* 53(2), 2024.
- PostgreSQL docs — [Overview of PostgreSQL Internals](https://www.postgresql.org/docs/current/overview.html).
- CMU 15-445/645 — Lecture 01 *Relational Model & Algebra*, [course site](https://15445.courses.cs.cmu.edu/).
