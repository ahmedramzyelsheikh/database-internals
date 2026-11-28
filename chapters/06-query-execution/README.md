# 06 — Query Execution

## Learning goals

- Explain the three processing models: **iterator (Volcano)**, **materialization**, **vectorized** — and **query compilation**.
- Know the algorithms behind each plan node: scans, **external merge sort**, **hash aggregation**,
  **nested-loop / sort-merge / hash joins**, and their I/O costs.
- Read `EXPLAIN ANALYZE` output fluently and spot spills, misestimates and wasted work.
- Understand intra-query **parallelism** (exchange operators, parallel workers).

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. The iterator (Volcano) model: rows are pulled from the top**

```mermaid
sequenceDiagram
    participant LIM as Limit 10
    participant SRT as Sort
    participant HJ as Hash Join
    participant HS as Hash (build)
    participant S1 as Seq Scan customers
    participant S2 as Seq Scan orders
    LIM->>SRT: next()
    SRT->>HJ: next() repeatedly (pipeline breaker: must read ALL)
    HJ->>HS: build first
    HS->>S1: next() until exhausted
    S1-->>HS: customer rows
    loop for every probe row
        HJ->>S2: next()
        S2-->>HJ: order row
        HJ-->>SRT: joined row if it matches
    end
    SRT-->>LIM: smallest row
    LIM-->>LIM: stop after 10 rows
```

**2. Hash join, including the spill to disk**

```mermaid
flowchart TD
    B["Build: scan the SMALLER input<br/>insert into hash table on join key"] --> FIT{"fits in work_mem?"}
    FIT -->|"yes"| P["Probe: scan the larger input,<br/>look each row up"] --> OUT(["joined rows"])
    FIT -->|"no"| PART["Grace / hybrid: partition BOTH inputs<br/>by hash into N batches on disk"]
    PART --> LOOP["for each batch i:<br/>build batch i of R, probe with batch i of S"] --> OUT
    RUN["estimate was wrong at runtime"] -.->|"Batches: 8 (originally 1)"| PART
```

**3. Choosing a join algorithm**

```mermaid
flowchart TD
    S(["R join S"]) --> EQJ{"equality predicate?"}
    EQJ -->|"no: less-than, LIKE, ..."| NL["(block) nested loop"]
    EQJ -->|"yes"| SMALL{"outer side tiny and<br/>index on inner key?"}
    SMALL -->|"yes"| INL["index nested loop<br/>(+ Memoize if keys repeat)"]
    SMALL -->|"no"| SORTED{"inputs already sorted<br/>or output must be sorted?"}
    SORTED -->|"yes"| MJ["sort-merge join"]
    SORTED -->|"no"| HJ["hash join<br/>build on the smaller side"]
```

---

## 1. Processing models

### Iterator / Volcano model (Graefe, 1994)

Every operator implements `open()`, `next()`, `close()`. The root calls `next()` on its child,
which calls `next()` on its children, … one tuple at a time is **pulled** up the tree.

```text
            Limit            next() ──┐
              │                       ▼
            Sort      (pipeline breaker: must consume all input first)
              │
          Hash Join ────────────────────┐
           │      │ (build side: pipeline breaker)
     Seq Scan    Hash
     orders       │
              Seq Scan customers
```

- ✅ simple, composable, naturally pipelined, low memory, `LIMIT` stops early.
- ❌ a virtual function call *per tuple per operator*; poor instruction-cache and branch-prediction behavior.
- Used by **PostgreSQL**, MySQL, SQLite (its VDBE bytecode is a variation), Oracle, SQL Server (row mode).

### Materialization model

Each operator processes **all** its input and emits its whole output at once. Great for OLTP
with small intermediate results (VoltDB, early MonetDB), terrible for big ones.

### Vectorized / batch model (MonetDB/X100 → VectorWise, 2005)

`next()` returns a **batch (vector)** of ~1 000 values per column. Tight loops over arrays →
SIMD, fewer function calls, better caches. Used by **DuckDB**, ClickHouse, Snowflake,
SQL Server *batch mode*, Databricks Photon, Velox.

### Query compilation (HyPer, Neumann 2011)

