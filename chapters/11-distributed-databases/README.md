# 11 — Distributed Databases

> *"A distributed system is one in which the failure of a computer you didn't even know existed can render your own computer unusable."* (Leslie Lamport, 1987)

## Learning goals

- Compare **replication** strategies: single-leader, multi-leader, leaderless; synchronous vs asynchronous; physical vs logical.
- Explain **replication lag** anomalies and the consistency guarantees that address them.
- Design **partitioning / sharding** schemes (range, hash, directory) and handle hot spots and rebalancing.
- Explain **atomic commit** (2PC, its blocking problem) and **consensus** (Paxos, Raft).
- Place systems on the **CAP / PACELC** map and distinguish **linearizability** from **serializability**.
- Use PostgreSQL's building blocks: declarative partitioning, logical decoding, `PREPARE TRANSACTION`.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Replication topologies**

```mermaid
flowchart TB
    subgraph single ["Single-leader"]
        direction LR
        L1["leader"] -->|"WAL / log"| F1["follower"]
        L1 --> F2["follower"]
    end
    subgraph multi ["Multi-leader"]
        direction LR
        ML1["leader, region A"] <-->|"async, conflicts!"| ML2["leader, region B"]
    end
    subgraph leaderless ["Leaderless (Dynamo)"]
        direction LR
        CL["client"] -->|"write to W of N"| N1["node 1"]
        CL --> N2["node 2"]
        CL --> N3["node 3"]
    end
    subgraph consensus ["Consensus (Raft per shard)"]
        direction LR
        RL["Raft leader"] -->|"append entries"| RF1["follower"]
        RL --> RF2["follower"]
    end
    single ~~~ multi ~~~ leaderless ~~~ consensus
```

**2. Two-phase commit and its blocking window**

```mermaid
sequenceDiagram
    participant C as Coordinator
    participant P1 as Participant 1
    participant P2 as Participant 2
    C->>P1: PREPARE
    C->>P2: PREPARE
    P1-->>C: YES (prepared, locks held)
    P2-->>C: YES (prepared, locks held)
    Note over C: decision COMMIT logged
    C->>P1: COMMIT
    C->>P2: COMMIT
    P1-->>C: ACK
    P2-->>C: ACK
    Note over P1,P2: if C crashes after the votes, P1 and P2 are IN DOUBT:<br/>they cannot commit or abort alone and keep their locks
```

**3. Raft: the state of one server**

```mermaid
stateDiagram-v2
    [*] --> Follower
    Follower --> Candidate: election timeout (no heartbeat)
    Candidate --> Leader: votes from a majority
    Candidate --> Follower: sees a leader with term at least as high
    Candidate --> Candidate: split vote, new term
    Leader --> Follower: sees a higher term
    note right of Leader
        appends client commands to its log,
        commits an entry once a majority stores it
    end note
```

---

## 1. Why distribute?

**Scalability** (more data or throughput than one machine), **availability** (survive node or
datacenter failures), **latency** (data close to users). Every one of these costs coordination,
and coordination is limited by the speed of light and by partial failures.

The fallacies to unlearn (Deutsch): the network is reliable, latency is zero, bandwidth is infinite,
clocks are synchronized…

---

## 2. Replication

### Topologies

| Model | Writes go to | Conflicts | Examples |
|-------|--------------|-----------|----------|
| **Single-leader** (primary/replica) | one leader | none (one writer) | PostgreSQL streaming replication, MySQL replication, MongoDB replica sets |
| **Multi-leader** | any of several leaders (e.g., one per region) | **yes**: LWW, CRDTs, custom merge | BDR / pgEdge, MySQL Group Replication (multi-primary), CouchDB |
| **Leaderless** | any replica; quorum `W + R > N` | yes: read repair, anti-entropy (Merkle trees), hinted handoff | Dynamo, Cassandra, Riak, ScyllaDB |
| **Consensus-based** | the Raft/Paxos leader of each range/shard | none (log order) | Spanner, CockroachDB, TiDB, YugabyteDB, etcd |

### Synchronous vs asynchronous

- **Synchronous**: commit waits for replica acknowledgment. No data loss on failover, but higher latency and availability depends on the replica.
  PostgreSQL: `synchronous_standby_names = 'ANY 1 (s1, s2)'` with `synchronous_commit = on | remote_write | remote_apply`.
- **Asynchronous**: fast, but a failover can **lose** recently committed transactions.
- **Semi-synchronous** (MySQL) / quorum commit: wait for *k* of *n*.

### What is shipped?

| Method | Content | Example |
|--------|---------|---------|
| **Statement-based** | the SQL text | old MySQL SBR (`now()`, `rand()` break it) |
| **Physical / WAL shipping** | the redo log (Chapter 10) | PostgreSQL streaming replication, Oracle Data Guard (physical), Aurora |
| **Logical (row-based)** | decoded row changes | PostgreSQL logical replication (`PUBLICATION` / `SUBSCRIPTION`), MySQL binlog ROW format, Debezium CDC |

