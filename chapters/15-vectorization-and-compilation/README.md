# 15 — Vectorized Execution, Query Compilation & Parallel Scheduling

> **Part III: Advanced Topics.** Based on CMU 15-721 (*Vectorization*, *Query Compilation*, *Scheduling*),
> TUM *moderndbs* (*Code Generation*, *Parallelism*) and Harvard CS 265.
> **Assumes:** the iterator / materialization / vectorized / compiled models and the basic parallel nodes
> ([Ch. 06 §1 and §6](../06-query-execution/README.md)). This chapter explains *why* they perform as they do and *how* they are built.

## Learning goals

- Reason about query performance in **CPU terms**: instructions per tuple, branch mispredictions, cache misses, IPC.
- Implement vectorized primitives with **selection vectors**, **branch-free** code and **SIMD**.
- Explain HyPer's **produce/consume** code generation, pipelines, and the compile-latency problem (**adaptive execution**).
- Compare vectorization and compilation using the Kersten et al. (2018) results.
- Explain **morsel-driven parallelism**, NUMA awareness and work stealing.
- Measure PostgreSQL's **JIT** and expression interpreter on real queries.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Three ways to run the same filter + sum**

```mermaid
flowchart TB
    subgraph volcano ["Volcano: one tuple per call"]
        direction LR
        V1["Agg.next()"] --> V2["Filter.next()"] --> V3["Scan.next()"]
        VN["virtual call per tuple per operator<br/>low IPC"]
    end
    subgraph vector ["Vectorized: ~1000 values per call"]
        direction LR
        X1["Agg(vector)"] --> X2["Filter(vector)<br/>returns a selection vector"] --> X3["Scan(vector)"]
        XN["tight loops, SIMD,<br/>call cost amortized"]
    end
    subgraph compiled ["Compiled: one fused loop"]
        direction LR
        C1["for each tuple:<br/>if amount gt 10: sum += amount"]
        CN["values stay in registers,<br/>no calls at all"]
    end
    volcano ~~~ vector ~~~ compiled
```

**2. Pipelines and pipeline breakers**

```mermaid
flowchart BT
    SC["scan customers"] --> F["filter country = EG"] --> BUILD["hash build"]:::breaker
    SO["scan orders"] --> PROBE["hash probe"]
    BUILD -.->|"hash table"| PROBE
    PROBE --> AGG["group by + sum"]:::breaker
    AGG --> OUT(["result"])
    P1["pipeline 1"] -.- SC
    P2["pipeline 2"] -.- SO
    classDef breaker fill:#fff3e0,stroke:#e65100
```

**3. Morsel-driven scheduling**

```mermaid
sequenceDiagram
    participant D as Dispatcher
    participant W1 as Worker 1 (NUMA node 0)
    participant W2 as Worker 2 (NUMA node 1)
    W1->>D: give me work
    D-->>W1: morsel 1 (10k tuples, local to node 0)
    W2->>D: give me work
    D-->>W2: morsel 2 (local to node 1)
    W1->>D: done, next?
    D-->>W1: morsel 3
    Note over W2: slow morsel (skew)
    W1->>D: done, next?
    D-->>W1: morsel 4 (stolen from node 1)
    Note over D,W2: no fixed partitioning: fast workers simply take more morsels
```

---

## 1. The CPU is the bottleneck now

Once data is in memory (Chapter 03), the cost of a query is dominated by what the CPU does per tuple:

| Event | Approximate cost |
|-------|------------------|
| simple ALU instruction | ¼–1 cycle (4–6 instructions/cycle on modern cores) |
| L1 / L2 / L3 hit | ~4 / ~14 / ~40 cycles |
| DRAM access (cache miss) | ~200–300 cycles (~80–100 ns) |
| **branch misprediction** | ~15–20 cycles (the pipeline is flushed) |
| virtual function call (Volcano `next()`) | a few cycles + lost inlining + i-cache pressure |

The MonetDB/X100 paper (CIDR 2005) measured a classic iterator engine on TPC-H Q1 at well under one instruction per cycle,
with most time spent in *interpretation*: function calls, type dispatch and tuple copying. Two cures emerged:
**amortize** the interpretation over many tuples (vectorization) or **eliminate** it (compilation).

---

## 2. Vectorized execution in practice

