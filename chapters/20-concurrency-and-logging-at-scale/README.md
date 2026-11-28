# 20 — Concurrency Control & Logging at Scale

> **Part III: Advanced Topics.** Based on CMU 15-721 (*MVCC Protocols, GC and Indexes*, *OCC*, *Logging & Recovery*),
> Wisconsin CS 764 and MIT 6.5830.
> **Assumes:** 2PL, lock modes, deadlocks, basic T/O and OCC, the MVCC design space, SSI ([Ch. 09](../09-concurrency-control-mvcc/README.md));
> WAL, ARIES, group commit and asynchronous commit at the concept level ([Ch. 10](../10-wal-and-recovery/README.md)). Not repeated here.

## Learning goals

- Explain why textbook protocols stop scaling on many cores: the **lock manager**, **timestamp allocation**, latches and the **log**.
- Describe modern OCC and MVCC protocols: **Silo** (epochs), **TicToc** (data-driven timestamps), **Cicada**, and Hekaton-style MVCC.
- Handle **hot spots**: escrow transactions, commutative updates, split counters (Doppel), early lock release.
- Build **latch-free** and **optimistically latched** structures: CAS, the ABA problem, epoch-based reclamation, optimistic lock coupling, the Bw-tree mechanism.
- Scale **MVCC garbage collection** and **logging**: Aether, per-core logs, command logging and parallel recovery.
- Measure **group commit** and **hot-row contention** in PostgreSQL with `pgbench`.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Silo's commit protocol (OCC without a global counter)**

```mermaid
flowchart TD
    RUN(["run the transaction:<br/>record each read's TID word,<br/>buffer writes privately"]) --> LOCK["Phase 1: lock the write set<br/>in a global order (no deadlock)"]
    LOCK --> EPOCH["read the current epoch"]
    EPOCH --> VAL{"Phase 2: every read record<br/>still has the same TID and is unlocked?"}
    VAL -->|"no"| ABORT(["abort, release locks, retry"])
    VAL -->|"yes"| INST["Phase 3: install writes with a new TID<br/>(epoch + counter), release locks"]
    INST --> GC(["durable when its epoch is logged<br/>(group commit per epoch)"])
```

**2. Fighting a hot row**

```mermaid
flowchart TD
    HOT(["many transactions update one row"]) --> COMM{"are the updates commutative<br/>(+1, -1, max)?"}
    COMM -->|"yes"| SPLIT["split counter / Doppel:<br/>N sub-rows, sum on read"]
    COMM -->|"yes, with a bound<br/>(stock never below 0)"| ESC["escrow transactions"]
    COMM -->|"no"| SHORT["shorten lock hold time:<br/>touch the row last,<br/>early lock release"]
    SHORT --> BATCH["batch or queue the updates"]
```

**3. Optimistic lock coupling: readers never write shared memory**

```mermaid
flowchart TD
    R(["read node N"]) --> V1["v1 = N.version<br/>(if locked: retry)"]
    V1 --> READ["read keys / child pointer"]
    READ --> V2{"N.version == v1?"}
    V2 -->|"yes"| NEXT(["continue to the child"])
    V2 -->|"no: a writer changed N"| R
    W(["writer"]) --> WL["lock N, modify, version++, unlock"]
```

---

## 1. Where classic protocols break

*Staring into the Abyss* (Yu, Bezerra, Pavlo, Devadas, Stonebraker, VLDB 2014) simulated **1000 cores** running seven protocols
(2PL variants, T/O, MVCC, OCC, H-Store). **None scaled.** The bottlenecks:

| Bottleneck | Why |
|------------|-----|
| **Lock manager** | a shared hash table of lock queues: every lock request is a latch + cache-line transfer between cores |
| **Timestamp allocation** | one global atomic counter: ~100 M increments/s at best, contended across sockets |
| **Deadlock detection / waiting** | wait-for graphs and thread blocking costs microseconds |
| **Aborts under contention** | OCC and T/O abort and retry the same hot transactions repeatedly |
| **Logging** | one log buffer, one log mutex, one `fsync` stream (§5) |

The fix in modern engines is to **decentralize**: store lock state *in the tuple*, derive timestamps from data, use per-core structures, and batch everything.

---

## 2. Modern optimistic and multi-version protocols

- **Silo** (Tu, Zheng, Kohler, Liskov, Madden, SOSP 2013): OCC with **no global counter**. Each record has a **TID word**
  (lock bit + version). Commit locks the write set (in a global order, to avoid deadlock), validates the read set's TIDs,
  then installs the writes. Time is divided into **epochs** (~40 ms) by one thread. TIDs embed the epoch, and **group commit and
  recovery happen per epoch**. Result: ~700 K TPC-C transactions/s on 32 cores in 2013.
- **TicToc** (Yu, Pavlo, Sanchez, Devadas, SIGMOD 2016): **data-driven timestamps**. Each tuple keeps a `[wts, rts]` interval, and a
  transaction's commit timestamp is *computed* from the tuples it touched, so transactions that a classic T/O would abort can be ordered
  in the past. There is no central allocator and it has fewer aborts than Silo.
