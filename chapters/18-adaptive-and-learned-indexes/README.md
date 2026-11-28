# 18 — Data Structure Design: Adaptive & Learned Indexes, Filters, Bitmaps

> **Part III: Advanced Topics.** Based on Harvard CS 265 (Stratos Idreos), BU CS 561 (Manos Athanassoulis) and CMU 15-721.
> **Assumes:** B+Trees ([Ch. 04](../04-btree-indexes/README.md)), LSM-trees, Bloom filters, the RUM conjecture and the
> brief mention of ART / learned indexes ([Ch. 05](../05-lsm-and-other-indexes/README.md)). Not repeated here.

## Learning goals

- Think of data structures as points in a **design space** built from a few primitives (the Data Calculator view).
- Explain **database cracking** and **adaptive merging**: indexes built *as a side effect of queries*.
- Explain **learned indexes** (RMI, PGM, RadixSpline, ALEX): models of the CDF with error bounds, and where they fail.
- Compare modern **filters**: blocked Bloom, cuckoo, quotient, xor, ribbon and range filters, by bits per key and features.
- Understand **bitmap indexes** and **Roaring** bitmaps, and how PostgreSQL's bitmap scans go lossy.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Database cracking: each query sorts a little**

```mermaid
flowchart TD
    C0["column copy, unsorted<br/>13 16 4 9 2 12 7 1 19 3 14 11 8 6"]
    C0 -->|"Q1: 10 less than v less than 14"| C1["4 9 2 7 1 3 8 6 | 13 12 11 | 16 19 14<br/>3 pieces, cracker index: 10, 14"]
    C1 -->|"Q2: 5 less than v less than 9<br/>touches only the first piece"| C2["4 2 1 3 | 7 6 8 | 9 | 13 12 11 | 16 19 14<br/>5 pieces"]
    C2 -->|"many queries later"| CN["almost sorted:<br/>each query touches tiny pieces"]
```

**2. A recursive model index (RMI)**

```mermaid
flowchart TD
    K(["key 777 777"]) --> ROOT["root model<br/>linear regression over all keys"]
    ROOT -->|"predicts leaf 412 of 1000"| LEAF["leaf model 412<br/>slope, intercept, max error 37"]
    LEAF -->|"predicted position 523 116"| SEARCH["binary search in<br/>[523 079, 523 153]"]
    SEARCH --> POS(["exact position"])
    BT["B-tree alternative:<br/>3-4 node visits, ~20 comparisons,<br/>MBs of index"] -.-> POS
```

**3. Which membership filter?**

```mermaid
flowchart TD
    S(["need a filter"]) --> RANGE{"range queries:<br/>any key in a..b?"}
    RANGE -->|"yes"| SURF["range filter: SuRF / Rosetta"]
    RANGE -->|"no"| STATIC{"key set fixed<br/>(e.g. an SSTable)?"}
    STATIC -->|"yes"| SPACE{"minimum space?"}
    SPACE -->|"yes"| RIB["ribbon filter (~7 bits/key at 1%)"]
    SPACE -->|"fast and simple"| XOR["xor filter (~8.2 bits/key)"]
    STATIC -->|"no, inserts and deletes"| DEL{"need deletes?"}
    DEL -->|"yes"| CUCK["cuckoo or quotient filter"]
    DEL -->|"no"| BLK["blocked Bloom filter<br/>one cache miss per lookup"]
```

---

## 1. The design space of data structures

Idreos and colleagues argue that every key-value data structure is a combination of a small set of **design primitives**:

| Primitive | Choices |
|-----------|---------|
| fan-out / partitioning | 2 (binary), B (B-tree), 2ⁿ (radix), value ranges (zone maps), hash |
| organization inside a node | sorted, unsorted (append), hashed, compressed |
| node layout | keys and values together, or separated; pointers vs offsets |
| filters / summaries | none, min/max, Bloom, … per node or per run |
| merge / update policy | in-place, out-of-place (logs, LSM levels), buffering (Bε-trees) |
| adaptivity | static, or reorganized by the workload (cracking) |

- **The Periodic Table of Data Structures** (Idreos et al., IEEE Data Eng. Bull. 2018) and the **Data Calculator** (Idreos et al., SIGMOD 2018)
  synthesize and cost **millions** of possible structures from these primitives, predicting their performance on a workload and hardware.
- **The Data Structure Design Continuum** (Idreos et al., CIDR 2019) shows B-trees, LSM-trees and logs as end points of one continuum.
  **Cosine** (Chatterjee et al., VLDB 2022) self-designs key-value stores for a given cloud budget. **Endure** (Huynh et al., VLDB 2022) tunes LSM-trees robustly for workload uncertainty.

---

## 2. Adaptive indexing: database cracking

Building a full index up front costs `O(N log N)` and only pays off if many queries come. Scanning costs `O(N)` *every* time.
**Cracking** (Idreos, Kersten, Manegold, CIDR 2007) does a little indexing work **inside each query**:

