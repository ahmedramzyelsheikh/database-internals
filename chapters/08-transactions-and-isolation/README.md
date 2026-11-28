# 08 — Transactions & Isolation Levels

> *"Isolation is the property most often misunderstood, and its weaker levels are the default in almost every database."*
> — paraphrasing Bailis et al., *Highly Available Transactions* (VLDB 2014)

## Learning goals

- Define **ACID** precisely and say which DBMS component gives each property.
- Recognize every classic **anomaly**: dirty read/write, non-repeatable read, phantom, lost update, read skew, **write skew**.
- Explain the ANSI SQL-92 levels, why Berenson et al. (1995) called them ambiguous, and what **Snapshot Isolation** is.
- Know what each isolation level *actually* means in PostgreSQL, MySQL/InnoDB, Oracle and SQL Server.
- Reproduce the anomalies with two concurrent sessions, and fix them with the right tool.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Which anomaly does each level prevent? (PostgreSQL)**

```mermaid
flowchart LR
    subgraph levels ["Isolation level"]
        RC["READ COMMITTED<br/>(default)"]
        RR["REPEATABLE READ<br/>= snapshot isolation"]
        SER["SERIALIZABLE<br/>= SSI"]
    end
    DR["dirty read"]:::blocked
    NRR["non-repeatable read"]
    PH["phantom"]
    LU["lost update"]
    WS["write skew"]
    RC -->|"prevents"| DR
    RR -->|"prevents"| NRR
    RR -->|"prevents"| PH
    RR -->|"prevents (error 40001)"| LU
    SER -->|"prevents"| WS
    classDef blocked fill:#e8f5e9,stroke:#2e7d32
```

**2. Lost update: two read-modify-write cycles**

```mermaid
sequenceDiagram
    participant A as Transaction A
    participant DB as Row: balance = 100
    participant B as Transaction B
    A->>DB: SELECT balance  (reads 100)
    B->>DB: SELECT balance  (reads 100)
    B->>DB: UPDATE balance = 100 + 10
    B->>DB: COMMIT  (balance = 110)
    A->>DB: UPDATE balance = 100 + 20
    A->>DB: COMMIT  (balance = 120)
    Note over DB: expected 130: B's deposit is LOST
    Note over A,B: fix: UPDATE ... SET balance = balance + 20, or FOR UPDATE, or a version column
```

**3. Write skew: the anomaly snapshot isolation allows**

```mermaid
sequenceDiagram
    participant A as Alice (REPEATABLE READ)
    participant DB as doctors table
    participant B as Bob (REPEATABLE READ)
    A->>DB: count on-call = 2  (snapshot)
    B->>DB: count on-call = 2  (snapshot)
    A->>DB: UPDATE alice SET on_call = false
    B->>DB: UPDATE bob SET on_call = false
    Note over A,B: different rows: no write-write conflict
    A->>DB: COMMIT ✓
    B->>DB: COMMIT ✓
    Note over DB: 0 doctors on call: invariant broken
    Note over A,B: SERIALIZABLE (SSI) sees the rw-dependency cycle and aborts one of them
```

---

## 1. ACID

| Property | Meaning | Implemented by |
|----------|---------|----------------|
| **Atomicity** | all or nothing; a failed transaction leaves no trace | undo (rollback) + the log (Chapter 10) |
| **Consistency** | a transaction moves the DB from one valid state to another (constraints, triggers) | the application + constraint checking |
| **Isolation** | concurrent transactions behave *as if* run one after another (to the degree the level promises) | concurrency control (Chapter 09) |
| **Durability** | once committed, never lost, even on a crash | WAL flushed at commit (Chapter 10) + replication (Chapter 11) |

The acronym comes from Härder & Reuter, *Principles of Transaction-Oriented Database Recovery*
(ACM Computing Surveys, 1983). Note that the "C" is mostly the application's job; Kleppmann
remarks that it was added "to make the acronym work".

---

## 2. Serializability: the gold standard

A **schedule** interleaves operations of concurrent transactions. It is **serializable** if its
effect equals *some* serial order of the same transactions.

- **Conflict serializability**: two operations *conflict* if they belong to different transactions,
  touch the same item, and at least one is a write (`r-w`, `w-r`, `w-w`). Build the
  **precedence (serialization) graph**: an edge `Tᵢ → Tⱼ` per conflict. The schedule is conflict-serializable
  **iff the graph is acyclic**.