- **Cicada** (Lim, Kaminsky, Andersen, SIGMOD 2017): MVCC with loosely synchronized per-thread clocks, best-effort inlining of versions,
  and contention-aware validation.
- **Hekaton MVCC** (Larson et al., VLDB 2012, *High-Performance Concurrency Control Mechanisms for Main-Memory Databases*): versions carry
  `[begin, end)` timestamps, with optimistic validation of reads (and scans, for serializability) at commit plus **commit dependencies**
  for speculative reads of not-yet-committed versions.
- **Deterministic** systems (Calvin, Chapter 11; BOHM, Faleiro & Abadi VLDB 2015) order transactions *before* execution, eliminating
  aborts and 2PC at the price of needing read/write sets up front.

Which wins? Under low contention OCC and MVCC beat 2PL. Under high contention, waiting (2PL with good deadlock handling) or
**partitioning** wins, and optimistic protocols degrade into abort storms. The **Abyss** follow-up (Bang, May, Petrov, Binnig, DaMoN 2020)
confirmed similar conclusions on real 1568-core hardware.

---

## 3. Hot spots

A single **hot row** (a stock counter, an account balance, a sequence) serializes every transaction that touches it, regardless of protocol.

| Technique | Idea | Example |
|-----------|------|---------|
| **Escrow transactions** (O'Neil, TODS 1986) | for commutative updates with bounds, reserve *quantity*, not the row: many transactions may decrement concurrently as long as the remaining quantity is guaranteed | ticket inventory |
| **Commutative / delta updates** | log `+5` instead of a new value; merge later | counters in Doppel, CRDTs |
| **Split (sharded) counters** | spread one logical row over N physical rows; reads sum them | **Doppel** phase reconciliation (Narula et al., OSDI 2014) |
| **Early lock release / controlled lock violation** (Johnson et al., VLDB 2010; Graefe et al., VLDB 2013) | release locks once the commit record is in the log buffer, *before* the flush completes; dependent transactions commit after it | Aether, Bamboo (Guo et al., SIGMOD 2021) |
| **Batching** | combine many logical operations into one physical one | group commit, write batching |
| **Reordering** | touch the hot row **last** in a transaction to shorten lock hold time | application design |

---

## 4. Latches at scale: latch-free and optimistic

- **Compare-and-swap (CAS)** is the primitive of latch-free code. Its pitfalls are the **ABA problem**, memory ordering, and *reclaiming*
  memory that another thread may still be reading.
- **Memory reclamation**: **epoch-based reclamation** (threads announce the global epoch they read in, and memory retired in epoch *e*
  is freed when every thread has moved past *e*), hazard pointers, and RCU in the Linux kernel.
- **Bw-tree** (Levandoski, Lomet, Sengupta, ICDE 2013): a **mapping table** from logical page ID to physical pointer. Updates **prepend a delta record**
  and install it with a single CAS on the mapping entry, and delta chains are consolidated later. Wang et al. (*Building a Bw-Tree Takes More
  Than Just Buzz Words*, SIGMOD 2018) found it slower than well-engineered latch-based trees.
- **Optimistic lock coupling** (Leis, Haubenschild, Neumann, IEEE Data Eng. Bull. 2019; ART with OLC, DaMoN 2016): each node has a
  **version counter**. Readers don't write shared memory: they read the version, read the node, then re-check the version, restarting if it changed.
  Writers take the latch and bump the version. This is simpler than latch-free code and as fast, and it is used in LeanStore, Umbra and HyPer.
- **Reader-writer latches** cause cache-line ping-pong even for readers, because they increment a shared counter. That is why optimistic schemes win on many cores.
- PostgreSQL uses **spinlocks** (very short critical sections), **LWLocks** (shared/exclusive, with wait queues) and heavyweight **locks**
  (Chapter 09). Contention shows up as `LWLock` **wait events** in `pg_stat_activity`.

---

## 5. MVCC garbage collection and indexes at scale

- GC strategies (Wu et al., VLDB 2017, Chapter 09) operate at **tuple level** (background vacuum, or cooperative cleaning during scans)
  or **transaction level** (free a committed transaction's old versions once no snapshot needs them).
- **Steam** (Böttcher, Leis, Neumann, Kemper, VLDB 2019): one long-running transaction must not stop all GC. It prunes version chains so that
  only versions visible to *some* active snapshot are kept (interval-based), and cleans eagerly on the write path.
- **Index maintenance**: with physical TIDs (PostgreSQL) every version needs index entries unless HOT applies. With logical pointers (InnoDB)
  indexes are stable, but each lookup pays an extra indirection. Some systems keep **version chains newest-first** in the table and indexes on the latest version only.

---

## 6. Logging at scale

- **Aether** (Johnson, Pandis, Stoica, Athanassoulis, Ailamaki, VLDB 2010) attacks centralized logging with:
  **early lock release**; **flush pipelining** (a thread doesn't wait for its own flush, the daemon notifies it); and **consolidation arrays**
  (threads combine their log inserts so only one acquires the log mutex per group).
- **Group commit** amortizes one `fsync` over many transactions. PostgreSQL does this naturally (a backend that flushes WAL flushes
  everybody's records up to that LSN), and `commit_delay` / `commit_siblings` can wait briefly to gather more.
- **Per-core / distributed logs**: Silo writes per-worker logs and commits by **epoch**. Recovery must merge the logs. **Taurus** (Xia et al., VLDB 2020)
  tracks dependencies between parallel logs with LSN vectors.
- **Command logging** (Malviya, Weisberg, Madden, Stonebraker, ICDE 2014, *Rethinking Main Memory OLTP Recovery*): log the stored-procedure call
  and its parameters, not the bytes. It is tiny and fast to write, but recovery must **re-execute** deterministically, so it is slower to recover and needs determinism.
- **Parallel recovery**: partition redo by page so different pages replay in parallel. Aurora's storage tier applies redo per segment,
  while PostgreSQL 18 still replays WAL in a single startup process (prefetching blocks ahead with `recovery_prefetch`).

---

## 7. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/20-concurrency-and-logging-at-scale.sql
```

The [lab](../../labs/20-concurrency-and-logging-at-scale.sql) drives **`pgbench`** from SQL (`COPY … FROM PROGRAM`) and reads the
server's counters before and after each run:

1. **group commit**: commits per WAL `fsync` with 1 client vs 16 clients, and with `commit_delay`;
2. a **hot row**: 16 clients incrementing one counter vs 10 000 different rows;
3. a **split counter** (Doppel-style): the same logical counter spread over 32 rows;
4. which **wait events** exist for LWLocks and heavyweight locks (`pg_wait_events`).

## 8. Exercises

1. In Silo, why must the write set be locked in a **global order** at commit? What would happen otherwise?
2. TicToc can commit a transaction with a timestamp *earlier* than one that started before it. Why is that still serializable?
3. An item has stock 100 and 500 concurrent orders of 1 unit each. Design an escrow scheme. What does a reader of "current stock" see?
4. Why does early lock release need *commit dependencies*? Describe a crash scenario that would otherwise break atomicity.
5. Command logging makes recovery slower but logging faster. When is that trade-off acceptable?

## 9. Further reading

- X. Yu, G. Bezerra, A. Pavlo, S. Devadas, M. Stonebraker — **Staring into the Abyss: An Evaluation of Concurrency Control with One Thousand Cores**, VLDB 2014.
- T. Bang, N. May, I. Petrov, C. Binnig — **The Tale of 1000 Cores: An Evaluation of Concurrency Control on Real(ly) Large Multi-Socket Hardware**, DaMoN 2020.
- S. Tu, W. Zheng, E. Kohler, B. Liskov, S. Madden — **Speedy Transactions in Multicore In-Memory Databases** (Silo), SOSP 2013.
- X. Yu, A. Pavlo, D. Sanchez, S. Devadas — **TicToc: Time Traveling Optimistic Concurrency Control**, SIGMOD 2016.
- H. Lim, M. Kaminsky, D. Andersen — **Cicada: Dependably Fast Multi-Core In-Memory Transactions**, SIGMOD 2017.
- P.-Å. Larson et al. — **High-Performance Concurrency Control Mechanisms for Main-Memory Databases**, VLDB 2012.
- J. Faleiro, D. Abadi — **Rethinking Serializable Multiversion Concurrency Control** (BOHM), VLDB 2015.
- P. O'Neil — **The Escrow Transactional Method**, ACM TODS 11(4), 1986.
- N. Narula, C. Cutler, E. Kohler, R. Morris — **Phase Reconciliation for Contended In-Memory Transactions** (Doppel), OSDI 2014.
- Z. Guo et al. — **Releasing Locks As Early As You Can: Reducing Contention of Hotspots by Violating Two-Phase Locking** (Bamboo), SIGMOD 2021.
- R. Johnson, I. Pandis, R. Stoica, M. Athanassoulis, A. Ailamaki — **Aether: A Scalable Approach to Logging**, VLDB 2010.
- J. Levandoski, D. Lomet, S. Sengupta — **The Bw-Tree**, ICDE 2013; Z. Wang et al. — **Building a Bw-Tree Takes More Than Just Buzz Words**, SIGMOD 2018.
- V. Leis, M. Haubenschild, T. Neumann — **Optimistic Lock Coupling: A Scalable and Efficient General-Purpose Synchronization Method**, IEEE Data Eng. Bull. 42(1), 2019.
- J. Böttcher, V. Leis, T. Neumann, A. Kemper — **Scalable Garbage Collection for In-Memory MVCC Systems** (Steam), VLDB 2019.
- N. Malviya, A. Weisberg, S. Madden, M. Stonebraker — **Rethinking Main Memory OLTP Recovery**, ICDE 2014.
- Y. Xia et al. — **Taurus: Lightweight Parallel Logging for In-Memory Database Management Systems**, VLDB 2020.
- CMU 15-721 — lectures *Multi-Version Concurrency Control*, *Optimistic Concurrency Control*, *Logging & Recovery*.
