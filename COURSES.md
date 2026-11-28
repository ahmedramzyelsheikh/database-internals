# Courses → Chapters

This repository is organized so that you can follow the world's leading database courses with a runnable lab for every topic.
The table shows where each course's material is covered. **Part I–II** (chapters 01–13) cover the introductory graduate course
(CMU 15-445 level) and two engine case studies; **Part III** (chapters 14–22) covers the advanced courses, without repeating Part I–II.

> Course pages change every semester. The links below point to the course home or the most recent offering found (late 2026).

---

## Introductory (graduate-entry) courses

| Course | Institution | Chapters |
|--------|-------------|----------|
| [15-445/645 Intro to Database Systems](https://15445.courses.cs.cmu.edu/) (Andy Pavlo) | CMU | 01–11 (storage, buffer pool, indexes, execution, optimization, transactions, CC, recovery, distributed) |
| [CS186 Introduction to Database Systems](https://cs186berkeley.net/) | UC Berkeley | 01–10 |
| [6.5830/6.5831 Database Systems](https://dsg.csail.mit.edu/6.5830/) ([OCW Fall 2023](https://ocw.mit.edu/courses/6-5830-database-systems-fall-2023/)) | MIT | 02, 04, 06–10, 14, 20 |
| [CS 165 Data Systems](https://stratos.seas.harvard.edu/class/cs165-data-systems) (Stratos Idreos) | Harvard | 02, 04, 14, 18 (you build a column store) |

## Advanced courses

| Course | Institution | Topics | Chapters |
|--------|-------------|--------|----------|
| ⭐ [15-721 Advanced Database Systems](https://15721.courses.cs.cmu.edu/) ([S26](https://csd.cmu.edu/course/15721/s26), [F25](https://www.cs.cmu.edu/~15721-f25/index.html)) | CMU | storage models & formats, compression, vectorization, query compilation, scheduling, hash/sort/multi-way joins, optimizer implementation, MVCC & OCC, logging, system case studies (Snowflake, BigQuery, Redshift, Photon, DuckDB) | **14, 15, 16, 17, 19, 20, 21, 22** |
| ⭐ [Database Systems on Modern CPU Architectures](https://db.in.tum.de/teaching/ss26/moderndbs/) (*moderndbs*) | TU Munich | buffer management, slotted pages, B-trees on modern hardware, code generation, parallelism, main-memory DBs; build a tiny DBMS | **15, 16, 19** (+ 02–04) |
| ⭐ [CS 561 Data Systems Architectures](https://bu-disc.github.io/CS561) (Manos Athanassoulis) | Boston University | storage layouts, LSM-trees, hardware-aware design, indexing design space, HTAP | **14, 18, 19** (+ 05) |
| [CS 265 Big Data Systems](https://stratos.seas.harvard.edu/class/cs265-big-data-systems) (Stratos Idreos) | Harvard | data-structure design space, adaptive indexing (cracking), self-designing systems, research projects | **18** (+ 05, 14) |
| [CS 764 Topics in Database Management Systems](https://pages.cs.wisc.edu/~bnitin/764/cs764.html) | Wisconsin | advanced CC & recovery, query processing & optimization, access methods, parallel/distributed, cloud | **16, 17, 20, 21** |
| [CS 286 Implementation of Database Systems](https://dsf.berkeley.edu/courses.php) | UC Berkeley | research papers 1970s–today: storage, transactions, distributed, streaming, adaptive QP | **17, 20, 21** (+ Red Book, [REFERENCES](REFERENCES.md)) |
| [CS 245 Principles of Data-Intensive Systems](https://web.stanford.edu/class/cs245) (Matei Zaharia) | Stanford | storage, optimization, transactions, recovery, cluster computing, streaming, ML systems | **17, 21, 22** |
| [CS-460 Systems for Data Management and Data Science](https://edu.epfl.ch/coursebook/fr/systems-for-data-management-and-data-science-CS-460) (Anastasia Ailamaki) | EPFL | database systems and large-scale analytics systems | **14, 19, 21** |
| [ADBS Advanced Database Systems](https://opencourse.inf.ed.ac.uk/ADBS) | Edinburgh | advanced storage, query processing, transactions | **14–17, 20** |
| [6.5840 Distributed Systems](https://pdos.csail.mit.edu/6.824/) (Robert Morris) | MIT | Raft, fault tolerance, sharded KV stores | 11, **21** |

## Seminars and talks

- [CMU Database Group YouTube](https://www.youtube.com/@CMUDatabaseGroup): every 15-445 / 15-721 lecture plus seminar series with the builders of DuckDB, ClickHouse, Snowflake, CockroachDB, vector databases and more.

---

## Suggested study paths

| Goal | Path |
|------|------|
| **Analytical engines (OLAP)** | 02 → 06 → 14 → 15 → 16 → 17 → 21 (CMU 15-721 order) |
| **Storage engines & data structures** | 02 → 03 → 04 → 05 → 18 → 19 (BU CS 561 / Harvard CS 265) |
| **Transactions at scale** | 08 → 09 → 10 → 20 → 11 → 21 (CS 764 / 15-721 second half) |
| **Build a DBMS (TUM moderndbs)** | 02 → 03 → 04 → 06 → 15 → 16 → 19 |
| **AI / retrieval systems** | 05 → 14 → 18 → 22 |

## What each Part III chapter adds (and what it deliberately does not repeat)

| Chapter | New material | Builds on |
|---------|--------------|-----------|
| [14 Columnar Storage & Compression](chapters/14-columnar-storage-and-compression/README.md) | Parquet/ORC/Arrow anatomy, lightweight encodings, FSST/ALP/Gorilla, zone maps, late materialization, column-store updates | 02 §6, 05 (BRIN) |
| [15 Vectorization & Compilation](chapters/15-vectorization-and-compilation/README.md) | CPU costs, selection vectors, SIMD, produce/consume, adaptive execution, morsels, PostgreSQL JIT | 06 §1, §6 |
| [16 Advanced Joins & Aggregation](chapters/16-advanced-joins-and-aggregation/README.md) | hash-table design, radix joins, WCOJ & AGM bound, Yannakakis, Bloom SIP, Memoize, windows, sketches | 06 §3–§5 |
| [17 Advanced Query Optimization](chapters/17-advanced-query-optimization/README.md) | Cascades internals, DPccp/DPhyp, unnesting, outer-join rewrites, materialized views/IVM, adaptive & learned optimizers | 07 |
| [18 Adaptive & Learned Indexes](chapters/18-adaptive-and-learned-indexes/README.md) | design space, cracking, RMI/PGM/ALEX, modern filters, Roaring & bitmap indexes | 04, 05 |
| [19 Modern Hardware & In-Memory DBs](chapters/19-modern-hardware-and-in-memory-databases/README.md) | memory hierarchy, NVMe/FTL/ZNS, fsync semantics, H-Store/Hekaton/HyPer, LeanStore/Umbra, CXL/GPU | 03, 10, 13 |
| [20 Concurrency & Logging at Scale](chapters/20-concurrency-and-logging-at-scale/README.md) | Abyss study, Silo/TicToc/Cicada, hot spots & escrow, latch-free/OLC, Steam GC, Aether, command logging | 09, 10 |
| [21 Distributed Query Processing & Cloud](chapters/21-distributed-query-processing-and-cloud/README.md) | exchanges & distributed joins, MapReduce→Spark→Dremel, Snowflake/Aurora/Socrates/Neon, lakehouse formats, FDW push-down | 06, 11, 14 |
| [22 Vector Search](chapters/22-vector-search/README.md) | embeddings, curse of dimensionality, IVF/PQ/HNSW/DiskANN, filtered & hybrid search | 05, 14, 17, 18 |