Generate machine code (LLVM) for each **pipeline**, fusing operators so tuples stay in CPU
registers: *data-centric, push-based* execution. Used by HyPer/Umbra, Spark's whole-stage
codegen, and partially **PostgreSQL JIT** (`jit = on` compiles expressions and tuple
deforming with LLVM for expensive queries).

| Model | Calls per tuple | Best for |
|-------|-----------------|----------|
| Iterator | many | OLTP, general purpose |
| Vectorized | amortized over vector | OLAP |
| Compiled | ~0 (fused loops) | OLAP, CPU-bound |

**Pull vs push**: Volcano pulls from the top; compiled and many vectorized engines (DuckDB
since 0.3) push from the scans upward, which makes pipelining and parallelism easier to control.

---

## 2. Access paths

| Node (PostgreSQL) | What it does | Good when |
|-------------------|--------------|-----------|
| `Seq Scan` | read every page in order (synchronized scans share I/O; PG18 uses AIO read-ahead) | large fraction of rows |
| `Index Scan` | traverse B-tree, fetch each heap tuple (random I/O) | very selective, or need order |
| `Index Only Scan` | answer from the index; heap only if the VM bit is clear | covering index, vacuumed table |
| `Bitmap Index Scan` + `Bitmap Heap Scan` | collect TIDs into a bitmap, sort by page, read each page once; can `BitmapAnd/Or` several indexes | medium selectivity |
| `TID Scan` / `TID Range Scan` | fetch by `ctid` | internal tools |

---

## 3. Sorting: external merge sort

When the data doesn't fit in memory (`work_mem`):

1. **Run generation** — read `M` pages, sort in memory (quicksort, or *replacement selection*
   to make runs ~2M long), write a sorted **run**.
2. **Merge** — merge `M − 1` runs at a time (k-way merge with a heap) until one run remains.

I/O cost with `N` pages and `M` buffers: `2N × (1 + ⌈log_{M−1}⌈N/M⌉⌉)`.
PostgreSQL shows this as `Sort Method: external merge  Disk: 52000kB`; in memory it shows
`quicksort` or, with `LIMIT`, `top-N heapsort`. PostgreSQL 13 added **incremental sort**
(input already sorted on a prefix of the keys).

---

## 4. Aggregation

- **Sort-based** (`GroupAggregate`): sort by group key, then one pass.
- **Hash-based** (`HashAggregate`): hash table keyed by group; since PG13 it **spills** to
  disk partitions when it exceeds `work_mem × hash_mem_multiplier` (`Batches: 5  Disk Usage: …`).
- **Partial / parallel aggregation**: each worker aggregates locally, a `Finalize Aggregate`
  combines partial states (works for `sum`, `count`, `avg`, … not for ordered-set aggregates).

---

## 5. Join algorithms

Let `R` (outer) have `M` pages and `m` tuples, `S` (inner) `N` pages and `n` tuples, `B` buffers.

| Algorithm | Cost (I/O) | Needs | Notes |
|-----------|------------|-------|-------|
| **Simple nested loop** | `M + m·N` | nothing | only for tiny inputs |
| **Block nested loop** | `M + ⌈M/(B−2)⌉·N` | nothing | works for any predicate (`<`, `LIKE`, …) |
| **Index nested loop** | `M + m·C` (C = index probe cost) | index on inner join key | best for small outer + selective index (OLTP joins) |
| **Sort-merge join** | `sort(R) + sort(S) + (M + N)` | equi-join (or range) | free if inputs are already sorted; output is sorted |
| **Hash join** | `3(M + N)` (Grace) or `M + N` (in-memory) | equi-join | build hash table on the smaller side, probe with the other |

### Hash join phases

1. **Build**: scan the smaller input, insert into an in-memory hash table on the join key.
2. **Probe**: scan the larger input, look up each tuple.
3. If the build side exceeds memory → **Grace / hybrid hash join**: partition both inputs by
   hash into `k` batches on disk, join batch by batch (`Batches: 8` in `EXPLAIN`).
   PostgreSQL also supports **parallel hash join** with a shared hash table (PG11).

**Bloom-filter / semi-join reduction** and **adaptive joins** (SQL Server) choose or
refine strategies at runtime.

---

## 6. Parallel execution

- **Inter-query**: different queries on different cores (every DBMS).
- **Intra-query, intra-operator** (horizontal): many workers run the same operator on different
  partitions — `Parallel Seq Scan` hands out blocks to workers.