Operators exchange **vectors** of ~1 000–2 000 values per column (sized to stay in L1/L2) plus a **selection vector**
listing the qualifying positions:

```c
// primitive: select positions where col[i] < k          (branching version)
for (i = 0; i < n; i++)
    if (col[i] < k) sel[m++] = i;               // unpredictable at 50 % selectivity -> mispredicts

// branch-free ("predicated") version: always write, advance conditionally
for (i = 0; i < n; i++) {
    sel[m] = i;
    m += (col[i] < k);                            // no branch: cost independent of selectivity
}
```

- **Branching vs branch-free** (Ross, *Selection Conditions in Main Memory*, TODS 2004): branching wins at very low or very high
  selectivity, branch-free wins in the middle. Engines (VectorWise, DuckDB) can **switch adaptively** per vector.
- **SIMD** (SSE/AVX2/AVX-512, NEON): compare 8–16 values per instruction; *compress-store* builds selection vectors directly.
  Polychroniou, Raghavan, Ross (SIGMOD 2015) vectorize selections, hash probes, partitioning and sorting with SIMD.
- Primitives are **type-specialized** and pre-compiled (`sel_lt_int32_col_val`, `add_double_col_col` …); the interpreter picks one per vector, not per value.
- **Selection vectors vs bitmaps**: selection vectors are compact and cheap to iterate when few values qualify; bitmaps have a fixed size and combine cheaply (`AND`/`OR`) when many do.
- Used by VectorWise/Actian, **DuckDB**, ClickHouse, Velox (Meta), DataFusion, Photon (Databricks), SQL Server batch mode.

---

## 3. Query compilation

### Produce / consume (Neumann, VLDB 2011)

The plan is cut into **pipelines**: maximal chains of operators that pass tuples without materializing them, ending at a
**pipeline breaker** (hash-table build, sort, aggregation, final output). Each pipeline becomes **one tight loop** in which a tuple
stays in **CPU registers** from scan to breaker:

```text
SELECT sum(o.amount) FROM orders o JOIN customers c ON o.cid = c.id WHERE c.country = 'EG'

pipeline 1:  for c in customers: if c.country = 'EG': ht.insert(c.id)          ← build side
pipeline 2:  for o in orders: if ht.contains(o.cid): sum += o.amount          ← probe + aggregate fused
```

Code generation walks the plan: `produce()` asks children to generate their loops, and `consume(tuple)` is called by a child to
emit code that processes one tuple inside the child's loop. The result is LLVM IR compiled to machine code.

### The latency problem and adaptive execution

LLVM optimization of a large query can take **hundreds of milliseconds**, longer than the query itself.

- **Adaptive execution** (Kohn, Leis, Neumann, ICDE 2018): start by *interpreting* the generated code (fast bytecode VM), compile
  hot pipelines in the background (unoptimized, then optimized), and switch morsel by morsel.
- **Umbra** generates its own IR with a custom fast backend (*Flying Start*) and uses LLVM only for long-running queries.
- **Spark** *whole-stage code generation* produces Java bytecode for the JIT. **PostgreSQL** compiles only *expressions and tuple deforming*
  with LLVM, and only when the plan's cost exceeds `jit_above_cost` (100 000 by default).

### Compilation vs vectorization (Kersten et al., VLDB 2018)

Using two engines identical except for the execution model (*Typer* compiled vs *Tectorwise* vectorized):

| Workload character | Winner | Why |
|--------------------|--------|-----|
| computation-heavy (arithmetic, aggregation) | **compiled** | fewer instructions; values stay in registers |
| memory-stall-heavy (large hash joins) | **vectorized** | independent loads in a tight loop overlap cache misses (memory-level parallelism) |
| SIMD-friendly filters | vectorized (with SIMD) | — |
| overall | close (within ~2×) | both crush Volcano by 10–100× |

Hybrids exist: **relaxed operator fusion** (Menon, Pavlo, Mowry, VLDB 2017) inserts small vector buffers into compiled pipelines to enable prefetching and SIMD.

---

## 4. Parallel scheduling

### Exchange operators vs morsels

Volcano-style parallelism (Chapter 06) fixes the degree of parallelism **at planning time** and splits work statically.
That suffers from skew, from not adapting to load, and from ignoring NUMA.

