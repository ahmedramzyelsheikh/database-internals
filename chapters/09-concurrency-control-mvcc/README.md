# 09 — Concurrency Control & MVCC

## Learning goals

- Explain **two-phase locking** (2PL, strict 2PL), lock modes, **intention locks** and the compatibility matrix.
- Detect and prevent **deadlocks** (waits-for graph, wait-die / wound-wait).
- Compare **pessimistic** (locking), **optimistic** (OCC) and **timestamp-ordering** protocols.
- Describe the main **MVCC** design choices: version storage, garbage collection, index management.
- Understand PostgreSQL's MVCC from the inside: `xmin`/`xmax`, snapshots, hint bits, **VACUUM**, **HOT**, freezing and **XID wraparound**.
- Know how **Serializable Snapshot Isolation (SSI)** turns SI into true serializability.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Two-phase locking: grow, then shrink**

```mermaid
flowchart LR
    S(["BEGIN"]) --> G1["lock A"] --> G2["lock B"] --> G3["lock C"]
    G3 --> LP{{"lock point:<br/>all locks held"}}
    LP --> R1["release A"] --> R2["release B"] --> R3["release C"] --> E(["END"])
    subgraph grow ["growing phase: acquire only"]
        G1
        G2
        G3
    end
    subgraph shrink ["shrinking phase: release only"]
        R1
        R2
        R3
    end
    NOTE["Strict 2PL: hold exclusive locks until COMMIT,<br/>so the shrinking phase happens at commit"] -.-> shrink
```

**2. A deadlock is a cycle in the waits-for graph**

```mermaid
flowchart LR
    T1(("T1")) -->|"waits for row 7002<br/>held by"| T2(("T2"))
    T2 -->|"waits for row 7001<br/>held by"| T1
    DET["deadlock detector<br/>(after deadlock_timeout)"] -.->|"abort one victim"| T2
```

**3. Is this tuple version visible to my snapshot? (PostgreSQL)**

```mermaid
flowchart TD
    S(["tuple version"]) --> X1{"xmin committed and<br/>visible in my snapshot?"}
    X1 -->|"no (aborted, in progress,<br/>or started after my snapshot)"| INV(["invisible"])
    X1 -->|"yes"| X2{"xmax set?"}
    X2 -->|"no"| VIS(["visible"])
    X2 -->|"yes"| X3{"xmax committed and<br/>visible in my snapshot?"}
    X3 -->|"yes: deleted before me"| INV
    X3 -->|"no: aborted, in progress,<br/>only a row lock, or later"| VIS
    HB["hint bits cache the commit status<br/>so pg_xact is read only once"] -.-> X1
```

**4. HOT update chain and pruning**

```mermaid
flowchart LR
    IDX["index entry<br/>points to lp 1"] --> LP1["lp 1"]
    LP1 -->|"before pruning"| V1["v1 (dead)"] -->|"t_ctid"| V2["v2 (dead)"] -->|"t_ctid"| V3["v3 (live)<br/>heap-only tuple"]
    LP1 -.->|"after pruning:<br/>LP_REDIRECT"| V3
    NOTE["same page + no indexed column changed<br/>= no new index entries"] -.-> V3
```

---

## 1. Two-Phase Locking (2PL)

A transaction has a **growing phase** (acquire locks, release none) and a **shrinking phase**
(release locks, acquire none). 2PL guarantees **conflict-serializability** (Eswaran et al., 1976).

- **Strict 2PL**: hold *exclusive* locks until commit/abort → no cascading aborts. **Rigorous / strong strict 2PL** holds *all* locks until the end. This is what real systems implement.
- Problems: **deadlocks**, reduced concurrency (readers block writers and vice versa), and **phantoms**,
  because locking existing rows does not lock rows that don't exist yet. Solutions: **predicate locks**,
  **index-range / next-key locks** (InnoDB *gap locks*), or table locks.

### Lock modes and multi-granularity locking (Gray et al., 1976)

| held \ requested | IS | IX | S | SIX | X |
|------------------|:--:|:--:|:-:|:---:|:-:|
| **IS**  | ✓ | ✓ | ✓ | ✓ | ✗ |
| **IX**  | ✓ | ✓ | ✗ | ✗ | ✗ |
| **S**   | ✓ | ✗ | ✓ | ✗ | ✗ |
| **SIX** | ✓ | ✗ | ✗ | ✗ | ✗ |
| **X**   | ✗ | ✗ | ✗ | ✗ | ✗ |

To lock a row in `X`, first take `IX` on the table (and database). This lets a table-level `S`
request detect conflicts without scanning every row lock.

