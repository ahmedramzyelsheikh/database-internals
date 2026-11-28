# 16 — Advanced Joins & Aggregation

> **Part III: Advanced Topics.** Based on CMU 15-721 (*Hash Join Algorithms*, *Sort-Merge Joins*, *Multi-Way Joins*),
> TUM *moderndbs* and Wisconsin CS 764.
> **Assumes:** nested-loop, sort-merge and (Grace) hash join with their I/O costs, external sort and hash/sort aggregation
> ([Ch. 06 §3–§5](../06-query-execution/README.md)). Not repeated here.

## Learning goals

- Design an in-memory **hash table** for joins: chaining vs open addressing, Robin Hood, cuckoo, Swiss tables, tagging.
- Compare **no-partitioning** vs **radix-partitioned** hash joins, and handle skew.
- Explain **worst-case optimal joins** (AGM bound, Leapfrog Triejoin) and why binary joins blow up on cyclic queries.
- Use **Bloom filters / sideways information passing** to prune probe sides early.
- Understand **memoized** parameterized joins, **window function** evaluation, multi-dimensional grouping and **approximate** aggregation.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Radix-partitioned hash join**

```mermaid
flowchart LR
    R[("R")] --> PR["partition R by low bits of hash<br/>pass 1: fan-out fits the TLB"]
    S[("S")] --> PS["partition S the same way"]
    PR --> R0["R part 0"] & R1["R part 1"] & RN["R part N"]
    PS --> S0["S part 0"] & S1["S part 1"] & SN["S part N"]
    R0 & S0 --> J0["build + probe<br/>hash table fits in L2"]
    R1 & S1 --> J1["build + probe"]
    RN & SN --> JN["build + probe"]
    J0 & J1 & JN --> OUT(["result"])
```

**2. Triangle query: binary joins vs worst-case optimal join**

```mermaid
flowchart TB
    subgraph binary ["Binary plan"]
        direction LR
        E1["edges r"] --> J1["r join s on r.dst = s.src<br/>ALL 2-hop paths: up to N squared"]
        E2["edges s"] --> J1
        J1 --> J2["join t, close the triangle"]
        E3["edges t"] --> J2
    end
    subgraph wcoj ["Leapfrog Triejoin"]
        direction LR
        A["for each a in r.src ∩ t.dst"] --> B["for each b in r.dst(a) ∩ s.src"]
        B --> C["for each c in s.dst(b) ∩ t.src ∩ ..."]
        C --> BOUND["work bounded by N^1.5 (AGM bound)"]
    end
    binary ~~~ wcoj
```

**3. Sideways information passing with a Bloom filter**

```mermaid
flowchart TD
    DIM[("small dimension<br/>10k keys")] --> BUILD["hash build"]
    BUILD --> BF["Bloom filter<br/>12 KB"]
    BF -.->|"pushed down"| SCAN["scan of the big fact table<br/>1M rows"]
    SCAN -->|"99% dropped early,<br/>no false negatives"| PROBE["hash probe<br/>on ~20k rows"]
    BUILD --> PROBE
    PROBE --> OUT(["joined rows"])
```

---

## 1. Hash tables for joins and aggregation

A hash join's speed is the speed of its hash table: cache misses per probe and branch behaviour, not big-O.

| Design | How | Trade-off |
|--------|-----|-----------|
| **Chaining** | bucket array of pointers to linked entries | simple, handles any load; a pointer chase (cache miss) per entry |
| **Linear probing** | store entries in the array; on collision try the next slot | cache-friendly; clustering at high load factors |
| **Robin Hood hashing** | linear probing where an insert *steals* the slot of an entry closer to its home | bounded, even probe lengths; early termination on misses |
| **Cuckoo hashing** | two (or more) hash functions, each key in one of 2 places; inserts may displace | O(1) worst-case lookups; expensive inserts, lower max load |
| **Swiss table / F14** | groups of 16 slots + a byte of metadata (7 hash bits) per slot, compared with **SIMD** | 16 candidates checked per instruction; used by DuckDB-style engines, Abseil, Folly |
| **Pointer tagging** | spare upper 16 bits of a 64-bit bucket pointer hold a mini Bloom filter of the chain | skip most misses without touching the chain (Umbra/HyPer) |

Other details that matter: the **hash function** (CRC32 with hardware instructions, xxHash, Murmur, or multiply-shift for integers),
the **load factor**, storing the **hash value** next to the key to avoid recomputing it and to compare cheaply, and building the table
**once** with the exact size after materializing the build side.

---

## 2. No-partitioning vs radix-partitioned hash join

- **No-partitioning (NPO)**: all threads build one **shared** hash table and then probe it. It is simple and robust,
  but every probe on a large table is a random access, so you pay cache and TLB misses (mitigated with software prefetching and vectorized probes, Chapter 15).