- **View serializability**: a broader class; NP-complete to test, so no system uses it directly.

```text
 T1: r(A)        w(A)            T1 ──rw on A──▶ T2
 T2:      r(A)        w(A)       T2 ──rw on A──▶ T1   → cycle → NOT serializable (lost update)
```

---

## 3. The anomalies

| Anomaly | Schedule sketch | Example |
|---------|-----------------|---------|
| **Dirty write (P0)** | `w1(x) w2(x) … c1/a1` | two transactions overwrite each other's uncommitted data |
| **Dirty read (P1)** | `w1(x) r2(x) … a1` | T2 reads a value that T1 then rolls back |
| **Non-repeatable / fuzzy read (P2)** | `r1(x) w2(x) c2 r1(x)` | reading the same row twice gives different values |
| **Phantom (P3)** | `r1(P) w2(y in P) c2 r1(P)` | re-running a `WHERE` query returns new rows |
| **Lost update (P4)** | `r1(x) r2(x) w2(x) c2 w1(x) c1` | two read-modify-write cycles, one increment vanishes |
| **Read skew (A5A)** | `r1(x) w2(x) w2(y) c2 r1(y)` | T1 sees x before and y after a transfer → total is wrong |
| **Write skew (A5B)** | `r1(x) r1(y) r2(x) r2(y) w1(y) w2(x)` | each checks a constraint, each writes a *different* row, together they break it |

**Write skew** is the anomaly that Snapshot Isolation still allows: the classic example is
"at least one doctor must be on call". Alice and Bob both see two doctors on call, both take
themselves off, and nobody is left. No row was written twice, so no write-write conflict is detected.

---

## 4. Isolation levels

### ANSI SQL-92 (defined by the phenomena they forbid)

| Level | Dirty read | Non-repeatable read | Phantom |
|-------|:---:|:---:|:---:|
| READ UNCOMMITTED | possible | possible | possible |
| READ COMMITTED | ✗ | possible | possible |
| REPEATABLE READ | ✗ | ✗ | possible |
| SERIALIZABLE | ✗ | ✗ | ✗ |

### The critique (Berenson, Bernstein, Gray, Melton, O'Neil, O'Neil, SIGMOD 1995)

- The English definitions are ambiguous; read *strictly* they don't even forbid dirty writes.
- Forbidding P1–P3 does **not** give serializability.
- The paper defined **Snapshot Isolation (SI)** and **Cursor Stability**, and showed SI is
  incomparable with REPEATABLE READ: SI prevents phantoms in the ANSI sense but allows **write skew**.
- Adya's thesis (MIT, 1999) later gave implementation-independent definitions based on
  dependency graphs (G0, G1a–c, G2-item, G2).

### What products actually do

| DBMS | Default | READ COMMITTED | REPEATABLE READ | SERIALIZABLE |
|------|---------|----------------|-----------------|--------------|
| **PostgreSQL** | RC | statement-level snapshot | **Snapshot Isolation** (no phantoms, write skew possible; concurrent update → error 40001) | **SSI**: true serializability (Cahill 2008; Ports & Grittner 2012) |
| **MySQL InnoDB** | **RR** | statement snapshot | transaction snapshot for plain reads, but **locking reads and `UPDATE` see the latest data**; gap/next-key locks block phantoms for locking reads | RR + every plain `SELECT` becomes `SELECT … FOR SHARE` (2PL) |
| **Oracle** | RC | statement snapshot | not offered | actually **Snapshot Isolation** (write skew possible!) |
| **SQL Server** | RC (locking) | locking, or `READ_COMMITTED_SNAPSHOT` | locking (S locks held) | key-range locking (2PL); also a separate `SNAPSHOT` level |
| **SQLite** | Serializable | n/a | n/a | one writer at a time (database-level locking) |
| **CockroachDB** | Serializable | available since 23.x | n/a | SSI-like over MVCC timestamps |

Note: in PostgreSQL, `READ UNCOMMITTED` behaves exactly like `READ COMMITTED`. MVCC never shows uncommitted data.

---

## 5. Choosing the right fix