### Replication-lag anomalies and their fixes

| Anomaly | Fix |
|---------|-----|
| User doesn't see their own write | **read-your-writes**: read from the leader, or wait for replica LSN ≥ write LSN |
| Time goes backwards across reads | **monotonic reads**: stick a user to one replica |
| Effect seen before cause | **consistent prefix reads** |

---

## 3. Partitioning (sharding)

| Scheme | How | Pros | Cons |
|--------|-----|------|------|
| **Range** | contiguous key ranges per shard | range scans, natural for time | hot spots (monotonic keys); needs splitting |
| **Hash** | `hash(key) mod N` or **consistent hashing** (Karger 1997) / virtual nodes | even load | range queries hit all shards |
| **Directory / lookup** | a service maps keys → shards | flexible | extra hop, a component that must be highly available |
| **Geo / tenant** | by region or customer | locality, isolation | uneven sizes |

- **Rebalancing**: fixed number of partitions (many more than nodes, as in Riak, Elasticsearch, Citus shards), dynamic splitting (HBase, Spanner, CockroachDB ranges ~512 MB), never `hash mod N` with changing N.
- **Secondary indexes**: *local* (document-partitioned: write one shard, read **scatter/gather**) vs *global* (term-partitioned: read one shard, write several, usually async).
- **Distributed query processing**: push filters and partial aggregates down to shards; for joins, *co-locate* tables on the join key or **broadcast/repartition** (the exchange operator of Chapter 06).

In PostgreSQL, **declarative partitioning** (range/list/hash) gives single-node partitioning with
**partition pruning**. **Citus** and `postgres_fdw` extend the same idea across nodes.

---

## 4. Distributed transactions and atomic commit

### Two-Phase Commit (2PC) (Gray, 1978)

```text
 Coordinator                     Participants
     │── PREPARE ───────────────▶  write prepare record, hold locks, vote
     │◀─ YES / NO ───────────────
     │   log decision (COMMIT if all YES)
     │── COMMIT / ABORT ────────▶  apply, release locks
     │◀─ ACK ────────────────────
```

- After voting YES, a participant is **in doubt**: it can neither commit nor abort on its own. If the
  coordinator crashes, participants **block** while holding locks. That is the fundamental weakness of 2PC.
- **3PC** avoids blocking only under synchrony assumptions. Real systems instead make the coordinator
  **fault-tolerant via consensus** (Spanner: Paxos groups as 2PC participants; CockroachDB: *parallel commits*).
- PostgreSQL exposes the participant side: `PREPARE TRANSACTION 'gid'` / `COMMIT PREPARED 'gid'`
  (used by XA transaction managers, `postgres_fdw` and sharding layers). A forgotten prepared transaction
  holds locks and **pins the xmin horizon** (Chapter 09). Monitor `pg_prepared_xacts`.

### Concurrency control across nodes

- **Global timestamps**: Spanner's **TrueTime** (GPS + atomic clocks, bounded uncertainty ε, *commit wait*),
  **Hybrid Logical Clocks** (CockroachDB, YugabyteDB), a **timestamp oracle** (Percolator, TiDB).
- **Deterministic databases**: Calvin (Thomson et al., SIGMOD 2012) orders transactions before execution, so no 2PC is needed.

---

## 5. Consensus

**Consensus** lets nodes agree on a value (or a log of values) despite crashes. It is equivalent to
atomic broadcast and to a replicated **state machine** (Schneider, 1990).

- **FLP impossibility** (Fischer, Lynch, Paterson, 1985): no deterministic consensus algorithm guarantees
  termination in an asynchronous system with even one crash. Practical algorithms stay **safe always**
  and are **live** when the network is stable enough (timeouts).
- **Paxos** (Lamport, *The Part-Time Parliament*, 1998; *Paxos Made Simple*, 2001): proposers, acceptors, learners; **Multi-Paxos** for a log.
- **Raft** (Ongaro & Ousterhout, USENIX ATC 2014): designed for understandability. It has **leader election**
  (terms, randomized timeouts), **log replication** (append entries, commit when a majority stores them),
  and **safety** (only candidates with up-to-date logs can win). Used by etcd, Consul, CockroachDB, TiKV,
  YugabyteDB, MongoDB (a Raft-like protocol) and Kafka's KRaft.
- Majorities of `2f + 1` nodes tolerate `f` failures. Any two majorities intersect, and that intersection is what provides safety.

---

## 6. Consistency models & CAP

- **Linearizability**: every operation appears to take effect atomically at a single point between its
  invocation and response, consistent with real time (Herlihy & Wing, 1990). It is a property of *single objects*.
