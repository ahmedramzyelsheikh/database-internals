# 14 — Columnar Storage Formats & Compression

> **Part III: Advanced Topics.** Based on CMU 15-721 (*Storage Models, Data Formats, Compression*),
> Harvard CS 165/265, BU CS 561 and TUM *moderndbs*.
> **Assumes:** row vs column vs PAX layouts at a high level ([Ch. 02 §6](../02-storage-and-pages/README.md)),
> TOAST ([Ch. 02 §5](../02-storage-and-pages/README.md)), BRIN ([Ch. 05 §5](../05-lsm-and-other-indexes/README.md)).
> Those are not repeated here.

## Learning goals

- Dissect real analytical file formats: **Parquet**, **ORC**, **Apache Arrow**, and the native formats of DuckDB and ClickHouse.
- Explain each **lightweight encoding** (dictionary, RLE, bit-packing, frame-of-reference, delta, patching) and when it wins.
- Know the modern specialized codecs: **FSST** for strings, **ALP** / **Gorilla** / **Chimp** for floats.
- Use **zone maps** and **clustering** (sort keys, Z-order) to skip data, and understand **late materialization**.
- Explain how column stores absorb **updates and deletes** (delta stores, delete vectors, positional deltas).

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Inside a Parquet file**

```mermaid
flowchart TD
    F[("sales.parquet")] --> RG0["Row group 0<br/>~128 MB of rows"]
    F --> RG1["Row group 1"]
    F --> FT["Footer: schema + per-chunk<br/>min / max / null count"]
    RG0 --> CC1["Column chunk: city"]
    RG0 --> CC2["Column chunk: amount"]
    CC1 --> DP["Dictionary page<br/>Cairo, Doha, Giza ..."]
    CC1 --> DAT["Data pages<br/>RLE / bit-packed codes"]
    CC2 --> DAT2["Data pages<br/>PLAIN or BYTE_STREAM_SPLIT<br/>+ zstd / snappy"]
    READER(["reader"]) -->|"step 1: read footer only"| FT
    READER -->|"step 2: fetch only needed columns<br/>of row groups that can match"| CC2
```

**2. Picking an encoding for a column**

```mermaid
flowchart LR
    S(["column segment"]) --> K{"type?"}
    K -->|"strings"| CARD{"few distinct values?"}
    CARD -->|"yes"| DICT["dictionary encoding<br/>(then RLE / bit-pack the codes)"]
    CARD -->|"no"| FSST["FSST (random access)<br/>or zstd for cold data"]
    K -->|"integers"| SORT{"sorted / clustered?"}
    SORT -->|"yes, with repeats"| RLE["RLE"]
    SORT -->|"yes, increasing"| DELTA["delta + bit-packing"]
    SORT -->|"no"| FOR["frame of reference + bit-packing<br/>(PFOR if rare outliers)"]
    K -->|"floats"| FL{"really decimals?"}
    FL -->|"yes (12.34)"| ALP["ALP"]
    FL -->|"time series"| GOR["Gorilla / Chimp XOR"]
```

**3. Zone maps + late materialization**

```mermaid
flowchart TD
    Q(["WHERE sold_at in February<br/>SELECT sum(amount)"]) --> ZM{"zone map:<br/>min/max of sold_at<br/>per row group"}
    ZM -->|"120 of 123 groups: cannot match"| SKIP["skipped, never read"]
    ZM -->|"3 groups may match"| FILT["scan sold_at column only<br/>build a position list"]
    FILT -->|"positions 8193, 8194 ..."| MAT["fetch amount ONLY<br/>at those positions"]
    MAT --> AGG(["sum"])
```

---

## 1. Anatomy of analytical formats

All of them are *PAX* at heart: rows are grouped into large horizontal chunks, and each chunk stores every
column contiguously, compressed separately, with statistics.

### Apache Parquet (on disk)

```text
 file ─┬─ "PAR1"
       ├─ Row group 0  (typically 128 MB – 1 GB of rows)
       │    ├─ Column chunk "region"   ─┬─ dictionary page
       │    │                           ├─ data page (RLE / bit-packed dictionary codes)
       │    │                           └─ data page …
       │    ├─ Column chunk "amount"   ── data pages (PLAIN / BYTE_STREAM_SPLIT / DELTA_*)
       │    └─ …
       ├─ Row group 1 …
       ├─ Page index (column index + offset index: min/max per page)
       ├─ Footer (Thrift): schema, row-group & column-chunk metadata, min/max/null-count statistics
       └─ footer length + "PAR1"
```