- **Radix join** (Manegold, Boncz, Kersten, VLDB 2000; Kim et al., VLDB 2009): partition both inputs on the low bits of the hash, **in one or
  more passes**, so that each partition's hash table fits in the **L2 cache**, and each pass's fan-out fits the **TLB**. Then join partition by partition.
- The debate: Blanas, Li, Patel (SIGMOD 2011) found no-partitioning competitive. Balkesen et al. (ICDE 2013) showed that well-tuned radix joins win on
  modern CPUs. Bandle, Giceva, Neumann (SIGMOD 2021, *To Partition, or Not to Partition, That is the Join Question*) found that partitioning
  helps mainly for very large joins, and that real systems usually prefer non-partitioned designs for robustness.
- **Skew**: heavy hitters overflow one partition or chain. Fixes include detecting frequent keys (sampling) and treating them separately,
  splitting oversized partitions, or broadcasting the heavy keys (in distributed joins).

**Sort-merge in memory**: massively parallel sort-merge (**MPSM**, Albutiu, Kemper, Neumann, VLDB 2012), SIMD sorting networks and bitonic merges.
They are competitive when the output must be sorted anyway or inputs are pre-sorted.

---

## 3. Worst-case optimal joins (WCOJ)

Binary join plans can be **asymptotically suboptimal** on cyclic queries. The classic example is the **triangle query**:

```sql
SELECT count(*) FROM edges r, edges s, edges t
WHERE  r.dst = s.src AND s.dst = t.src AND t.dst = r.src;
```

- With `N` edges, any binary plan first joins two relations, which can produce **Θ(N²)** intermediate paths.
- The **AGM bound** (Atserias, Grohe, Marx, 2008) proves the output can be at most **N^1.5** here.
- **Worst-case optimal** algorithms run in time proportional to the AGM bound: **Generic Join** (Ngo, Ré, Rudra) and
  **Leapfrog Triejoin** (Veldhuizen, ICDT 2014). They proceed **attribute by attribute**: for each value of `a` present in all
  relations that mention `a`, intersect the candidate values of `b`, and so on, using sorted tries or hash tries.
- **Hybrid optimizers** use WCOJ only for the cyclic, growing parts of the plan (Freitag, Bandle, Schmidt, Kemper, Neumann,
  *Adopting Worst-Case Optimal Joins in Relational Database Systems*, VLDB 2020, in Umbra). Graph databases (e.g., Kùzu, RelationalAI) rely heavily on them.
- For **acyclic** queries, **Yannakakis' algorithm** (VLDB 1981) is optimal. It runs semi-join passes up and down the join tree to remove dangling tuples
  first, so no intermediate result is larger than input + output.

---

## 4. Sideways information passing: Bloom filters and semi-join reduction

After the build side of a hash join is known, its key set can **filter the probe side early**, even below other operators or
across the network:

- **Bloom-filter joins**: build a Bloom filter (Chapter 05 §3) of the build keys and push it down into the probe-side scan
  (SQL Server bitmap filters, Oracle *Bloom filter pushdown*, Spark *runtime filters*, SQLite's `BLOOM FILTER` that you saw in Chapter 12, DuckDB, Snowflake).
- **Semi-join reduction** in distributed joins: ship the join keys (or a filter), not the rows (Bernstein & Chiu, JACM 1981).
- **Lookahead Information Passing** (Zhu et al., VLDB 2017) pushes filters across a whole chain of star-schema joins.
- **Runtime partition pruning** uses the same idea with partitions (Chapter 11's "Subplans Removed").

---

## 5. Memoized and adaptive joins

- **Memoize** (PostgreSQL 14): caches the inner side of a parameterized nested loop per distinct outer key. Repeated keys hit the cache
  instead of re-probing the index. It is a lightweight form of a hash join that keeps the nested loop's laziness.
- **Adaptive joins**: SQL Server's *Adaptive Join* chooses hash vs nested loop **at runtime** after seeing the build side's row count.
  PostgreSQL's hash join **adds batches at runtime** when the build side exceeds memory (`Batches: 8 (originally 1)`).

---

## 6. Advanced aggregation

- **Two-phase (partitioned) parallel aggregation**: thread-local pre-aggregation into small tables, then exchange by group hash, then a final merge.
  It adapts when pre-aggregation doesn't reduce the data (high cardinality).
- **Multi-dimensional grouping**: `GROUPING SETS`, `ROLLUP`, `CUBE` evaluated in one pass (PostgreSQL's `MixedAggregate`, sort-based
  `GroupAggregate` with multiple sort orders), building on Gray et al., *Data Cube* (ICDE 1996).
- **Window functions** (Leis et al., *Efficient Processing of Window Functions in Analytical SQL Queries*, VLDB 2015): partition (hash),
  sort within the partition, then evaluate frames. **Segment trees** make arbitrary frames `O(log n)` per row instead of `O(frame)`.
  Windows that share `PARTITION BY` / `ORDER BY` can share one sort.
- **Approximate aggregation**: **HyperLogLog** for `COUNT(DISTINCT)` (Flajolet et al., 2007, with ~1.6 % error in 1.5 KB),
  Count-Min sketches for heavy hitters, t-digest / KLL for quantiles, and **sampling** (`TABLESAMPLE`) with confidence intervals.

---

## 7. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/16-advanced-joins-and-aggregation.sql
```

The [lab](../../labs/16-advanced-joins-and-aggregation.sql) will:

1. run the **triangle query** on a graph and show the binary-join intermediate blow-up against the **AGM bound**;
2. build a **Bloom filter in SQL** (bit strings + `bit_or`), use it to prune a probe side, and measure its false-positive rate against theory;
3. show **Memoize** hits and misses, and what happens with `enable_memoize = off`;
4. make a hash join **adapt at runtime** (`Batches: N (originally 1)`) after a bad estimate, and run a **parallel hash join**;
5. evaluate `ROLLUP` / `CUBE` in a single pass, and window functions **sharing a sort**;
6. compare exact `COUNT(DISTINCT)` and `SUM` with **sampling** estimates.

## 8. Exercises

1. A radix join must partition 1 G tuples so each partition fits in a 1 MiB L2 cache with 16-byte tuples. How many partitions, and how many passes if the TLB covers 64 partitions per pass?
2. For the triangle query with `N = 10⁶` edges, compare `N²` and `N^1.5`. What does that mean for memory?
3. Apply Yannakakis' semi-join passes by hand to `R(a,b) ⋈ S(b,c) ⋈ T(c,d)`. Which tuples are removed before joining?
4. Why does a Bloom filter pushed below a probe-side scan never produce wrong answers, only wasted work?
5. Design a segment tree that answers `SUM(x) OVER (ORDER BY t ROWS BETWEEN 1000 PRECEDING AND CURRENT ROW)` in `O(log n)` per row.

## 9. Further reading

- S. Manegold, P. Boncz, M. Kersten — **Optimizing Main-Memory Join on Modern Hardware**, IEEE TKDE 14(4), 2002 (and VLDB 2000).
- C. Kim et al. — **Sort vs. Hash Revisited: Fast Join Implementation on Modern Multi-Core CPUs**, VLDB 2009.
- S. Blanas, Y. Li, J. Patel — **Design and Evaluation of Main Memory Hash Join Algorithms for Multi-core CPUs**, SIGMOD 2011.
- C. Balkesen, J. Teubner, G. Alonso, M. T. Özsu — **Main-Memory Hash Joins on Multi-Core CPUs: Tuning to the Underlying Hardware**, ICDE 2013.
- M. Bandle, J. Giceva, T. Neumann — **To Partition, or Not to Partition, That is the Join Question in a Real System**, SIGMOD 2021.
- M.-C. Albutiu, A. Kemper, T. Neumann — **Massively Parallel Sort-Merge Joins in Main Memory Multi-Core Database Systems**, VLDB 2012.
- S. Richter, V. Alvarez, J. Dittrich — **A Seven-Dimensional Analysis of Hashing Methods and its Implications on Query Processing**, VLDB 2015.
- A. Atserias, M. Grohe, D. Marx — **Size Bounds and Query Plans for Relational Joins**, FOCS 2008.
- T. Veldhuizen — **Leapfrog Triejoin: A Simple, Worst-Case Optimal Join Algorithm**, ICDT 2014.
- H. Ngo, C. Ré, A. Rudra — **Skew Strikes Back: New Developments in the Theory of Join Algorithms**, SIGMOD Record 2013.
- M. Freitag et al. — **Adopting Worst-Case Optimal Joins in Relational Database Systems**, VLDB 2020.
- M. Yannakakis — **Algorithms for Acyclic Database Schemes**, VLDB 1981.
- J. Zhu et al. — **Looking Ahead Makes Query Plans Robust** (LIP), VLDB 2017.
- V. Leis et al. — **Efficient Processing of Window Functions in Analytical SQL Queries**, VLDB 2015.
- P. Flajolet et al. — **HyperLogLog: the analysis of a near-optimal cardinality estimation algorithm**, AofA 2007.
- J. Gray et al. — **Data Cube: A Relational Aggregation Operator Generalizing Group-By, Cross-Tab, and Sub-Totals**, ICDE 1996.
- CMU 15-721 — lectures *Parallel Hash Join Algorithms*, *Parallel Sort-Merge Join Algorithms*, *Multi-Way Join Algorithms*.