- **Serializability**: transactions appear in *some* serial order (Chapter 08). It is a property of *multi-object transactions*.
- **Strict serializability** = both (Spanner's *external consistency*).
- Weaker: sequential, causal, read-your-writes, eventual consistency.

**CAP** (Brewer 2000; Gilbert & Lynch 2002): during a network **P**artition, a system must choose between
**C**onsistency (linearizability) and **A**vailability. **PACELC** (Abadi, 2012) adds that
**E**lse, without partitions, it trades **L**atency against **C**onsistency.

| System | Partition (P): A or C | Else (E): L or C |
|--------|-----------------------|------------------|
| Dynamo / Cassandra (default) | A | L |
| MongoDB (majority writes) | C | C |
| Spanner, CockroachDB | C | C |
| PostgreSQL async replica reads | A (stale reads) | L |

---

## 7. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/11-distributed-databases.sql
```

The [lab](../../labs/11-distributed-databases.sql) uses single-node PostgreSQL features that are the
building blocks of distributed systems:

1. **range** and **hash** partitioning, partition **pruning**, and **partition-wise aggregation**;
2. a **consistent-hashing** ring in SQL, with key movement compared against `mod N` when a node is added;
3. **logical decoding**: create a replication slot and read the change stream (the basis of logical replication and CDC);
4. **two-phase commit**: `PREPARE TRANSACTION`, an in-doubt transaction holding locks, `COMMIT PREPARED`;
5. a **quorum** calculator for `N`, `W`, `R`.

For real streaming replication, start a primary and a replica with Docker
(see the [PostgreSQL docs on warm standby](https://www.postgresql.org/docs/current/warm-standby.html))
and watch `pg_stat_replication` (`sent_lsn`, `replay_lsn`, `replay_lag`).

## 8. Exercises

1. With `N = 5`, which `(W, R)` pairs give strongly consistent quorum reads? Which tolerates the most write failures?
2. Why is `hash(key) mod N` a poor choice when nodes are added? Verify with the lab's ring.
3. In 2PC, a participant voted YES and the coordinator disappeared. List what it can and cannot do. How does Spanner avoid this?
4. Explain why a Raft leader must not acknowledge a write until a *majority* has stored it.
5. Is a single-node PostgreSQL at `SERIALIZABLE` linearizable? What about reads from an async replica?

## 9. Further reading

- M. Kleppmann, C. Riccomini — **Designing Data-Intensive Applications**, 2nd ed. (O'Reilly 2026), chapters *Replication*, *Sharding*, *Transactions*, *The Trouble with Distributed Systems*, *Consistency and Consensus*.
- A. Petrov — **Database Internals**, Part II: Ch. 8–14 (failure detection, leader election, replication, anti-entropy, distributed transactions, consensus).
- G. DeCandia et al. — **Dynamo: Amazon's Highly Available Key-value Store**, SOSP 2007.
- F. Chang et al. — **Bigtable**, OSDI 2006.
- J. Corbett et al. — **Spanner: Google's Globally-Distributed Database**, OSDI 2012.
- D. Ongaro, J. Ousterhout — **In Search of an Understandable Consensus Algorithm** (Raft), USENIX ATC 2014.
- L. Lamport — **Paxos Made Simple**, ACM SIGACT News, 2001.
- M. Fischer, N. Lynch, M. Paterson — **Impossibility of Distributed Consensus with One Faulty Process**, JACM 1985.
- S. Gilbert, N. Lynch — **Brewer's Conjecture and the Feasibility of Consistent, Available, Partition-Tolerant Web Services**, SIGACT News 2002.
- D. Abadi — **Consistency Tradeoffs in Modern Distributed Database System Design** (PACELC), IEEE Computer 2012.
- M. Herlihy, J. Wing — **Linearizability: A Correctness Condition for Concurrent Objects**, ACM TOPLAS 1990.
- A. Thomson et al. — **Calvin: Fast Distributed Transactions for Partitioned Database Systems**, SIGMOD 2012.
- R. Taft et al. — **CockroachDB: The Resilient Geo-Distributed SQL Database**, SIGMOD 2020.
- D. Karger et al. — **Consistent Hashing and Random Trees**, STOC 1997.
- Jepsen analyses — [jepsen.io/analyses](https://jepsen.io/analyses) (how real databases behave under partitions).
- PostgreSQL docs — [Table Partitioning](https://www.postgresql.org/docs/current/ddl-partitioning.html), [Logical Decoding](https://www.postgresql.org/docs/current/logicaldecoding.html), [PREPARE TRANSACTION](https://www.postgresql.org/docs/current/sql-prepare-transaction.html), [High Availability](https://www.postgresql.org/docs/current/high-availability.html).
- MIT 6.5840 *Distributed Systems* (Robert Morris), with labs implementing Raft.