- Nested data uses **repetition and definition levels** (from Google's Dremel paper, Chapter 21).
- Encodings: `PLAIN`, `RLE_DICTIONARY`, `RLE` / bit-packing hybrid, `DELTA_BINARY_PACKED`, `DELTA_BYTE_ARRAY`, `BYTE_STREAM_SPLIT`.
  On top of that, a general-purpose codec per page: Snappy, zstd, LZ4, gzip.
- Readers fetch only the footer, then **only the column chunks and pages** whose statistics can match the predicate.

### Apache ORC

Stripes (~64–256 MB) contain an index section (min/max and optional Bloom filters **every 10 000 rows**), data streams
per column (present / data / length / dictionary streams), and a stripe footer. It has a richer built-in index than Parquet.

### Apache Arrow (in memory)

Arrow is a *columnar in-memory* format for zero-copy exchange between engines (pandas, Spark, DuckDB, Polars, Flight RPC):

```text
 Int32 column [1, null, 3]      validity bitmap 101  |  values buffer [1, ?, 3]
 Utf8  column ["ab", "", "c"]   validity 111  |  offsets [0, 2, 2, 3]  |  data "abc"
 Dictionary<int8, utf8>         indices buffer + dictionary array
```

Buffers are 64-byte aligned for SIMD (Chapter 15). Arrow is uncompressed by design, which is the opposite trade-off from Parquet.

### Engine-native formats

| Engine | Unit | Notes |
|--------|------|-------|
| **DuckDB** | row groups of 122 880 rows, column segments per block | per-segment compression chosen by analysis: constant, RLE, dictionary, bit-packing, FSST, ALP, Chimp |
| **ClickHouse MergeTree** | *parts* (LSM-like, merged in background) → *granules* of 8192 rows | **sparse primary index**: one entry per granule + *marks* files mapping granules to compressed blocks |
| **Snowflake** | *micro-partitions* (50–500 MB uncompressed) | min/max per column per micro-partition → pruning; automatic clustering |
| **Vertica** (C-Store) | *projections*: sorted column sets | sort order chosen to maximize RLE |

---

## 2. Lightweight encodings

These operate on values, are cheap to decode (often SIMD-friendly) and can be **combined** (e.g., dictionary → RLE → bit-packing).

| Encoding | Idea | Best for | Example |
|----------|------|----------|---------|
| **Dictionary** | replace each value by a small integer code; codes are often **order-preserving** so `<` / `BETWEEN` work on codes | low/medium cardinality strings | `"Cairo","Giza","Cairo"` → dict `[Cairo, Giza]`, codes `0 1 0` |
| **Run-length (RLE)** | `(value, run length)` pairs | sorted or clustered columns | `A A A A B B` → `(A,4)(B,2)` |
| **Bit-packing** | store each integer in `⌈log₂(max+1)⌉` bits | small integers / dictionary codes | values < 8 → 3 bits each instead of 32 |
| **Frame of reference (FOR)** | subtract the block minimum, then bit-pack | values clustered around a base | `1000, 1003, 1001` → base 1000, `0 3 1` in 2 bits |
| **Delta** | store differences between consecutive values | sorted ints, timestamps | `t, t+10, t+20` → `t, 10, 10` (then RLE or bit-pack) |
| **Patched (PFOR, PFOR-Delta)** | bit-pack the common case, store **exceptions** separately | mostly-small values with rare outliers | 99 % fit in 4 bits, 1 % patched |
| **Constant / null suppression** | a whole segment has one value / is all NULL | sparse columns | — |

### Strings and floats

- **FSST** (*Fast Static Symbol Table*, Boncz, Neumann, Leis, VLDB 2020): replaces frequent 1–8 byte substrings with 1-byte codes.
  It supports **random access** to individual strings (unlike LZ4/zstd over a whole block). Used by DuckDB.
- **Gorilla** (Facebook, VLDB 2015): XOR each float with its predecessor; consecutive time-series values share most bits.
  **Chimp** (VLDB 2022) improves on it.
- **ALP** (*Adaptive Lossless floating-Point*, Afroozeh, Kuffó, Boncz, SIGMOD 2024): many doubles are really decimals
  (`12.34`), so it converts them to integers with a per-vector exponent, then applies FOR + bit-packing. It beats general-purpose codecs on both ratio and speed.

### Heavyweight codecs

LZ4, Snappy, zstd and gzip are applied to whole pages or blocks. They give better ratios on arbitrary data, but the block must be
**decompressed before use**. Systems often do *lightweight first, heavyweight on top* for cold data.

---

## 3. Executing on compressed data

The big win of lightweight encodings is that many operators work **without decompressing**:

- `WHERE region = 'Cairo'` → look up the code once, then compare **integers** (SIMD on packed codes).
- `COUNT(*) … GROUP BY region` on RLE → add run lengths, touching one entry per run instead of one per row.
- `SUM` on FOR → `n·base + Σ offsets`.
- Joins on dictionary-encoded keys can join on codes if both sides share the dictionary.

**Late materialization** (Abadi et al., ICDE 2007): evaluate predicates column by column, producing a **position list**
(or bitmap), and fetch the other columns only for qualifying positions. **Early materialization** builds rows first, which is
simpler but wastes work when the predicates are selective.

---

## 4. Skipping data: zone maps and clustering

A **zone map** (a.k.a. *small materialized aggregate*, Moerkotte VLDB 1998; *min-max index*; *data skipping index*) stores
min/max (and null count) per block. A predicate that cannot match `[min, max]` skips the block entirely. This is
the same idea as PostgreSQL's BRIN. What makes it powerful in column stores is that it is **automatic and on every column**.

Zone maps work only if values are **clustered**:

- **Sort keys** (Vertica projections, ClickHouse `ORDER BY`, Redshift sort keys).
- **Multi-dimensional clustering**: **Z-order** (Morton) or **Hilbert curves** interleave the bits of several columns so that
  filters on any of them can skip (Delta Lake `OPTIMIZE ZORDER BY`, Snowflake clustering).
- **Partitioning** (Chapter 11) is the coarsest zone map.

---

## 5. Updates in a column store

Column stores are optimized for reads; in-place updates would require rewriting compressed segments. Solutions:

| Technique | How | Used by |
|-----------|-----|---------|
| **Write store + read store** | new rows go to a row-oriented, uncompressed *WS*; a *tuple mover* merges into the compressed *RS* | C-Store / Vertica |
| **Delta store / delta main** | per-table delta merged periodically into main | SAP HANA, SQL Server columnstore (*delta rowgroups* + *tuple mover*) |
| **Positional delta trees** | differences indexed by *position*, merged during scans | VectorWise (Héman et al., SIGMOD 2010) |
| **Delete vectors / bitmaps** | mark deleted positions; rewrite files lazily | Iceberg, Delta Lake, DuckDB, ClickHouse lightweight deletes |
| **Immutable parts + background merge** | every insert creates a new part (LSM-style, Chapter 05) | ClickHouse MergeTree |

PostgreSQL itself is a row store; columnar options exist as extensions (Citus columnar, Hydra) or by embedding DuckDB (`pg_duckdb`).

---

## 6. Lab — build a column store in SQL

```bash
docker compose exec db psql -U postgres -d lab -f /labs/14-columnar-storage-and-compression.sql
```

The [lab](../../labs/14-columnar-storage-and-compression.sql) stores the same 1 M-row sales table four ways and measures them:

1. **NSM vs DSM**: one row table vs one table per column. A query on one column reads a fraction of the pages.
2. **Dictionary encoding** of strings into `smallint` codes, with the compression ratio and querying **on codes**.
3. **RLE** on a sorted column (gaps-and-islands) vs the same column unsorted.
4. **Bit-packing + frame of reference**: the bits needed per block, and the theoretical size.
5. **Delta encoding** of timestamps.
6. **PAX row groups**: each column segment stored as an array per 8192-row group, compressed by TOAST (`pglz` vs `lz4`).
7. **Zone maps**: min/max per row group, and how many groups a predicate skips, sorted vs unsorted.

## 7. Exercises

1. A column of 10 M country codes (200 distinct) is sorted by country. Estimate its size with dictionary + RLE, versus plain `CHAR(2)`.
2. Why must the dictionary be **order-preserving** for range predicates on codes? What does it cost on insert?
3. Construct data where zone maps skip nothing even though the predicate is 0.1 % selective. How does Z-ordering help?
4. Late materialization loses when predicates are **not** selective. Explain why, using the number of position-list lookups.
5. Parquet and Arrow are both columnar. Why is one compressed and the other not?

## 8. Further reading

- D. Abadi, P. Boncz, S. Harizopoulos, S. Idreos, S. Madden — **The Design and Implementation of Modern Column-Oriented Database Systems**, FnT Databases 5(3), 2013.
- D. Abadi, S. Madden, M. Ferreira — **Integrating Compression and Execution in Column-Oriented Database Systems**, SIGMOD 2006.
- D. Abadi, D. Myers, D. DeWitt, S. Madden — **Materialization Strategies in a Column-Oriented DBMS**, ICDE 2007.
- M. Zukowski, S. Héman, N. Nes, P. Boncz — **Super-Scalar RAM-CPU Cache Compression** (PFOR), ICDE 2006.
- G. Moerkotte — **Small Materialized Aggregates: A Light Weight Index Structure for Data Warehousing**, VLDB 1998.
- S. Héman et al. — **Positional Update Handling in Column Stores**, SIGMOD 2010.
- T. Pelkonen et al. — **Gorilla: A Fast, Scalable, In-Memory Time Series Database**, VLDB 2015.
- P. Boncz, T. Neumann, V. Leis — **FSST: Fast Random Access String Compression**, VLDB 2020.
- A. Afroozeh, L. Kuffó, P. Boncz — **ALP: Adaptive Lossless floating-Point Compression**, SIGMOD 2024.
- A. Lamb et al. — **The Vertica Analytic Database: C-Store 7 Years Later**, VLDB 2012.
- X. Zeng et al. — **An Empirical Evaluation of Columnar Storage Formats** (Parquet vs ORC), VLDB 2024.
- Apache [Parquet format spec](https://parquet.apache.org/docs/file-format/) · [ORC spec](https://orc.apache.org/specification/) · [Arrow columnar format](https://arrow.apache.org/docs/format/Columnar.html).
- DuckDB blog — *Lightweight Compression in DuckDB*; ClickHouse docs — *MergeTree: sparse primary index*.
- CMU 15-721 — lectures *Storage Models & Data Layout*, *Data Formats & Encoding*, *Compression*.