| Problem | Fix |
|---------|-----|
| Lost update on a counter | atomic `UPDATE t SET n = n + 1` (re-evaluated on the latest row version) |
| Read-modify-write in application code | `SELECT … FOR UPDATE`, or optimistic concurrency with a `version` column (`UPDATE … WHERE version = $v`) |
| Write skew / invariants across rows | `SERIALIZABLE` (+ retry loop), or materialize the conflict (`SELECT … FOR UPDATE` on a parent row), or a constraint (`EXCLUDE`, `UNIQUE`) |
| Long reports needing a consistent view | `REPEATABLE READ READ ONLY` (or `SERIALIZABLE READ ONLY DEFERRABLE` in PostgreSQL) |
| Queue consumers | `SELECT … FOR UPDATE SKIP LOCKED` |

> **Retry is mandatory** at `REPEATABLE READ` and `SERIALIZABLE` in PostgreSQL. Any transaction can
> fail with SQLSTATE `40001` (serialization_failure) or `40P01` (deadlock), and the application must re-run it.

---

## 6. Savepoints, autocommit and transaction scope

```sql
BEGIN;
  INSERT INTO audit VALUES ('start');
  SAVEPOINT before_risky;
  UPDATE accounts SET balance = balance - 100 WHERE id = 1;
  ROLLBACK TO SAVEPOINT before_risky;   -- undo only part of the transaction
COMMIT;
```

PostgreSQL implements savepoints as **subtransactions** with their own XIDs. Too many of them
(>64 per backend) overflow the per-backend subxid cache and hurt performance.

---

## 7. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/08-transactions-and-isolation.sql
```

The [lab](../../labs/08-transactions-and-isolation.sql) uses **`dblink`** to open a *second
session* from inside one script, so every interleaving is reproducible:

1. dirty read attempt (impossible in PostgreSQL even at `READ UNCOMMITTED`);
2. non-repeatable read at `READ COMMITTED` vs a stable snapshot at `REPEATABLE READ`;
3. phantom prevention at `REPEATABLE READ`;
4. the **lost update** and two fixes (atomic update, optimistic versioning);
5. `REPEATABLE READ` aborting a concurrent update with `could not serialize access`;
6. **write skew** (doctors on call) allowed by SI, and **prevented by `SERIALIZABLE`**;
7. savepoints.

For an interactive feel, open two `psql` terminals and replay the steps manually (A = terminal 1, B = terminal 2).

## 8. Exercises

1. Draw the precedence graph for `r1(A) r2(B) w2(A) r3(A) w1(B) w3(B)`. Is it serializable? In which order?
2. Show that SI prevents read skew. Why can't it prevent write skew?
3. Rewrite the doctors-on-call example so it is safe at `READ COMMITTED` using `SELECT … FOR UPDATE`.
4. A bank transfer runs at `REPEATABLE READ` in PostgreSQL and gets error `40001`. What happened, and what should the application do?

## 9. Further reading

- J. Gray, A. Reuter — **Transaction Processing: Concepts and Techniques**, Morgan Kaufmann 1992, ch. 7 *Isolation Concepts*.
- H. Berenson et al. — **A Critique of ANSI SQL Isolation Levels**, SIGMOD 1995. *(Required reading.)*
- A. Adya — **Weak Consistency: A Generalized Theory and Optimistic Implementations for Distributed Transactions**, PhD thesis, MIT 1999.
- T. Härder, A. Reuter — **Principles of Transaction-Oriented Database Recovery**, ACM Computing Surveys 15(4), 1983.
- K. P. Eswaran, J. Gray, R. Lorie, I. Traiger — **The Notions of Consistency and Predicate Locks in a Database System**, CACM 19(11), 1976.
- M. Cahill, U. Röhm, A. Fekete — **Serializable Isolation for Snapshot Databases**, SIGMOD 2008.
- D. Ports, K. Grittner — **Serializable Snapshot Isolation in PostgreSQL**, VLDB 2012.
- P. Bailis et al. — **Highly Available Transactions: Virtues and Limitations**, VLDB 2014.
- M. Kleppmann, C. Riccomini — **Designing Data-Intensive Applications**, 2nd ed., ch. *Transactions*.
- Weikum & Vossen — **Transactional Information Systems**, Morgan Kaufmann 2001.
- PostgreSQL docs — [Transaction Isolation](https://www.postgresql.org/docs/current/transaction-iso.html).
- MySQL docs — [Transaction Isolation Levels](https://dev.mysql.com/doc/refman/8.4/en/innodb-transaction-isolation-levels.html).
- Jepsen — [Consistency Models](https://jepsen.io/consistency) (an interactive map of isolation and consistency levels).
- M. Kleppmann — [Hermitage: testing transaction isolation levels](https://github.com/ept/hermitage).
