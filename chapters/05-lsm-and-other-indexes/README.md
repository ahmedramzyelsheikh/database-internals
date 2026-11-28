# 05 — LSM-Trees, Hash Indexes and Specialized Access Methods

## Learning goals

- Explain the **Log-Structured Merge-tree**: memtable, WAL, SSTables, levels, compaction.
- Reason about **read, write and space amplification** and the compaction strategies that trade them.
- Understand **Bloom filters**, fence pointers and why LSM point lookups stay fast.
- Know when to use **hash**, **GIN**, **GiST/SP-GiST**, **BRIN** and **Bloom** indexes in PostgreSQL.
- Simulate an LSM-tree with plain SQL to build intuition.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. LSM-tree write path and read path**

```mermaid
flowchart LR
    subgraph write ["Write path"]
        W(["put(k, v)"]) --> WAL[("WAL append")]
        WAL --> MT["memtable<br/>sorted, in RAM"]
        MT -->|"full: freeze + flush"| L0["L0 SSTables<br/>may overlap"]
        L0 -->|"compaction"| L1["L1: one sorted run"]
        L1 -->|"compaction"| L2["L2: 10x larger"]
    end
    subgraph read ["Read path for key k"]
        R(["get(k)"]) --> RM{"in memtable?"}
        RM -->|"no"| RL0{"L0 files,<br/>newest first"}
        RL0 -->|"Bloom says no"| RL1{"L1 file whose<br/>range covers k"}
        RL1 -->|"Bloom says maybe"| BLK["read ONE data block<br/>via fence pointers"]
        RM -->|"yes"| HIT(["value or tombstone"])
        BLK --> HIT
    end
```

**2. Leveled vs tiered compaction**

```mermaid
flowchart TB
    subgraph leveled ["Leveled (RocksDB default)"]
        direction LR
        A1["L1: 1 run"] -->|"merge 1 file into the<br/>overlapping files of L2"| A2["L2: 1 run, 10x"]
        A2 --> A3["L3: 1 run, 100x"]
        AN["low read and space amp,<br/>high write amp"]
    end
    subgraph tiered ["Tiered / size-tiered (Cassandra STCS)"]
        direction LR
        B1["4 runs of size S"] -->|"merge all into one"| B2["1 run of size 4S"]
        B2 -->|"when 4 of them exist"| B3["1 run of size 16S"]
        BN["low write amp,<br/>higher read and space amp"]
    end
    leveled ~~~ tiered
```

**3. Which PostgreSQL index should I use?**

```mermaid
flowchart LR
    S(["What does the query do?"]) --> EQ{"equality / range /<br/>ORDER BY on scalars?"}
    EQ -->|"yes"| BT["B-tree (default)"]
    EQ -->|"equality only,<br/>long keys"| HS["Hash"]
    S --> MV{"contains / overlaps on<br/>arrays, jsonb, full text?"}
    MV -->|"yes"| GIN["GIN (inverted index)"]
    S --> GEO{"geometry, ranges,<br/>nearest neighbour, exclusion?"}
    GEO -->|"yes"| GIST["GiST / SP-GiST"]
    S --> BIG{"huge append-only table,<br/>column follows row order?"}
    BIG -->|"yes"| BRIN["BRIN (KBs, lossy)"]
    S --> ANY{"equality on any subset<br/>of many columns?"}
    ANY -->|"yes"| BLOOM["bloom extension"]
```

---

## 1. Why another index structure?