PostgreSQL has **8 table-level lock modes** (`ACCESS SHARE` … `ACCESS EXCLUSIVE`) and 4 row-level modes
(`FOR KEY SHARE`, `FOR SHARE`, `FOR NO KEY UPDATE`, `FOR UPDATE`). Row locks are stored **in the tuple
header** (`xmax` + infomask bits, with a *MultiXact* when several transactions share-lock a row), not in
the shared lock table, so locking a million rows costs no shared memory.

### Deadlocks

- **Detection**: build the *waits-for graph*, find a cycle, abort a victim. PostgreSQL runs the check
  after waiting `deadlock_timeout` (1 s); InnoDB checks immediately (`innodb_deadlock_detect`).
- **Prevention** using timestamps (older = higher priority):
  - **wait-die**: an older txn waits for a younger; a younger requesting from an older *dies* (aborts).
  - **wound-wait**: an older txn *wounds* (aborts) the younger holder; a younger waits.
- **Avoid** in applications: always lock rows in a consistent order (e.g., `ORDER BY id FOR UPDATE`).

---

## 2. Optimistic and timestamp-based protocols

- **Basic Timestamp Ordering (T/O)**: each item keeps `read_ts` and `write_ts`; an operation arriving "too late" aborts. Thomas Write Rule skips obsolete writes.
- **Optimistic Concurrency Control** (Kung & Robinson, TODS 1981): *read* phase (private workspace) → *validation* (check for conflicts with transactions that committed meanwhile) → *write* phase. Great when conflicts are rare. Used by Hekaton (SQL Server in-memory), Silo, FoundationDB, many ORMs (version columns, see Chapter 08).

---

## 3. Multi-Version Concurrency Control (MVCC)

Keep **several versions** of each row; every transaction reads from a **snapshot**. Result:
**readers never block writers and writers never block readers**. Writers still conflict with writers.
Origins: Reed's thesis (MIT, 1978), Bernstein & Goodman (1983); first commercial use in InterBase and Oracle.

### Design dimensions (Wu, Arulraj, Lin, Xian, Pavlo, VLDB 2017)

| Dimension | Options | Who |
|-----------|---------|-----|
| **Version storage** | *Append-only* (new version = new tuple in the same table) | **PostgreSQL** |
| | *Time-travel* (old versions in a separate table) | SAP HANA, SQL Server (tempdb version store) |
| | *Delta / undo* (update in place; old values in an undo log/segment) | **MySQL InnoDB**, **Oracle** |
| **Version chain order** | oldest→newest (O2N) / newest→oldest (N2O) | PG: O2N via `t_ctid`; InnoDB/Oracle: N2O via roll pointers |
| **Garbage collection** | tuple-level (vacuum / background purge) vs transaction-level | PG `VACUUM`; InnoDB *purge threads* |
| **Index management** | *physical pointers* (each index points to a specific version) | PostgreSQL (TIDs) → every non-HOT update touches every index |
| | *logical pointers* (index stores the PK, version resolved in the primary index) | InnoDB, MySQL |
| **Concurrency protocol on top** | MV-2PL, MV-OCC, MV-T/O, SI, SSI | PG: SI / SSI; InnoDB: SI + locking reads |

### PostgreSQL MVCC in detail

Each tuple has `xmin` (creator) and `xmax` (deleter/locker). A **snapshot** is
`xmin:xmax:xip_list`: all XIDs `< xmin` are finished, all `≥ xmax` are in the future, those in
`xip_list` were in progress. A tuple version is visible to a snapshot if

> its `xmin` is **committed and visible** in the snapshot **and** its `xmax` is empty, aborted, or not visible in the snapshot.

Commit status comes from the **CLOG** (`pg_xact`: 2 bits per transaction) and is cached in the
tuple's **hint bits** on first access. That is why the first read after a bulk load writes pages (Chapter 03).

- `UPDATE` = mark the old version's `xmax` + insert a new version (`t_ctid` chain).
- `DELETE` = set `xmax` only.
- **HOT (Heap-Only Tuple) updates**: if no indexed column changes *and* the new version fits on the
  same page, no new index entries are created. The old line pointer becomes a *redirect*. Lowering `fillfactor` makes HOT more likely.
- **VACUUM** removes versions invisible to every snapshot (older than the *xmin horizon*), records
  free space in the FSM, sets **visibility map** bits, and **freezes** old tuples.
- **Freezing and wraparound**: XIDs are 32-bit and compared modulo 2³². A tuple older than ~2 billion
  transactions would suddenly look like it's "in the future". VACUUM marks old tuples *frozen*.
  `autovacuum_freeze_max_age` (200 M) forces anti-wraparound vacuums. Monitor `age(datfrozenxid)`.
- **The xmin horizon problem**: one long-running transaction, an abandoned replication slot or a stale
  prepared transaction prevents VACUUM from cleaning *anything* newer, and tables bloat.

### InnoDB in contrast

