# 12 — Case Study: SQLite Internals

> *"SQLite does not compete with client/server databases. SQLite competes with `fopen()`."*
> — sqlite.org, *Appropriate Uses For SQLite*

SQLite is the most widely deployed database engine in the world: it ships in every phone, browser,
and operating system. It is also one of the best codebases for studying database internals, since the
whole engine is one C file (the *amalgamation*, ~250 K lines including comments) with outstanding documentation.

## Learning goals

- Trace a statement through SQLite's layers: **tokenizer → parser → code generator → VDBE → B-tree → pager → VFS**.
- Read the **database file format**: the 100-byte header, page types, cells, varints and the record format.
- Explain **table B+Trees vs index B-trees**, `rowid` tables vs `WITHOUT ROWID` tables, and overflow pages.
- Describe **atomic commit** with a rollback journal and with **WAL**, and SQLite's locking states.
- Read **VDBE bytecode** and **query plans**, and understand SQLite's planner (NGQP), automatic indexes and skip-scan.
- Understand **type affinity**, `STRICT` tables, the free list and `VACUUM`.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. SQLite's layers**

```mermaid
flowchart TD
    APP(["application: sqlite3_prepare_v2 / sqlite3_step"]) --> TOK["Tokenizer"]
    TOK --> PAR["Parser (Lemon LALR)"]
    PAR --> CG["Code generator + query planner (NGQP)"]
    CG --> VDBE["VDBE: bytecode virtual machine<br/>OpenRead, SeekRowid, Column, ResultRow"]
    VDBE --> BT["B-tree module<br/>table b-trees (rowid), index b-trees"]
    BT --> PG["Pager<br/>page cache, transactions, locks,<br/>rollback journal or WAL"]
    PG --> VFS["VFS: OS interface"]
    VFS --> FILE[("lab.db + -journal or -wal / -shm")]
```

**2. File locking states (rollback-journal mode)**

```mermaid
stateDiagram-v2
    [*] --> UNLOCKED
    UNLOCKED --> SHARED: begin reading
    SHARED --> RESERVED: first write (only ONE writer)
    RESERVED --> PENDING: ready to commit, blocks new readers
    PENDING --> EXCLUSIVE: existing readers have finished
    EXCLUSIVE --> UNLOCKED: commit done (journal deleted)
    SHARED --> UNLOCKED: read finished
```

**3. WAL mode: readers and the writer don't block each other**

```mermaid
sequenceDiagram
    participant R as Reader
    participant W as Writer
    participant WAL as db-wal (+ wal-index in db-shm)
    participant DB as main db file
    R->>WAL: take end mark = frame 100 (my snapshot)
    W->>WAL: append frames 101..140, last one marked commit
    R->>WAL: read page 7: newest version at or before frame 100
    R->>DB: page not in WAL: read from main file
    Note over WAL,DB: checkpoint (default every 1000 pages)
    WAL->>DB: copy frames back, then reset WAL when no reader needs it
```

---

## 1. Architecture

```text
            sqlite3_prepare_v2()                         sqlite3_step()
 SQL text ──▶ Tokenizer ──▶ Parser (Lemon LALR(1)) ──▶ Code generator ──▶ prepared statement
                                                         (query planner)    = VDBE bytecode program
                                                                                 │
 ┌───────────────────────────────────────────────────────────────────────────────▼─────────┐
 │ VDBE: virtual machine executing opcodes (OpenRead, SeekGE, Column, ResultRow, Next, …)  │
 ├────────────────────────────────────────────────────────────────────────────────────────────┤
 │ B-tree module: table b-trees (rowid → record) and index b-trees (key → rowid)            │
 ├────────────────────────────────────────────────────────────────────────────────────────────┤
 │ Pager: page cache, transactions, locking, rollback journal / WAL, crash recovery         │
 ├────────────────────────────────────────────────────────────────────────────────────────────┤
 │ VFS (OS interface): open/read/write/sync/lock: unix, win32, memdb, custom (e.g. OPFS)   │
 └────────────────────────────────────────────────────────────────────────────────────────────┘
```

Compared with the client/server systems in chapters 01–11:

| | SQLite | PostgreSQL | MySQL InnoDB |
|-|--------|------------|--------------|
| Process model | library inside the app | process per connection | thread per connection |
| Storage | **one file** (+ journal or WAL) | directory of files per relation | tablespaces (`.ibd`) + redo/undo logs |
| Page size | 4 KiB default (512 B – 64 KiB) | 8 KiB | 16 KiB |
| Table organization | B+Tree keyed by `rowid` (clustered) | heap + secondary indexes | clustered B+Tree on PK |
| Concurrency | many readers, **one writer** (database-level lock) | MVCC, row locks | MVCC (undo) + row/gap locks |
| Isolation | serializable | RC default; SI / SSI available | RR default |
| Execution | bytecode VM (VDBE) | Volcano iterator tree | iterator (with hash joins since 8.0.18) |
| Recovery | rollback journal (undo) **or** WAL (redo) | WAL redo, no undo pass | redo log + undo log |
| Typing | dynamic (type affinity), `STRICT` optional | static | static |

---

## 2. The database file

Everything lives in one file of fixed-size pages, numbered from 1. **Page 1** starts with a 100-byte
header followed by the root page of the `sqlite_schema` table (the catalog).

### File header (selected fields, big-endian)

| Offset | Size | Field |
|-------:|-----:|-------|
| 0 | 16 | magic string `"SQLite format 3\0"` |
| 16 | 2 | page size in bytes (value 1 means 65536) |
| 18 / 19 | 1 / 1 | file format write / read version: 1 = legacy rollback journal, 2 = WAL |
| 20 | 1 | bytes of reserved space at the end of each page (used by encryption/checksum extensions) |
| 24 | 4 | **file change counter** (incremented by each write transaction in rollback mode) |
| 28 | 4 | database size in pages |
| 32 / 36 | 4 / 4 | first **freelist trunk page** / total freelist pages |
| 40 | 4 | **schema cookie**: incremented on every schema change; invalidates prepared statements |
| 44 | 4 | schema format number (4 = current) |
| 52 | 4 | largest root b-tree page (auto/incremental vacuum) |
| 56 | 4 | text encoding: 1 = UTF-8, 2 = UTF-16le, 3 = UTF-16be |
| 60 | 4 | `PRAGMA user_version` (free for the application, often used for migrations) |
| 68 | 4 | `PRAGMA application_id` |
| 96 | 4 | `SQLITE_VERSION_NUMBER` that last wrote the file |

### Page types

| First byte of b-tree page header | Type |
|---------------------------------:|------|
| `0x0D` (13) | **table leaf**: cells hold `(rowid, record)` |
| `0x05` (5) | **table interior**: cells hold `(left child page, rowid key)` |
| `0x0A` (10) | **index leaf**: cells hold key records |
| `0x02` (2) | **index interior**: cells hold `(left child page, key record)` |

Other pages: **overflow** pages (a chain for large payloads), **freelist** trunk and leaf pages,
**pointer-map** pages (with `auto_vacuum`), and the **lock-byte page** at the 1 GiB offset, which is never used for data.

### B-tree page layout (a slotted page again, see Chapter 02)

```text
 ┌────────────────────┬──────────────────────┬────────────────┬──────────────────────────┐
 │ page header 8/12 B │ cell pointer array → │  unallocated   │ ← cell content area      │
 │ type, freeblock,   │ 2-byte offsets,      │                │ cells packed from the end │
 │ #cells, content    │ sorted by key        │                │ + freeblocks, fragments  │
 │ start, frag bytes, │                      │                │                          │
 │ (right child)      │                      │                │                          │
 └────────────────────┴──────────────────────┴────────────────┴──────────────────────────┘
```

### Table B+Trees vs index B-trees

- A **table b-tree** (every ordinary table) is a **B+Tree keyed by the 64-bit `rowid`**. Records live only
  in the leaves; interior pages hold rowid separators. The table is therefore **clustered by rowid**.
  `INTEGER PRIMARY KEY` is an *alias* for the rowid, so there's no separate index.
- An **index b-tree** is a true **B-tree**: keys (index columns + rowid) appear in interior *and* leaf pages, and there is no data payload.
- A **`WITHOUT ROWID`** table is stored as an *index b-tree* keyed by its PRIMARY KEY, so it is clustered on the PK
  like InnoDB (Chapter 13). That makes it smaller and faster for tables with a non-integer or composite PK
  and small rows.

### The record format

A row is serialized as a **record**: a header of **varints** (1–9 bytes, big-endian, 7 bits per byte) giving
the header size and one *serial type* per column, followed by the column bodies.

