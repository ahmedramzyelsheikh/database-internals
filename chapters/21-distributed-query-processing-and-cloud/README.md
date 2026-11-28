# 21 — Distributed Query Processing & Cloud-Native Databases

> **Part III: Advanced Topics.** Based on Stanford CS 245, EPFL CS-460, CMU 15-721 (*Distributed OLAP*, *Snowflake / BigQuery / Redshift / Databricks*
> system lectures) and Berkeley CS 286.
> **Assumes:** replication, sharding schemes, 2PC, consensus and CAP ([Ch. 11](../11-distributed-databases/README.md)); exchange operators in
> one node ([Ch. 06](../06-query-execution/README.md)); columnar formats ([Ch. 14](../14-columnar-storage-and-compression/README.md)). Not repeated here.

## Learning goals

- Plan a distributed query: **fragments**, **exchanges** (shuffle, broadcast, gather), and the choice between **co-located, broadcast and repartition** joins.
- Trace the lineage **MapReduce → Spark → Dremel/BigQuery → Presto/Trino** and what each changed.
- Compare **shared-nothing, shared-disk and disaggregated storage/compute** architectures: Snowflake, Aurora, Socrates, Neon.
- Explain **lakehouse table formats** (Iceberg, Delta Lake, Hudi): snapshots, manifests, optimistic commits, time travel.
- Use **federation** (`postgres_fdw`) and see which operations push down to remote nodes.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Choosing a distributed join strategy**

```mermaid
flowchart TD
    S(["R join S on k, N nodes"]) --> CO{"both partitioned on k?"}
    CO -->|"yes"| COL["co-located join:<br/>0 bytes over the network"]
    CO -->|"no"| SM{"one side small?"}
    SM -->|"yes"| BC["broadcast the small side:<br/>(N-1) x small"]
    SM -->|"no"| ONE{"one side already<br/>partitioned on k?"}
    ONE -->|"yes"| REP1["repartition the other side only"]
    ONE -->|"no"| REP2["shuffle both sides by hash(k)"]
    REP2 --> SKEW{"hot keys?"}
    SKEW -->|"yes"| SALT["salt hot keys or split<br/>skewed partitions (Spark AQE)"]
```

**2. Snowflake: storage and compute separated**

```mermaid
flowchart TB
    CS["Cloud services<br/>metadata (FoundationDB), optimizer,<br/>transactions, security"]
    subgraph compute ["Virtual warehouses (elastic, independent)"]
        VW1["warehouse A<br/>ETL"]
        VW2["warehouse B<br/>dashboards"]
    end
    CS --> VW1
    CS --> VW2
    VW1 -->|"local SSD cache"| S3[("object storage: immutable<br/>columnar micro-partitions")]
    VW2 --> S3
    CS -.->|"min/max per micro-partition<br/>prunes files before reading"| S3
```

**3. Lakehouse commit: two writers, one winner**

```mermaid
sequenceDiagram
    participant A as Writer A
    participant CAT as Catalog pointer
    participant B as Writer B
    A->>CAT: read current = snapshot 2
    B->>CAT: read current = snapshot 2
    A->>A: write data files + manifest for snapshot 3
    B->>B: write data files + manifest
    A->>CAT: compare-and-swap 2 to 3
    CAT-->>A: OK, committed
    B->>CAT: compare-and-swap 2 to 3
    CAT-->>B: CONFLICT (current is 3)
    B->>B: re-read snapshot 3, check for conflicting files
    B->>CAT: compare-and-swap 3 to 4
    CAT-->>B: OK, committed
```

---

## 1. Executing one query on many nodes

A distributed plan is cut into **fragments** connected by **exchange** operators:

| Exchange | Moves | Used for |
|----------|-------|----------|
| **Gather** | all partitions → one node | final results, small aggregates |
| **Repartition (shuffle)** | each row → node `hash(key) mod N` | joins and GROUP BY on a non-partitioning key |
| **Broadcast** | a full copy of a (small) input → every node | joining a small dimension with a large fact table |
| **Range / merge exchange** | range partitions, order-preserving merge | distributed `ORDER BY`, sort-merge joins |

### Join strategies

For `R ⋈ S` on key `k` with `N` nodes, where `|R| ≤ |S|` in bytes:

| Strategy | Network cost | When |
|----------|--------------|------|
| **Co-located** | 0 | both tables already partitioned on `k` (choose shard keys for this!) |
| **Broadcast R** | `(N − 1) · |R|` | R is small |
| **Repartition both** | `≈ |R| + |S|` (each row moves once, with probability `(N−1)/N`) | both large and not co-partitioned |
| **Repartition one side** | `≈ |R|` | S is already partitioned on `k` |
| **Semi-join / Bloom reduction** | ship keys or a filter first (Chapter 16 §4) | selective joins over slow links |

**Skew** turns one node into the straggler. The fixes are **salting** (split a hot key across nodes, replicating the matching rows), **adaptive
re-planning** at runtime (Spark AQE splits skewed partitions and switches to broadcast after seeing the real sizes), and **work stealing**.