```text
 column copy:  [13 16 4 9 2 12 7 1 19 3 14 11 8 6]
 Q1: 10 < v < 14   → partition around 10 and 14 (like quicksort steps):
               [4 9 2 7 1 3 8 6 | 13 12 11 | 16 19 14]
                   piece < 10      10..14      > 14          cracker index: {10 → pos 8, 14 → pos 11}
 Q2: 5 < v < 9     → only the piece "< 10" is touched and cracked again
```

- Each query physically **reorders** only the pieces that contain its bounds, and records the new boundaries in a small **cracker index**.
- With random queries, the column converges towards fully sorted. Per-query cost drops from `N` towards `log N`.
- **Adaptive merging** (Graefe & Kuno, EDBT 2010) starts from sorted runs and merges only the queried key ranges. It converges in fewer queries,
  with a higher first-query cost. **Hybrids** combine the two (Idreos et al., VLDB 2011).
- **Stochastic cracking** (Halim et al., VLDB 2012) adds random cracks so that adversarial (e.g., sequential) workloads still converge.
- Updates are merged into the cracked column lazily (*ripple* merges); concurrency control uses short latches on pieces.

---

## 3. Learned indexes

An index maps a key to a position, which for a sorted array is just the **CDF** of the keys times `N`. Learn the CDF and you predict the position:

- **RMI** (Kraska, Beutel, Chi, Dean, Polyzotis, SIGMOD 2018): a **recursive model index**. A root model picks one of `k` second-level models, which predicts
  the position. The **min/max error** of each leaf model is stored, and a final binary search in `[pos − err, pos + err]` makes it exact.
- **PGM-index** (Ferragina & Vinciguerra, VLDB 2020): an optimal **piecewise linear** approximation with a *guaranteed* maximum error ε, built recursively.
  It supports inserts and has provable space/time bounds.
- **RadixSpline** (Kipf et al., aiDM 2020): a single-pass spline plus a radix table, which is simple and fast to build.
- **ALEX** (Ding et al., SIGMOD 2020): an updatable learned index with gapped arrays and adaptive node splits.
- **SOSD benchmark** (Marcus et al., VLDB 2020): on read-only integer keys, learned indexes beat tuned B-trees and radix trees in both space and time.

Limitations: **inserts** (the models must be retrained or gapped), **string keys**, **adversarial distributions** (high error), and the gains
shrink once the index fits in cache anyway. Production uses so far: Google Bigtable experiments, and LSM file-level models (*Bourbon*, Dai et al., OSDI 2020).

---

## 4. Filters beyond the Bloom filter

Membership filters answer "definitely not in the set" or "maybe in the set" (Chapter 05 §3). Space at a false-positive rate ε:

| Filter | Bits/key at ε = 1 % | Deletes? | Notes |
|--------|--------------------:|:--------:|-------|
| information-theoretic lower bound | log₂(1/ε) = **6.64** | — | — |
| Bloom (Bloom 1970) | 1.44·log₂(1/ε) ≈ **9.6** | no | k hash probes, each a cache miss |
| **Blocked Bloom** (Putze, Sanders, Singler 2007) | ≈ 10–11 | no | all k bits in **one cache line**: 1 miss, SIMD-friendly (used in RocksDB, Impala, Kudu) |
| **Cuckoo filter** (Fan et al., CoNEXT 2014) | (log₂(1/ε) + 3)/0.955 ≈ **10.1** | **yes** | stores fingerprints in a cuckoo hash table |
| **Quotient filter** (Bender et al., VLDB 2012) | ≈ 1.1–1.25·(log₂(1/ε) + 2.125) | yes | cache-friendly, resizable, mergeable; CQF (Pandey et al., SIGMOD 2017) also counts |
| **Xor filter** (Graf & Lemire, JEA 2020) | 1.23·log₂(1/ε) ≈ **8.2** | no (static) | 3 lookups; built once from the full key set |
| **Ribbon filter** (Dillinger & Walzer, 2021) | ≈ **7.0–7.5** | no (static) | near-optimal space, used in RocksDB for SST files |
| **Range filters**: SuRF (Zhang et al., SIGMOD 2018), Rosetta, REMIX | varies | — | answer "any key in [a, b]?" (prefix-trie or hierarchical Bloom) for LSM range scans |

For immutable files (SSTables, Parquet row groups) static filters like xor and ribbon are ideal. Mutable sets need cuckoo or quotient filters.

---

## 5. Bitmap indexes and Roaring bitmaps