| Serial type | Meaning | Body size |
|------------:|---------|----------:|
| 0 | NULL | 0 |
| 1 / 2 / 3 / 4 / 5 / 6 | signed integer | 1 / 2 / 3 / 4 / 6 / 8 |
| 7 | IEEE 754 float | 8 |
| 8 / 9 | the integer constant 0 / 1 | 0 |
| N ≥ 12, even | BLOB of (N−12)/2 bytes | (N−12)/2 |
| N ≥ 13, odd | TEXT of (N−13)/2 bytes | (N−13)/2 |

That is why SQLite stores the integer 1 in **zero** bytes and why small integers are compact.
NULLs and trailing columns added by `ALTER TABLE ADD COLUMN` cost almost nothing.

### Overflow

If a cell's payload is larger than the page can hold inline (for a table leaf: `U − 35`, where `U` is the usable page size),
the first part stays in the leaf and the rest goes to a linked list of **overflow pages**. Large BLOBs therefore
read sequentially through a chain. Store them last in the row, or in a separate table.

---

## 3. The pager: transactions, locking and atomic commit

### Locking states (rollback-journal mode)

```text
 UNLOCKED ──read──▶ SHARED ──first write──▶ RESERVED ──commit──▶ PENDING ──▶ EXCLUSIVE
 (many readers may hold SHARED; only one RESERVED writer; PENDING blocks new readers)
```

`BEGIN DEFERRED` (default) takes locks lazily. `BEGIN IMMEDIATE` takes RESERVED at once, so there are no surprises later.
`BEGIN EXCLUSIVE` takes EXCLUSIVE. A conflicting lock yields `SQLITE_BUSY`; set `PRAGMA busy_timeout`.

### Atomic commit with a rollback journal (undo logging)

1. Acquire SHARED, read pages. 2. Acquire RESERVED. 3. Copy the **original** content of every page about to
change into `db-journal`. 4. **fsync the journal**. 5. Acquire EXCLUSIVE, write the modified pages into the
database file. 6. **fsync the database**. 7. Delete/truncate/zero the journal header: this is the **commit point**.
After a crash, a *hot journal* is rolled back on next open. In Chapter 10 terms this is **STEAL + FORCE, undo-only**.

### Write-Ahead Log mode (redo logging)

`PRAGMA journal_mode = WAL` (persistent, stored in the header bytes 18/19 = 2):

- Changes are **appended** to `db-wal` as frames (page images); the main file is not touched at commit.
- A commit is a frame with the *commit* flag + `fsync` of the WAL (with `synchronous = FULL`; `NORMAL` syncs only at checkpoint).
- Readers find the newest version of a page via the **wal-index** (`db-shm`, a shared-memory hash table) and each
  reader uses an **end mark**, which gives **snapshot isolation for readers**. Readers don't block the writer and the writer doesn't block readers.
- Still **one writer at a time**.
- **Checkpoint** copies WAL frames back into the database (`wal_autocheckpoint` = 1000 pages by default;
  modes PASSIVE / FULL / RESTART / TRUNCATE). A reader that is never released prevents the WAL from being reset (WAL growth).
- In Chapter 10 terms this is **NO-STEAL + NO-FORCE, redo-only**.

---

## 4. The VDBE and the query planner

`EXPLAIN <stmt>` prints the bytecode program; `EXPLAIN QUERY PLAN` prints the plan summary:

```text
addr  opcode       p1  p2  p3  ...  comment
0     Init         0   12  0        Start at 12
1     OpenRead     0   2   0   3    root=2 iDb=0; users
2     Integer      42  1   0        r[1]=42
3     SeekRowid    0   11  1        intkey=r[1]
4     Column       0   1   2        r[2]= cursor 0 column 1
5     ResultRow    2   1   0        output=r[2]
...
```

The planner (the **N**ext **G**eneration **Q**uery **P**lanner, 3.8.0, 2013) treats join ordering as a
shortest-path search, keeping the **N best partial paths** at each step. Costs come from heuristics plus
`sqlite_stat1` (and optional `sqlite_stat4` histograms) gathered by `ANALYZE`. Run `PRAGMA optimize` before closing connections.

Notable features:
- **Covering indexes** (`USING COVERING INDEX`).
- **Automatic indexes**: a transient index built for a single query when a join would otherwise be `O(N·M)`.
- **Skip-scan**: an index on `(a, b)` can serve `WHERE b = ?` when `a` has few distinct values *and* `ANALYZE` has run.
- **`USE TEMP B-TREE FOR ORDER BY / GROUP BY / DISTINCT`**: a sorter in a temporary b-tree.
- **Partial indexes, expression indexes, the `likely()` / `unlikely()` hints, `INDEXED BY`**.
- Joins are **nested loops** only, typically **index nested loops** (Chapter 06). Hash joins aren't implemented, and automatic indexes cover the gap.