**Morsel-driven parallelism** (Leis, Boncz, Kemper, Neumann, SIGMOD 2014):

- Input is split into small **morsels** (~10 000–100 000 tuples).
- A fixed pool of worker threads (one per core) repeatedly asks a **dispatcher** for the next morsel of the current pipeline.
- Morsels are taken preferably from the worker's **local NUMA node**; idle workers **steal** remote work.
- The degree of parallelism changes **elastically** while a query runs, and multiple queries share the pool by priority.

Used by HyPer, Umbra and DuckDB (pipeline tasks), and in spirit by Velox and Photon.

### Inside PostgreSQL

PostgreSQL uses processes, not threads. A `Gather` node launches up to `max_parallel_workers_per_gather` **background workers**
for the whole query. Work inside a `Parallel Seq Scan` *is* handed out dynamically, in **chunks of blocks** (PG14+), which is morsel-like
within that scope. But the worker count is fixed when the query starts, and there is no NUMA awareness.

---

## 5. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/15-vectorization-and-compilation.sql
```

The [lab](../../labs/15-vectorization-and-compilation.sql) uses a helper that runs `EXPLAIN (ANALYZE, FORMAT JSON)` and
returns the execution time, so experiments print side by side:

1. the **cost of interpretation**: ns/tuple as the number of operators in an expression grows;
2. **JIT on vs off** for an expression-heavy aggregation, with the JIT phase timings (generation, inlining, optimization, emission);
3. JIT **compile latency** making a short query *slower*, which is why PostgreSQL uses cost thresholds;
4. **tuple deforming**: reading column 1 vs column 60 of a wide row, with and without JIT deforming;
5. **branch prediction**: the same filter on sorted vs shuffled data;
6. **parallel scaling** with 0, 1, 2 and 4 workers, and how blocks are distributed among workers.

## 6. Exercises

1. Write the branch-free version of `sel[m] = i if a[i] < x AND b[i] > y`. When is it slower than the branching one?
2. Draw the pipelines of `SELECT c.name, count(*) FROM c JOIN o ON … GROUP BY c.name ORDER BY 2`. How many pipeline breakers?
3. Why are hash-join probes friendlier to vectorized engines than to compiled ones? (Think memory-level parallelism.)
4. A query runs in 3 ms; LLVM compilation takes 40 ms. Design a policy that never loses more than 10 % compared to interpretation.
5. Explain why static exchange-based parallelism suffers from skew, and how morsels fix it.

## 7. Further reading

- P. Boncz, M. Zukowski, N. Nes — **MonetDB/X100: Hyper-Pipelining Query Execution**, CIDR 2005.
- K. Ross — **Selection Conditions in Main Memory**, ACM TODS 29(1), 2004.
- O. Polychroniou, A. Raghavan, K. Ross — **Rethinking SIMD Vectorization for In-Memory Databases**, SIGMOD 2015.
- T. Neumann — **Efficiently Compiling Efficient Query Plans for Modern Hardware**, VLDB 2011.
- A. Kohn, V. Leis, T. Neumann — **Adaptive Execution of Compiled Queries**, ICDE 2018.
- T. Kersten et al. — **Everything You Always Wanted to Know About Compiled and Vectorized Queries But Were Afraid to Ask**, VLDB 2018.
- P. Menon, A. Pavlo, T. Mowry — **Relaxed Operator Fusion for In-Memory Databases**, VLDB 2017.
- V. Leis, P. Boncz, A. Kemper, T. Neumann — **Morsel-Driven Parallelism**, SIGMOD 2014.
- T. Neumann, M. Freitag — **Umbra: A Disk-Based System with In-Memory Performance**, CIDR 2020.
- M. Raasveldt, H. Mühleisen — **DuckDB: an Embeddable Analytical Database**, SIGMOD 2019 (demo).
- P. Pedreira et al. — **Velox: Meta's Unified Execution Engine**, VLDB 2022.
- A. Behm et al. — **Photon: A Fast Query Engine for Lakehouse Systems**, SIGMOD 2022.
- PostgreSQL docs — [JIT Compilation](https://www.postgresql.org/docs/current/jit.html).
- CMU 15-721 — lectures *Vectorized Query Execution*, *Query Compilation & Code Generation*, *Query Scheduling*.