A B+Tree updates pages **in place**: each random insert dirties a leaf page somewhere on
disk. When writes dominate (logs, metrics, messaging, ingestion), the random I/O and
write amplification become the bottleneck. The **LSM-tree** (O'Neil, Cheng, Gawlick,
O'Neil, *Acta Informatica*, 1996) turns random writes into **sequential** ones by
buffering them in memory and writing sorted, immutable files.

LSM storage engines: **RocksDB** (MyRocks, TiKV, CockroachDB's Pebble is a Go re-implementation),
**LevelDB**, **Cassandra / ScyllaDB**, **HBase / Bigtable**, **InfluxDB**, **WiredTiger**
(optionally), **YugabyteDB** (DocDB on RocksDB).

---

## 2. Anatomy of an LSM-tree

```text
   write(k,v) ──▶ WAL (append, fsync) ──▶ MEMTABLE (skip list / balanced tree, in RAM)
                                               │ full? → becomes immutable, flushed
                                               ▼
   L0  [SST][SST][SST]        ← flushed memtables; key ranges may overlap
   L1  [  SST  |  SST  |  SST  ]                 ← sorted run, non-overlapping
   L2  [ SST | SST | SST | SST | SST | SST | … ] ← ~10× larger than L1
   L3  [ … 10× larger again … ]
```

- **Memtable** — sorted in-memory structure (RocksDB: skip list). Writes are `O(log n)` in memory + one sequential WAL append.
- **SSTable** (*Sorted String Table*) — immutable file of sorted key/value blocks + an **index block** (fence pointers: first key of each data block) + a **Bloom filter**.
- **Deletes** write a **tombstone**; the old value disappears only when compaction merges it away.
- **Updates** are just newer versions; the newest wins (sequence numbers).

### Reads

1. memtable → immutable memtables → L0 files (all, newest first) → one file per level L1..Ln.
2. For each SSTable, check the **Bloom filter**; if *maybe present*, binary-search the fence
   pointers and read **one data block**.
3. Range scans merge iterators from every level (a *k-way merge*); prefix Bloom filters help.

### Compaction

Background threads merge SSTables to bound the number of files a read must consult and to
purge tombstones/old versions.

| Strategy | How | Write amp. | Read amp. | Space amp. | Used by |
|----------|-----|-----------|-----------|------------|---------|
| **Leveled** | each level is one sorted run; merge a file into the overlapping files of the next level | high (~10× per level) | low | low (~1.1×) | LevelDB, RocksDB default |
| **Tiered / size-tiered** | merge *N* similar-size runs into one bigger run | low | higher | higher (up to 2×) | Cassandra STCS, ScyllaDB, RocksDB *universal* |
| **Hybrid / lazy-leveling** | tiered at small levels, leveled at the last | balanced | balanced | balanced | Dostoevsky (Dayan & Idreos 2018) |
| **Time-window** | compact within time buckets; drop whole buckets on TTL | low | — | low | Cassandra TWCS |

### Amplification — the core trade-off

- **Write amplification** = bytes written to storage / bytes written by the user.
- **Read amplification** = I/Os (or bytes) read per logical read.
- **Space amplification** = bytes on disk / bytes of live data.

The **RUM conjecture** (Athanassoulis et al., EDBT 2016): you can optimize two, at the cost of the third.

| | B+Tree | LSM (leveled) |
|-|--------|---------------|
| Point read | 1 path, ~1 I/O | memtable + Bloom checks, ~1 I/O |
| Range scan | excellent (sorted leaves) | merge of runs; good |
| Random write | random page write + WAL | sequential; amortized |
| Write amp. | page-size / record-size (high for small rows) | ~10–30× (compaction) |
| Space amp. | fragmentation (~30 %) | low (leveled) |
| Compression | per page, holes | excellent (immutable blocks) |
| Latency predictability | good | compaction stalls / write stalls |

---

## 3. Bloom filters

A Bloom filter (Bloom, CACM 1970) is an `m`-bit array with `k` hash functions. *Insert*: set
`k` bits. *Query*: if any of the `k` bits is 0, the key is **definitely absent**; otherwise
it is **probably present**. With `b = m/n` bits per key and optimal `k = b·ln 2`, the
false-positive rate is ≈ `0.6185^b` — **10 bits/key ≈ 1 %**.
Monkey (Dayan, Athanassoulis, Idreos, SIGMOD 2017) shows that allocating *more* bits to
smaller levels minimizes total lookup cost.

PostgreSQL ships a `bloom` index access method (one signature per row, useful for
equality on *any* combination of many columns) — see the lab.

---

## 4. Hash indexes

- **Static hashing** with overflow chains; **extendible hashing** (directory doubling);
  **linear hashing** (split one bucket at a time — PostgreSQL's hash AM uses a variant).
- `O(1)` equality lookups, **no range scans, no ordering, no uniqueness constraint** in PostgreSQL.
- Since PostgreSQL 10 hash indexes are WAL-logged and crash-safe. They store only the
  **4-byte hash code**, so they can be much smaller than a B-tree on long keys (URLs, hashes).
- In-memory hash tables are everywhere else: hash joins and hash aggregation (Chapter 06), the buffer pool page table (Chapter 03).

---

## 5. PostgreSQL's specialized index access methods

| AM | Structure | Best for | Example |
|----|-----------|----------|---------|
| **B-tree** | Lehman-Yao B+Tree | equality, ranges, sorting, uniqueness | `WHERE id = ?`, `ORDER BY ts` |
| **Hash** | linear hashing | equality on long keys | `WHERE url = ?` |
| **GIN** | *inverted index*: key → posting tree of TIDs; *fast-update pending list* | multi-valued data: arrays, `jsonb`, full-text `tsvector`, trigrams | `WHERE tags @> '{db}'`, `WHERE doc @> '{"a":1}'` |
| **GiST** | generalized search tree (balanced, lossy keys) — R-tree-like | geometry (PostGIS), ranges, exclusion constraints, KNN | `ORDER BY location <-> point(…)` |
| **SP-GiST** | space-partitioned trees: quad-tree, k-d tree, radix trie | non-balanced data, IP prefixes, text prefixes | `WHERE ip << '10.0.0.0/8'` |
| **BRIN** | Block Range INdex: min/max (or bloom/minmax-multi) summary per range of pages | huge, naturally ordered tables (append-only time series) | `WHERE created_at > now() - '1 day'` |
| **bloom** (extension) | per-row signature | equality on arbitrary column subsets | `WHERE a = ? AND d = ?` |

**BRIN** shows the extreme of the RUM trade-off: an index of a few **kilobytes** on a
table of gigabytes — *if* the column is physically correlated with row order
(`pg_stats.correlation` close to ±1).

---

## 6. Other structures worth knowing

- **Skip list** (Pugh, CACM 1990) — probabilistic balanced list; memtables (RocksDB, Redis sorted sets).
- **Tries / radix trees** — **ART**, the Adaptive Radix Tree (Leis, Kemper, Neumann, ICDE 2013), used in HyPer, DuckDB.
- **Learned indexes** (Kraska et al., SIGMOD 2018) — models that predict a key's position.
- **Bε-trees / fractal trees** — buffers in internal nodes (TokuDB, PerconaFT).
- **Inverted indexes** — Lucene / Elasticsearch, PostgreSQL GIN.

---

## 7. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/05-lsm-and-other-indexes.sql
```

The [lab](../../labs/05-lsm-and-other-indexes.sql) will:

1. **simulate an LSM-tree in SQL**: memtable, flushes to immutable SSTables, tombstones,
   newest-wins reads, and a compaction that measures write amplification;
2. compare **B-tree vs hash** index size on long keys;
3. use **GIN** for arrays, `jsonb` and full-text search;
4. use **GiST** for range exclusion constraints (no double booking!);
5. build a **BRIN** index that is ~1000× smaller than the B-tree on the same column;
6. try the **bloom** access method on a wide table.

## 8. Exercises

1. A leveled LSM has size ratio `T = 10` and 4 levels. Estimate worst-case write
   amplification. How would it change with tiering?
2. How many bits per key do you need for a 0.1 % false-positive rate?
3. Why does a range scan not benefit from a (whole-key) Bloom filter? What is a *prefix* Bloom filter?
4. When would BRIN perform *worse* than a sequential scan? (Hint: `UPDATE`s move rows.)
5. MyRocks replaced InnoDB for Facebook's user database (Matsunobu et al., VLDB 2020). Which
   amplification did they optimize, and why did that matter for flash storage?

## 9. Further reading

- P. O'Neil, E. Cheng, D. Gawlick, E. O'Neil — **The Log-Structured Merge-Tree (LSM-Tree)**, *Acta Informatica* 33, 1996.
- C. Luo, M. Carey — **LSM-based Storage Techniques: A Survey**, *VLDB Journal* 29, 2020.
- F. Chang et al. — **Bigtable: A Distributed Storage System for Structured Data**, OSDI 2006 (SSTables, memtables, compactions).
- N. Dayan, M. Athanassoulis, S. Idreos — **Monkey: Optimal Navigable Key-Value Store**, SIGMOD 2017.
- N. Dayan, S. Idreos — **Dostoevsky: Better Space-Time Trade-Offs for LSM-Tree Based Key-Value Stores**, SIGMOD 2018.
- M. Athanassoulis et al. — **Designing Access Methods: The RUM Conjecture**, EDBT 2016.
- Y. Matsunobu, S. Dong, H. Lee — **MyRocks: LSM-Tree Database Storage Engine Serving Facebook's Social Graph**, VLDB 2020.
- B. H. Bloom — **Space/Time Trade-offs in Hash Coding with Allowable Errors**, CACM 13(7), 1970.
- V. Leis, A. Kemper, T. Neumann — **The Adaptive Radix Tree**, ICDE 2013.
- J. M. Hellerstein, J. Naughton, A. Pfeffer — **Generalized Search Trees for Database Systems** (GiST), VLDB 1995.
- A. Petrov — **Database Internals**, Ch. 7 *Log-Structured Storage*.
- M. Kleppmann, C. Riccomini — **Designing Data-Intensive Applications**, 2nd ed. (O'Reilly, 2026), ch. *Storage and Retrieval*.
- RocksDB Wiki — [Leveled Compaction](https://github.com/facebook/rocksdb/wiki/Leveled-Compaction), [RocksDB Tuning Guide](https://github.com/facebook/rocksdb/wiki/RocksDB-Tuning-Guide).
- PostgreSQL docs — [Index Types](https://www.postgresql.org/docs/current/indexes-types.html), [GIN](https://www.postgresql.org/docs/current/gin.html), [BRIN](https://www.postgresql.org/docs/current/brin.html), [bloom](https://www.postgresql.org/docs/current/bloom.html).