---

## 5. Types: affinity and STRICT

SQLite is **dynamically typed**: a *value* has a storage class (NULL, INTEGER, REAL, TEXT, BLOB); a *column*
only has a preferred **type affinity** (TEXT, NUMERIC, INTEGER, REAL, BLOB) derived from its declared type name
(`VARCHAR(10)` → TEXT, `INT` → INTEGER, `DECIMAL` → NUMERIC …). `'123'` inserted into an INTEGER column
becomes the integer 123, but `'abc'` is stored as text. `STRICT` tables (3.37, 2021) enforce declared types.

---

## 6. Space management

Deleted pages go to the **freelist**; the file does not shrink. `VACUUM` rebuilds the database into a new
file (compacting and defragmenting), and `VACUUM INTO 'file'` makes a compact backup.
`PRAGMA auto_vacuum = FULL | INCREMENTAL` moves free pages to the end and truncates (requires pointer-map pages; set before creating tables).

---

## 7. Lab

You need the official `sqlite3` CLI (it includes the `dbstat` and `sqlite_dbpage` virtual tables):

```bash
# macOS: brew install sqlite   |  Debian/Ubuntu: apt install sqlite3  |  Windows: winget install SQLite.SQLite
sqlite3 /tmp/lab12.db ".read labs/12-sqlite-internals.sql"
```

The [lab](../../labs/12-sqlite-internals.sql) will:

1. decode the **100-byte file header** byte by byte with `sqlite_dbpage`;
2. map every b-tree with `dbstat`: depth, page types, fill, overflow chains;
3. compare a **rowid table**, an **`INTEGER PRIMARY KEY`** table and a **`WITHOUT ROWID`** table;
4. read **VDBE bytecode** and **query plans** (covering index, temp b-tree sort, automatic index, skip-scan after `ANALYZE`);
5. switch to **WAL**, watch frames accumulate and checkpoint them;
6. grow the **freelist** with deletes and shrink the file with `VACUUM`;
7. explore **type affinity** vs **STRICT** tables.

## 8. Exercises

1. How many bytes does the record `(NULL, 0, 1, 1000, 'hi')` take? Write down its header of serial types.
2. Why is `INTEGER PRIMARY KEY` faster than `INT PRIMARY KEY` (note the spelling)? Check with `EXPLAIN QUERY PLAN`.
3. In WAL mode, why can a long-running read transaction make the WAL file grow without bound?
4. Rollback journal = undo log, WAL = redo log. Which one needs to `fsync` the main database file at every commit, and why?
5. When would you choose `WITHOUT ROWID`? When is it a bad idea? (Hint: row size vs page size.)

## 9. Further reading

- K. P. Gaffney, M. Prammer, L. Brasfield, D. R. Hipp, D. Kennedy, J. M. Patel — **SQLite: Past, Present, and Future**, VLDB 2022.
- SQLite docs: [Architecture](https://www.sqlite.org/arch.html) · [Database File Format](https://www.sqlite.org/fileformat2.html) · [Atomic Commit](https://www.sqlite.org/atomiccommit.html) · [WAL](https://www.sqlite.org/wal.html) · [File Locking](https://www.sqlite.org/lockingv3.html) · [Query Optimizer Overview](https://www.sqlite.org/optoverview.html) · [The Next-Generation Query Planner](https://www.sqlite.org/queryplanner-ng.html) · [VDBE opcodes](https://www.sqlite.org/opcode.html) · [Datatypes](https://www.sqlite.org/datatype3.html) · [STRICT tables](https://www.sqlite.org/stricttables.html) · [How SQLite Is Tested](https://www.sqlite.org/testing.html) · [dbstat](https://www.sqlite.org/dbstat.html).
- S. Haldar — **SQLite Database System: Design and Implementation**, 2nd ed. (2015), a walkthrough of the source code.
- J. A. Kreibich — **Using SQLite**, O'Reilly 2010.
- M. Owens, G. Allen — **The Definitive Guide to SQLite**, 2nd ed., Apress 2010.
- D. R. Hipp — talk *SQLite: The Database at the Edge of the Network* (CMU Database Group seminar series).
- Source: [sqlite.org/src](https://www.sqlite.org/src) (`btree.c`, `pager.c`, `wal.c`, `vdbe.c`, `where.c`).