- **Exchange operator** (Graefe, 1990): `Gather` / `Gather Merge` (PostgreSQL), *Repartition*
  and *Broadcast* exchanges in distributed engines.
- PostgreSQL knobs: `max_parallel_workers_per_gather`, `parallel_setup_cost`,
  `parallel_tuple_cost`, `min_parallel_table_scan_size`.

---

## 7. Reading `EXPLAIN ANALYZE`

```text
Hash Join  (cost=270.00..2445.00 rows=10000 width=40) (actual time=4.1..38.2 rows=9876 loops=1)
  Hash Cond: (o.customer_id = c.id)
  Buffers: shared hit=1543 read=210
  ->  Seq Scan on orders o  (cost=0.00..1834.00 rows=100000 width=16) (actual ... rows=100000 loops=1)
  ->  Hash  (cost=145.00..145.00 rows=10000 width=28) (actual ... rows=10000 loops=1)
        Buckets: 16384  Batches: 1  Memory Usage: 712kB
        ->  Seq Scan on customers c ...
```

Checklist:

1. **Estimated `rows` vs actual `rows`** — off by 10× or more → statistics problem (Chapter 07).
2. **`loops`** — the inner side of a nested loop runs `loops` times; multiply!
3. **`Buffers: read`** — physical reads (cache misses).
4. **Spills** — `external merge Disk:`, `Batches: >1`, `Disk Usage:`.
5. **`Rows Removed by Filter`** — wasted work; maybe an index or a better predicate.
6. **Time** is inclusive of children; the expensive node is where time *jumps*.

Tools: [explain.depesz.com](https://explain.depesz.com/), [explain.dalibo.com](https://explain.dalibo.com/).

---

## 8. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/06-query-execution.sql
```

The [lab](../../labs/06-query-execution.sql) will:

1. compare `Seq Scan`, `Index Scan`, `Bitmap Heap Scan` as selectivity grows;
2. force each **join algorithm** with `enable_*` settings and compare their costs and times;
3. make a sort **spill to disk** by lowering `work_mem`, then fix it;
4. make a **hash aggregate** and a **hash join** use multiple batches;
5. watch a **parallel** plan with `Gather` and partial aggregates;
6. observe **pipelining**: `LIMIT` stopping a scan early.

## 9. Exercises

1. `R` = 1 000 pages, `S` = 500 pages, `B` = 52 buffers. Compute block nested loop, sort-merge
   (assume 2 passes per sort) and Grace hash join costs. Which wins?
2. Why is `Sort` a *pipeline breaker* but `Merge Join` is not?
3. Why is the hash table built on the **smaller** input? What happens if the optimizer guesses wrong?
4. Rewrite `SELECT … WHERE x IN (SELECT …)` as a join. What are a *semi-join* and an *anti-join*,
   and which PostgreSQL nodes implement them?

## 10. Further reading

- G. Graefe — **Query Evaluation Techniques for Large Databases**, *ACM Computing Surveys* 25(2), 1993.
- G. Graefe — **Volcano — An Extensible and Parallel Query Evaluation System**, IEEE TKDE 6(1), 1994.
- P. Boncz, M. Zukowski, N. Nes — **MonetDB/X100: Hyper-Pipelining Query Execution**, CIDR 2005.
- T. Neumann — **Efficiently Compiling Efficient Query Plans for Modern Hardware**, VLDB 2011.
- T. Kersten et al. — **Everything You Always Wanted to Know About Compiled and Vectorized Queries But Were Afraid to Ask**, VLDB 2018.
- V. Leis et al. — **Morsel-Driven Parallelism**, SIGMOD 2014.
- D. DeWitt et al. — **Implementation Techniques for Main Memory Database Systems**, SIGMOD 1984 (hash joins).
- Silberschatz et al. — **Database System Concepts**, 7th ed., ch. *Query Processing*.
- Ramakrishnan & Gehrke — **Database Management Systems**, 3rd ed., ch. 12–14 (*Evaluating Relational Operators*).
- PostgreSQL docs — [Using EXPLAIN](https://www.postgresql.org/docs/current/using-explain.html), [Parallel Query](https://www.postgresql.org/docs/current/parallel-query.html).
- CMU 15-445 — Lectures *Sorting & Aggregations*, *Joins*, *Query Execution I/II*.