A **bitmap index** stores, for each distinct value, a bitmap of the rows that have it. `AND` / `OR` / `NOT` of predicates become bitwise operations
(O'Neil & Quass, SIGMOD 1997; Chan & Ioannidis, SIGMOD 1998 for range/interval encodings). This is good for low-cardinality columns in read-mostly analytics.

Compression is essential:

- Run-length schemes: **BBC** (Oracle), **WAH** (Wu, Otoo, Shoshani 2006), **EWAH**, **Concise**. They are compact for sorted data but slow for random access.
- **Roaring bitmaps** (Chambi, Lemire et al., 2016): split the 32-bit space into 2¹⁶ chunks; each chunk is a container chosen by density:
  an **array** of 16-bit values (≤ 4096 entries, 2 bytes each), a **bitmap** (8 KiB), or **runs** (4 bytes per run). Fast, compact and
  used by Lucene, Druid, Pinot, ClickHouse, Spark, Apache Doris and many others.
- **Succinct** structures, with **rank/select** in O(1) on bitvectors and **Elias–Fano** encoding for sorted integer lists (posting lists),
  approach the information-theoretic minimum while still supporting queries.

PostgreSQL has no persistent bitmap index, but every **Bitmap Index Scan** builds an in-memory **TID bitmap**. When it outgrows `work_mem`
it degrades from exact (per-tuple) to **lossy** (per-page) entries, and the heap scan must then recheck every row on those pages.

---

## 6. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/18-adaptive-and-learned-indexes.sql
```

The [lab](../../labs/18-adaptive-and-learned-indexes.sql) will:

1. simulate **database cracking** over 200 random range queries and show the per-query cost converging from `N` toward a full index;
2. build a **learned index** in SQL: one linear model vs a two-stage **RMI** with 1 000 leaf models, with max/avg error and the binary-search cost vs a B-tree;
3. tabulate **filter space** (Bloom, blocked Bloom, cuckoo, xor, ribbon) at 1 % and 0.1 %;
4. compute **Roaring** container choices and sizes for a sparse, a dense and a clustered set;
5. push a PostgreSQL bitmap scan from **exact to lossy** by shrinking `work_mem`, and combine two indexes with **BitmapAnd**.

## 7. Exercises

1. Under cracking, what is the cost of the first query? What workload makes cracking converge slowly, and how does stochastic cracking fix it?
2. A learned leaf model has max error 64 positions. How many comparisons does the last-mile binary search need? Compare with a B-tree of height 3 with fan-out 256.
3. Why must a cuckoo filter's load factor stay below ~95 %? What happens when an insert fails?
4. A column has 1 M rows, 50 distinct values, uniformly distributed. Estimate the bitmap index size uncompressed and with Roaring.
5. When does a PostgreSQL bitmap heap scan become slower than a sequential scan? Relate it to lossy pages.

## 8. Further reading

- S. Idreos et al. — **The Data Calculator: Data Structure Design and Cost Synthesis from First Principles and Learned Cost Models**, SIGMOD 2018.
- S. Idreos et al. — **The Periodic Table of Data Structures**, IEEE Data Eng. Bull. 41(3), 2018; **Design Continuums and the Path Toward Self-Designing Key-Value Stores**, CIDR 2019.
- S. Chatterjee et al. — **Cosine: A Cloud-Cost Optimized Self-Designing Key-Value Storage Engine**, VLDB 2022.
- S. Idreos, M. Kersten, S. Manegold — **Database Cracking**, CIDR 2007; **Self-organizing Tuple Reconstruction in Column-stores**, SIGMOD 2009.
- G. Graefe, H. Kuno — **Self-selecting, Self-tuning, Incrementally Optimized Indexes** (adaptive merging), EDBT 2010.
- F. Halim, S. Idreos, P. Karras, R. Yap — **Stochastic Database Cracking**, VLDB 2012.
- T. Kraska et al. — **The Case for Learned Index Structures**, SIGMOD 2018.
- P. Ferragina, G. Vinciguerra — **The PGM-index**, VLDB 2020.
- J. Ding et al. — **ALEX: An Updatable Adaptive Learned Index**, SIGMOD 2020.
- R. Marcus et al. — **Benchmarking Learned Indexes** (SOSD), VLDB 2020.
- Y. Dai et al. — **From WiscKey to Bourbon: A Learned Index for Log-Structured Merge Trees**, OSDI 2020.
- B. Fan, D. Andersen, M. Kaminsky, M. Mitzenmacher — **Cuckoo Filter: Practically Better Than Bloom**, CoNEXT 2014.
- M. Bender et al. — **Don't Thrash: How to Cache Your Hash on Flash** (quotient filters), VLDB 2012.
- T. Graf, D. Lemire — **Xor Filters: Faster and Smaller Than Bloom and Cuckoo Filters**, ACM JEA 2020.
- P. Dillinger, S. Walzer — **Ribbon filter: practically smaller than Bloom and Xor**, arXiv 2021.
- H. Zhang et al. — **SuRF: Practical Range Query Filtering with Fast Succinct Tries**, SIGMOD 2018.
- S. Chambi, D. Lemire, O. Kaser, R. Godin — **Better bitmap performance with Roaring bitmaps**, Software: Practice & Experience 46(5), 2016.
- P. O'Neil, D. Quass — **Improved Query Performance with Variant Indexes**, SIGMOD 1997.
- M. Athanassoulis, S. Idreos, D. Shasha — **Data Structures for Data-Intensive Applications: Tradeoffs and Design Guidelines**, Foundations and Trends in Databases, 2024.
