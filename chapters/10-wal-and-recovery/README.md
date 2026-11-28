# 10 — Write-Ahead Logging & Crash Recovery

> *"The log is the database."* (a common saying since Gray & Reuter; the data files are just a cache of the log's effects.)

## Learning goals

- Explain why every serious DBMS uses a **write-ahead log** and the two rules it enforces.
- Classify buffer policies: **STEAL / NO-STEAL**, **FORCE / NO-FORCE**, and why WAL enables *steal + no-force*.
- Describe log record types: **physical**, **logical**, **physiological**; LSNs; `pageLSN`.
- Walk through **ARIES**: analysis, redo (*repeating history*), undo with **CLRs**.
- Understand **checkpoints**, **full-page writes / torn pages**, **group commit**, and `synchronous_commit`.
- Decode real WAL records with `pg_walinspect` and measure WAL volume.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. The two WAL rules in action**

```mermaid
sequenceDiagram
    participant T as Transaction
    participant BP as Buffer pool
    participant WB as WAL buffer
    participant WD as WAL on disk
    participant DD as Data file on disk
    T->>BP: modify page P (pageLSN = 120)
    T->>WB: WAL record, LSN 120
    T->>WB: COMMIT record, LSN 150
    WB->>WD: fsync up to LSN 150
    Note over T,WD: Rule 2 (commit rule): COMMIT returns only now
    WD-->>T: COMMIT OK
    Note over BP,DD: Rule 1 (write-ahead): P may be written only if WAL is flushed past 120
    BP->>DD: checkpointer writes page P later
```

**2. ARIES recovery: analysis, redo, undo**

```mermaid
flowchart LR
    CK["last checkpoint<br/>(txn table + dirty page table)"] --> AN["Step 1 · ANALYSIS<br/>scan forward:<br/>find losers and dirty pages"]
    AN --> RE["Step 2 · REDO<br/>from min recLSN:<br/>repeat history, apply every change<br/>whose LSN is greater than pageLSN"]
    RE --> UN["Step 3 · UNDO<br/>roll back losers in reverse LSN order,<br/>write a CLR for each step"]
    UN --> OPEN(["database open"])
    PG["PostgreSQL: redo only<br/>(MVCC makes undo unnecessary)"] -.-> RE
```

**3. Full-page writes: why WAL spikes after a checkpoint**

```mermaid
flowchart TD
    M(["modify page P"]) --> Q{"first change to P since<br/>the last checkpoint?"}
    Q -->|"yes"| FPI["log the WHOLE 8 KiB page image<br/>(protects against a torn write)"]
    Q -->|"no"| SMALL["log only the small change<br/>(~50-100 bytes)"]
    FPI & SMALL --> APPLY["apply the change to P in the buffer pool"]
```

---

## 1. Why a log?

Writing every modified page to its home location at commit (FORCE) is slow, because it means random I/O
on many pages. Not writing them is unsafe, because a crash loses committed data. The solution is to append a
small, sequential **log record** describing each change and make *that* durable.

### Buffer-management policies (Härder & Reuter, 1983)

| | **FORCE** (write all dirty pages at commit) | **NO-FORCE** |
|-|---------------------------------------------|--------------|
| **NO-STEAL** (uncommitted pages never written) | no undo, no redo; terrible performance | redo only |
| **STEAL** (uncommitted pages may be written) | undo only | **undo + redo, best performance** ← ARIES, every modern DBMS |

### The two WAL rules

1. **Write-ahead**: a log record describing a change must be on stable storage **before** the changed
   page is written to disk (`pageLSN ≤ flushedLSN`). This makes **undo** possible after STEAL.
2. **Commit rule**: all log records of a transaction, including its **commit record**, must be durable
   **before** the commit is acknowledged. This makes **redo** possible under NO-FORCE.

---

## 2. Log records and LSNs

Every record gets a monotonically increasing **Log Sequence Number** (in PostgreSQL, the byte position
in the WAL stream, e.g. `0/1A2B3C4`). Each page stores the LSN of the last record applied to it
(`pd_lsn`, the *pageLSN*). Redo of a record is needed only if `pageLSN < recordLSN`, so **redo is idempotent**.

| Logging style | Content | Pros / cons |
|---------------|---------|-------------|
| **Physical** | byte-level before/after images of a page region | simple, idempotent; large |
| **Logical** | the operation: `INSERT INTO t VALUES (…)` | compact; hard to redo after partial failures; needs a consistent state |
| **Physiological** | *physical to a page, logical within it*: "insert tuple X into slot 7 of page 42" | the standard (ARIES, PostgreSQL, InnoDB redo) |

PostgreSQL WAL records are produced by *resource managers* (`Heap`, `Btree`, `Transaction`, `XLOG`, …).
A record has a header (`xl_tot_len`, `xl_xid`, `xl_prev`, `xl_info`, `xl_rmid`, CRC) and *block references*
(which pages it touches), optionally with a **full-page image (FPI)**.

---

## 3. ARIES (Mohan et al., TODS 1992)

**A**lgorithms for **R**ecovery and **I**solation **E**xploiting **S**emantics. It is used, with variations, by
DB2, SQL Server, InnoDB and many others.

Key data structures:
- each log record has `prevLSN` (previous record of the same transaction);
- **Transaction Table** (active txns, their `lastLSN`, status);
- **Dirty Page Table (DPT)**: dirty pages and their `recLSN` (first LSN that dirtied them);
- **Compensation Log Records (CLRs)**: logged *while undoing*, with `undoNextLSN`, so undo never has to be undone.

### The three passes

```text
 log:  ... [checkpoint] .............................................. [crash]
              │ ─────────── 1. ANALYSIS ───────────────────────────────▶ │
              │   rebuild Transaction Table + DPT, find winners/losers   │
        min(recLSN) ─────── 2. REDO ───────────────────────────────────▶ │
              │   "repeat history": reapply ALL changes (even of losers) │
              │◀────────────── 3. UNDO ──────────────────────────────────│
                  roll back losers in reverse LSN order, writing CLRs
```

1. **Analysis**: scan forward from the last checkpoint; determine which transactions were active at the crash (*losers*) and which pages may be dirty.
2. **Redo**: from the smallest `recLSN` in the DPT, reapply every logged change whose `LSN > pageLSN`. Afterwards the database is in *exactly* the state at the crash.
3. **Undo**: roll back the loser transactions, writing CLRs; a crash during undo resumes where it left off.

**Fuzzy checkpoints** write `BEGIN_CHECKPOINT` / `END_CHECKPOINT` with the Transaction Table and DPT
*without* stopping the system or flushing pages.

### PostgreSQL's variant

PostgreSQL needs **no undo pass**. Thanks to MVCC, aborted transactions' tuples stay on disk but are
invisible (their XID is marked aborted in `pg_xact`, and VACUUM removes them later). Recovery is
**redo-only**: start at the last checkpoint's **REDO point** (`pg_control`) and replay WAL to the end.
The same mechanism drives **physical replication** (standbys replay WAL continuously) and
**point-in-time recovery (PITR)** (base backup + archived WAL + `recovery_target_time`).

InnoDB has both a **redo log** (physiological, `ib_redo*` files) and **undo logs** (in undo tablespaces,
also used for MVCC). Its recovery is redo → rollback of incomplete transactions (in the background).

---

## 4. Torn pages and full-page writes

An 8 KiB page is written as several 4 KiB/512 B sectors. A crash mid-write leaves a *torn* page mixing
old and new halves, and redo cannot fix a page whose base state is garbage.

- **PostgreSQL**: `full_page_writes = on`. The **first** modification of each page after a checkpoint
  logs the **entire page image**. Recovery restores the image, then applies later records.
  This is why WAL volume spikes right after a checkpoint (the lab measures it), and why longer
  checkpoint intervals reduce WAL. `wal_compression` (lz4/zstd) shrinks FPIs.
- **InnoDB**: the **doublewrite buffer** writes pages to a doublewrite area first, then to their home.
- **Checksums** detect torn/corrupt pages (`data_checksums`, enabled by default in `initdb` since PG18).

---

## 5. Commit performance

| Technique | Idea |
|-----------|------|
| **Group commit** | one `fsync` makes many transactions' commit records durable (`commit_delay`, `commit_siblings`) |
| **Asynchronous commit** | `synchronous_commit = off`: ack before WAL flush; a crash may lose the last few hundred ms of commits, **but never corrupts** the database |
| **WAL buffers / WAL writer** | `wal_buffers`, `wal_writer_delay` |
| **Synchronous replication levels** | `synchronous_commit = remote_write / on / remote_apply` with `synchronous_standby_names` (Chapter 11) |
| **Unlogged tables** | no WAL at all, truncated after a crash, not replicated |
| **Non-volatile memory / log shipping to storage** | Aurora ships only redo records to a storage tier (*"the log is the database"*) |

---

## 6. Checkpoints

A checkpoint flushes all dirty buffers and records a **REDO point**: after a crash, replay starts there.
Triggered by `checkpoint_timeout` (5 min) or `max_wal_size` (1 GB). Spread out over
`checkpoint_completion_target` (0.9) to avoid I/O spikes. Monitor `pg_stat_checkpointer` (PG17+):
many *requested* (size-triggered) checkpoints mean `max_wal_size` is too small.

Trade-off: frequent checkpoints → faster recovery, more FPIs (WAL volume) and more writes.
Rare checkpoints → less I/O, longer crash recovery.

---

## 7. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/10-wal-and-recovery.sql
```

The [lab](../../labs/10-wal-and-recovery.sql) will:

1. read the current **LSN**, WAL file name and `pg_control` checkpoint data;
2. measure **WAL bytes per operation** (`INSERT`, `UPDATE`, `DELETE`, index maintenance);
3. decode the actual **WAL records** of a transaction with `pg_walinspect`;
4. prove the **full-page-write** effect: the same update costs much more WAL right after a checkpoint;
5. compare **logged vs unlogged** tables and **`synchronous_commit` on vs off**;
6. see the `pageLSN` on a heap page match the WAL;
7. read checkpointer statistics.

To *see* crash recovery, kill the server and watch the log:

```bash
docker compose exec db psql -U postgres -d lab -c "CREATE TABLE crash_test AS SELECT generate_series(1,100000) g;"
docker compose kill -s KILL db && docker compose start db
docker compose logs db | grep -iE "redo|recovery|checkpoint"
# "database system was interrupted ... redo starts at 0/... redo done at 0/..."
```

> Note: the lab container has no volume, but `kill` + `start` keeps the container's filesystem, so recovery runs on the same data.

## 8. Exercises

1. Why does ARIES redo the changes of *loser* transactions, only to undo them afterwards?
2. Show that redo is idempotent with pageLSNs even if the system crashes *during* recovery.
3. Why can PostgreSQL skip the undo pass? What does it pay for that elsewhere?
4. With `synchronous_commit = off`, which ACID property is weakened, and by how much? Can it cause corruption?
5. A bulk load writes 10 GB of WAL. Name three ways to reduce that.

## 9. Further reading

- C. Mohan, D. Haderle, B. Lindsay, H. Pirahesh, P. Schwarz — **ARIES: A Transaction Recovery Method Supporting Fine-Granularity Locking and Partial Rollbacks Using Write-Ahead Logging**, ACM TODS 17(1), 1992. *(The classic.)*
- T. Härder, A. Reuter — **Principles of Transaction-Oriented Database Recovery**, ACM Computing Surveys 15(4), 1983.
- J. Gray, A. Reuter — **Transaction Processing: Concepts and Techniques**, ch. 9–11 (log manager, recovery).
- A. Petrov — **Database Internals**, Ch. 5 *Transaction Processing and Recovery* (recovery, WAL, ARIES).
- Silberschatz et al. — **Database System Concepts**, 7th ed., ch. *Recovery System*.
- A. Verbitski et al. — **Amazon Aurora: Design Considerations for High Throughput Cloud-Native Relational Databases**, SIGMOD 2017.
- T. Wang, R. Johnson — **Scalable Logging through Emerging Non-Volatile Memory**, VLDB 2014.
- E. Rogov — **PostgreSQL 14 Internals**, Part II *Buffer Cache and WAL*.
- H. Suzuki — **The Internals of PostgreSQL**, ch. 9 *Write Ahead Logging*.
- PostgreSQL docs — [Reliability and the Write-Ahead Log](https://www.postgresql.org/docs/current/wal.html), [pg_walinspect](https://www.postgresql.org/docs/current/pgwalinspect.html).
- MySQL docs — [InnoDB Redo Log](https://dev.mysql.com/doc/refman/8.4/en/innodb-redo-log.html), [Doublewrite Buffer](https://dev.mysql.com/doc/refman/8.4/en/innodb-doublewrite-buffer.html).
- CMU 15-445 — Lectures *Database Logging*, *Database Recovery*.