Updates happen **in place** in the clustered index; the previous version goes to the **undo log**,
reachable through `DB_ROLL_PTR`. A consistent read rebuilds the old version by applying undo records.
**Purge** threads discard undo no longer needed. Long transactions grow the *history list length*.
No vacuum, but reads of old snapshots get slower, and secondary indexes need delete-marking + purge.

---

## 4. Serializable Snapshot Isolation (SSI)

Fekete et al. (TODS 2005) proved that every SI anomaly contains a **dangerous structure**: two
consecutive **rw-antidependencies** `T1 →rw T2 →rw T3` where T3 commits first (T1 may equal T3).
Cahill et al. (SIGMOD 2008) track rw-dependencies with non-blocking **SIREAD locks** and abort the
*pivot*. PostgreSQL 9.1 implemented it (Ports & Grittner, VLDB 2012):

- no blocking added, only extra aborts (false positives possible);
- SIREAD locks on tuples, pages or relations (escalation when too many, `max_pred_locks_per_transaction`);
- `SERIALIZABLE READ ONLY DEFERRABLE` waits for a *safe snapshot* and then runs with no overhead and no risk of abort.

---

## 5. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/09-concurrency-control-mvcc.sql
```

The [lab](../../labs/09-concurrency-control-mvcc.sql) will:

1. read `xmin`, `xmax`, the current XID and **snapshot** (`pg_current_snapshot()`);
2. follow an **update chain** with `pageinspect` and see a **row lock** stored in `xmax`;
3. compare **HOT vs non-HOT** updates (`n_tup_hot_upd`, line pointer redirects);
4. create **bloat**, then watch `VACUUM` and `VACUUM FULL` reclaim it;
5. show how an open transaction **pins the xmin horizon** and blocks cleanup;
6. inspect **table and row locks** in `pg_locks`, `SKIP LOCKED` and `NOWAIT`;
7. provoke and read a real **deadlock** error;
8. look at XID **age** and freezing.

## 6. Exercises

1. Prove that 2PL schedules are conflict-serializable (hint: order transactions by their *lock point*).
2. Why does PostgreSQL need `VACUUM` while InnoDB doesn't? What does InnoDB pay instead?
3. A table with 5 indexes gets 10 000 updates/s on a non-indexed column. How do HOT updates and `fillfactor` change the write volume?
4. Under wound-wait, can a transaction starve? Under wait-die?
5. Compute when a database doing 20 000 XIDs/s would hit the 2-billion wraparound limit without freezing.

## 7. Further reading

- P. Bernstein, V. Hadzilacos, N. Goodman — **Concurrency Control and Recovery in Database Systems**, Addison-Wesley 1987 ([free from Microsoft Research](https://www.microsoft.com/en-us/research/people/philbe/book/)).
- J. Gray, R. Lorie, G. Putzolu, I. Traiger — **Granularity of Locks and Degrees of Consistency in a Shared Data Base**, 1976.
- H. T. Kung, J. Robinson — **On Optimistic Methods for Concurrency Control**, ACM TODS 6(2), 1981.
- P. Bernstein, N. Goodman — **Multiversion Concurrency Control: Theory and Algorithms**, ACM TODS 8(4), 1983.
- Y. Wu, J. Arulraj, J. Lin, R. Xian, A. Pavlo — **An Empirical Evaluation of In-Memory Multi-Version Concurrency Control**, VLDB 2017.
- A. Fekete et al. — **Making Snapshot Isolation Serializable**, ACM TODS 30(2), 2005.
- M. Cahill, U. Röhm, A. Fekete — **Serializable Isolation for Snapshot Databases**, SIGMOD 2008.
- D. Ports, K. Grittner — **Serializable Snapshot Isolation in PostgreSQL**, VLDB 2012.
- A. Petrov — **Database Internals**, Ch. 5 *Transaction Processing and Recovery* (concurrency control section).
- E. Rogov — **PostgreSQL 14 Internals**, Part I *Isolation and MVCC* and Part III *Locks*.
- H. Suzuki — **The Internals of PostgreSQL**, ch. 5 *Concurrency Control*, ch. 6 *VACUUM* ([interdb.jp](https://www.interdb.jp/pg/)).
- PostgreSQL docs — [Concurrency Control](https://www.postgresql.org/docs/current/mvcc.html), [Routine Vacuuming](https://www.postgresql.org/docs/current/routine-vacuuming.html).
- MySQL docs — [InnoDB Multi-Versioning](https://dev.mysql.com/doc/refman/8.4/en/innodb-multi-versioning.html), [InnoDB Locking](https://dev.mysql.com/doc/refman/8.4/en/innodb-locking.html).
- CMU 15-445 — Lectures *Concurrency Control Theory*, *Two-Phase Locking*, *Optimistic CC*, *Multi-Version CC*.