Aggregations are done in two phases: a **partial aggregate per node** → shuffle by group key → **final aggregate**, exactly like the single-node parallel plan in Chapter 06.

---

## 2. The big-data lineage

| System | Year | Contribution |
|--------|------|--------------|
| **MapReduce** (Dean & Ghemawat, OSDI 2004) | 2004 | map → shuffle → reduce on commodity clusters; fault tolerance by **re-executing tasks**; intermediate data on disk |
| *"MapReduce: a major step backwards"* (DeWitt & Stonebraker, 2008); Pavlo et al., SIGMOD 2009 | 2008–09 | parallel DBMSs were 3–6× faster: no schema, no indexes, no pipelining, no optimizer |
| **Dremel** (Melnik et al., VLDB 2010) | 2010 | **columnar nested data** (repetition/definition levels, the basis of Parquet), multi-level **serving trees**, interactive SQL at scale → **BigQuery** |
| **Spark** RDDs (Zaharia et al., NSDI 2012) | 2012 | in-memory datasets with **lineage** for recovery (recompute lost partitions, don't replicate) |
| **Spark SQL / Catalyst** (Armbrust et al., SIGMOD 2015) | 2015 | DataFrames + an extensible rule-based optimizer + whole-stage code generation |
| **Presto / Trino** (Sethi et al., ICDE 2019) | 2013–19 | MPP SQL engine **over any storage** (connectors), pipelined in-memory execution |
| **Photon** (Behm et al., SIGMOD 2022), **Velox** | 2022 | vectorized C++ engines replacing JVM row-at-a-time execution (Chapter 15) |

The pendulum swung back: modern "big data" systems are columnar, vectorized, cost-optimized SQL engines, which is to say parallel databases.

---

## 3. Architectures: who owns the data?

| Architecture | Idea | Examples |
|--------------|------|----------|
| **Shared-nothing** | each node owns its disks and its partitions | Teradata, Greenplum, Vertica, Redshift (classic), CockroachDB, Citus |
| **Shared-disk** | all nodes see all disks; coordinate via a lock/cache manager | Oracle RAC, IBM Db2 pureScale |
| **Disaggregated storage + compute** | stateless compute over shared cloud storage; scale each independently | **Snowflake**, BigQuery, Redshift RA3, Databricks SQL, Aurora, Neon |

### Snowflake (Dageville et al., SIGMOD 2016)

```text
 Cloud services layer: metadata (FoundationDB), optimizer, transactions, security
        │
 Virtual warehouses (elastic compute clusters, per workload), each with a local SSD cache of table files
        │
 Storage: immutable micro-partitions (columnar, 50–500 MB uncompressed) in S3 / Azure Blob / GCS
```

- **Pruning** via per-micro-partition min/max metadata (zone maps at cloud scale, Chapter 14).
- Writes create new micro-partitions, and **time travel** keeps old ones. **Zero-copy cloning** copies metadata, not data.
- Multiple warehouses read the same data without interfering; compute **suspends** when idle.

### OLTP in the cloud: "the log is the database"

- **Amazon Aurora** (Verbitski et al., SIGMOD 2017): the MySQL/PostgreSQL compute node ships **only redo log records** to a storage tier of 10 GB
  segments, replicated **6 ways across 3 AZs** with a **4/6 write and 3/6 read quorum**. Storage nodes apply redo to pages themselves, there are no
  checkpoints or page writes from the primary, and recovery is near-instant. Read replicas share the same storage.
- **Microsoft Socrates** (Antonopoulos et al., SIGMOD 2019; SQL Server *Hyperscale*): separates the **log service** (durability), **page servers**
  (each owns a range of pages and applies the log), and compute. Durability and availability are decoupled.
- **Neon** (serverless PostgreSQL): **safekeepers** run Paxos over the WAL, and **pageservers** materialize page versions on demand from WAL +
  object storage. It supports branching (copy-on-write databases) and scale-to-zero compute.
- **AlloyDB**, **PolarDB** (Alibaba), **TiDB** (TiKV Raft storage + stateless SQL nodes) are variations on the same theme.

### Object storage as the bottom layer

S3-class stores give enormous **throughput** (parallel ranged `GET`s) and durability, but **10–100 ms latency** per request and a cost per request.
Engines therefore read **large** ranges, coalesce small reads, **cache** hot data on local NVMe, and keep metadata in a fast transactional store.

---

## 4. Lakehouse table formats

A data lake is "Parquet files in a bucket". A **table format** adds a transactional table abstraction on top (Armbrust et al., *Lakehouse*, CIDR 2021):

```text
 catalog pointer ──▶ metadata.json (snapshot S3: schema, partition spec, list of manifests)
                         └── manifest list ──▶ manifests ──▶ data files (+ per-file min/max, null counts, row counts)
                                                         └──▶ delete files (position / equality deletes)
```

- **Apache Iceberg** (Netflix), **Delta Lake** (Armbrust et al., VLDB 2020; a JSON/Parquet **transaction log** `_delta_log/`), **Apache Hudi** (Uber; merge-on-read / copy-on-write).
- **Atomic commits** = an atomic swap of the current-metadata pointer (catalog compare-and-swap, or `put-if-absent` on object storage).
  Concurrent writers use **optimistic concurrency**: re-read, check for conflicting files, retry.
- **Snapshot isolation** for readers, **time travel** (`AS OF` a snapshot), **schema and partition evolution** without rewriting data, file-level
  **data skipping** from manifest statistics, and **compaction** of small files.
- Any engine (Spark, Trino, Flink, DuckDB, Snowflake, BigQuery) can read the same tables, which separates storage, format and compute.

---

## 5. Federation and push-down

A **federated** engine queries remote systems (PostgreSQL `postgres_fdw`, Trino connectors, BigQuery Omni). The optimizer must decide what to
**push down** to the remote side: filters, projections, aggregates, joins (when both tables are on the same remote), sorts and limits.
The rule of thumb is to ship the query to the data, not the data to the query. Remote cost estimates are expensive to get (`use_remote_estimate`), and
**asynchronous execution** of remote scans (PostgreSQL 14+ `async_capable`) lets shards work in parallel.

---

## 6. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/21-distributed-query-processing-and-cloud.sql
```

The [lab](../../labs/21-distributed-query-processing-and-cloud.sql) builds a **2-shard cluster inside one PostgreSQL server** (two databases + `postgres_fdw`):

1. a partitioned coordinator table whose partitions are **foreign tables on two shards**, with shard **pruning**;
2. **push-down** in `EXPLAIN VERBOSE` (`Remote SQL`): filters, aggregates, joins, and a non-pushable expression that drags every row over the wire;
3. **asynchronous** remote scans (`Async Foreign Scan`) across shards;
4. a **network-cost calculator** for co-located, broadcast and repartition joins;
5. a **mini table format** in SQL: data files with statistics, snapshots, time travel, file skipping, and an **optimistic commit** that detects a conflicting writer.

## 7. Exercises

1. Fact table 1 TB, dimension 2 GB, 50 nodes. Compute network bytes for broadcast vs repartition. At what dimension size do they cross?
2. Why does MapReduce write intermediate data to disk, and why did Spark stop doing so? What did Spark lose, and how does lineage compensate?
3. In Aurora, why is a 4/6 write quorum with a 3/6 read quorum enough to survive losing an entire AZ plus one more node for reads?
4. Two writers append to the same Iceberg table concurrently. Describe the commit protocol and when one of them must retry.
5. Which parts of `SELECT region, count(*) FROM sales WHERE ts > now() - interval '1 day' GROUP BY 1` can `postgres_fdw` push down? Why might `now()` be a problem?

## 8. Further reading

- D. DeWitt, J. Gray — **Parallel Database Systems: The Future of High Performance Database Systems**, CACM 35(6), 1992.
- J. Dean, S. Ghemawat — **MapReduce: Simplified Data Processing on Large Clusters**, OSDI 2004.
- A. Pavlo et al. — **A Comparison of Approaches to Large-Scale Data Analysis**, SIGMOD 2009.
- S. Melnik et al. — **Dremel: Interactive Analysis of Web-Scale Datasets**, VLDB 2010; **Dremel: A Decade of Interactive SQL Analysis at Web Scale**, VLDB 2020.
- M. Zaharia et al. — **Resilient Distributed Datasets**, NSDI 2012; M. Armbrust et al. — **Spark SQL**, SIGMOD 2015.
- R. Sethi et al. — **Presto: SQL on Everything**, ICDE 2019.
- B. Dageville et al. — **The Snowflake Elastic Data Warehouse**, SIGMOD 2016; M. Vuppalapati et al. — **Building an Elastic Query Engine on Disaggregated Storage**, NSDI 2020.
- N. Armenatzoglou et al. — **Amazon Redshift Re-invented**, SIGMOD 2022.
- A. Verbitski et al. — **Amazon Aurora: Design Considerations for High Throughput Cloud-Native Relational Databases**, SIGMOD 2017; **On Avoiding the Distributed Consensus for I/Os, Commits, and Membership Changes**, SIGMOD 2018.
- P. Antonopoulos et al. — **Socrates: The New SQL Server in the Cloud**, SIGMOD 2019.
- M. Armbrust et al. — **Delta Lake: High-Performance ACID Table Storage over Cloud Object Stores**, VLDB 2020; **Lakehouse: A New Generation of Open Platforms**, CIDR 2021.
- Apache Iceberg — [Table Spec](https://iceberg.apache.org/spec/).
- Neon — [Architecture overview](https://neon.com/docs/introduction/architecture-overview).
- PostgreSQL docs — [postgres_fdw](https://www.postgresql.org/docs/current/postgres-fdw.html).
- CMU 15-721 — lectures *Distributed OLAP*, and the system case studies (Snowflake, BigQuery/Dremel, Redshift, Databricks Photon, DuckDB).
