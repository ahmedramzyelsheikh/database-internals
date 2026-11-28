# 19 — Modern Hardware & Main-Memory Databases

> **Part III: Advanced Topics.** Based on TUM *moderndbs*, BU CS 561 (*hardware-aware design*), EPFL CS-460, CMU 15-721
> (*In-Memory Databases*, *Larger-than-Memory*) and Harvard CS 265.
> **Assumes:** buffer pool design, the `mmap` critique and PostgreSQL 18 AIO ([Ch. 03](../03-buffer-pool/README.md)), torn pages and WAL
> ([Ch. 10](../10-wal-and-recovery/README.md)), InnoDB's `O_DIRECT` and doublewrite ([Ch. 13](../13-innodb-internals/README.md)). Not repeated here.

## Learning goals

- Use the **memory hierarchy** (caches, TLB, NUMA, huge pages) to explain data-structure and operator design.
- Explain how **NVMe SSDs** work (NAND, FTL, garbage collection, device write amplification, queues) and what that means for DBMS design.
- Understand **durability at the device level**: `fsync`, write caches, FUA, power-loss protection, and PostgreSQL's *fsyncgate*.
- Explain where time goes in a classic OLTP engine (*OLTP Through the Looking Glass*) and how **main-memory DBMSs** (H-Store/VoltDB, Hekaton, HyPer, HANA) remove it.
- Describe the systems **between memory and disk** (anti-caching, LeanStore, Umbra), and new hardware: persistent memory, CXL, GPUs, computational storage.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. The memory hierarchy (latency per access)**

```mermaid
flowchart TD
    REG["registers: 0 cycles"] --> L1["L1 cache 32-48 KiB: ~1 ns"]
    L1 --> L2["L2 cache 1-2 MiB: ~4 ns"]
    L2 --> L3["L3 cache, shared: ~15 ns"]
    L3 --> DRAM["DRAM, local NUMA node: ~90 ns"]
    DRAM --> REM["DRAM, remote node / CXL: ~150-250 ns"]
    REM --> SSD["NVMe SSD 4 KiB read: ~10-100 µs"]
    SSD --> OBJ["object storage request: ~10-100 ms"]
    NOTE["every step down is roughly 3-100x slower:<br/>design for the level your data lives in"] -.-> DRAM
```

**2. Why an SSD amplifies writes**

```mermaid
flowchart TD
    W(["overwrite logical page 7"]) --> FTL["FTL: write to a NEW physical page,<br/>mark the old one invalid"]
    FTL --> FULL{"free blocks running low?"}
    FULL -->|"no"| DONE(["done"])
    FULL -->|"yes"| GC["garbage collection:<br/>copy still-valid pages out of a block,<br/>then erase the whole block"]
    GC --> WA["extra device writes =<br/>device write amplification"]
    WA --> DONE
```

**3. What a main-memory engine removes**

```mermaid
flowchart TB
    subgraph disk ["Disk-oriented engine (OLTP Through the Looking Glass)"]
        D1["buffer pool ~1/3 of instructions"]
        D2["latching"]
        D3["locking"]
        D4["logging (ARIES)"]
        D5["useful work ~12%"]
    end
    subgraph mem ["Main-memory engine"]
        M1["no buffer pool: direct pointers"]
        M2["latch-free / partitioned structures"]
        M3["optimistic MVCC or single-threaded partitions"]
        M4["logical or command logging"]
        M5["most instructions are useful work"]
    end
    disk -->|"H-Store, Hekaton, HyPer"| mem
```

---

## 1. The memory hierarchy

| Level | Size (per core / socket) | Latency | Bandwidth |
|-------|--------------------------|---------|-----------|
| registers | ~200 values | 0 cycles | — |
| L1d | 32–48 KiB | ~4 cycles (~1 ns) | ~1–2 TB/s |
| L2 | 1–2 MiB | ~14 cycles (~4 ns) | ~0.5–1 TB/s |
| L3 (shared) | 32–512 MiB | ~40–70 cycles (~15 ns) | ~200–500 GB/s |
| DRAM, local NUMA node | 100s of GiB | ~80–100 ns | ~100–300 GB/s per socket |
| DRAM, remote NUMA node | — | ~140–200 ns | lower; interconnect-bound |
| CXL-attached memory | TBs | ~170–250 ns | PCIe 5/6 bound |
| NVMe SSD (random 4 KiB read) | TBs | ~10–100 µs | 3–14 GB/s per device |
| network to another rack / object store | — | ~10 µs / ~10–100 ms | 10–400 Gbit/s |

What this means for design:
- **Cache lines (64 B)**: lay out the data a loop touches contiguously (columnar layouts, Chapter 14). Keep B-tree nodes a few cache lines wide for in-memory trees (CSB+-trees, Rao & Ross, SIGMOD 2000).
- **TLB**: a 4 KiB page per TLB entry covers little memory, so random access to big hash tables misses the TLB. **Huge pages** (2 MiB / 1 GiB) fix this (`huge_pages = on` in PostgreSQL). Radix joins size their partition fan-out to the TLB (Chapter 16).
- **NUMA**: allocate memory where the thread that uses it runs. Morsel-driven scheduling is NUMA-aware (Chapter 15). Interleave the buffer pool across nodes (`numactl --interleave`).
- **False sharing**: two threads writing to different variables in the **same cache line** serialize on cache-coherence traffic. Pad hot counters and latches.
- **Prefetching**: hardware prefetchers detect sequential/strided access. Pointer chasing (linked lists, tree descents, hash chains) defeats them, so use software prefetching or *group/AMAC* interleaving of independent lookups (Kocberber et al., VLDB 2015).

---

## 2. Flash and NVMe SSDs

```text
 Host ──NVMe (up to 64K queues × 64K entries)──▶ Controller ──▶ FTL ──▶ NAND dies (parallel)
                                                 │  logical→physical mapping, wear levelling,
                                                 │  garbage collection, ECC, DRAM/SLC cache
 NAND: page (4–16 KiB) = unit of read/program,  erase block (MBs) = unit of erase
```

- NAND pages **cannot be overwritten**: they must be **erased**, and only whole multi-MiB blocks can be erased. The FTL therefore writes
  **out of place** (log-structured, like an LSM) and **garbage-collects** blocks, copying valid pages. That copying is **device write amplification**,
  which multiplies with the DBMS's own (WAL + data + compaction, Chapter 05).
- **Over-provisioning**, **TRIM/discard** and **sequential, large writes** reduce GC cost. Random 4 KiB overwrites are the worst case for endurance and tail latency.
- **Parallelism**: a single NVMe drive needs **dozens to hundreds of outstanding I/Os** to reach its millions of IOPS. A synchronous
  one-read-at-a-time engine leaves >90 % of the device idle. Hence **io_uring**, asynchronous I/O (PostgreSQL 18 `io_method`), and read-ahead / I/O combining.
- **Zoned Namespaces (ZNS)** and **Flexible Data Placement (FDP)** expose erase-block structure to the host, so LSM engines can place data by lifetime and cut device WA to ~1.
- Haas & Leis (*What Modern NVMe Storage Can Do, And How To Exploit It*, VLDB 2023): with 8 PCIe 4 SSDs one server reaches **12.5 M random 4 KiB IOPS**.
  Existing DBMSs use a small fraction of that, because buffer managers, page tables and synchronous I/O become the bottleneck.

---

## 3. Durability at the device level

- `write()` only reaches the **OS page cache**. `fsync()` / `fdatasync()` push data **and the device's volatile write cache** to media (via a flush command or **FUA** writes).
  Enterprise SSDs with **power-loss protection (PLP)** capacitors can acknowledge flushes from DRAM safely, which makes commits much cheaper.
- `O_DIRECT` bypasses the page cache (InnoDB, Oracle). `O_DSYNC` makes each write durable (PostgreSQL `wal_sync_method = open_datasync`).
- **fsyncgate (2018)**: on Linux, if a background writeback failed, a later `fsync()` could return *success* after the kernel had already **dropped the dirty pages**,
  so data was silently lost. PostgreSQL now **PANICs** on any `fsync` failure (`data_sync_retry = off`) and recovers from WAL instead of retrying.
- Lying hardware: consumer drives and virtualized disks sometimes acknowledge flushes they don't perform. `pg_test_fsync` showing 50 000 fsyncs/s on a
  laptop SSD without PLP is a red flag.
- Torn writes: devices guarantee atomicity only per sector or atomic-write unit. Some SSDs and file systems guarantee 16 KiB atomic writes, which lets InnoDB disable doublewrite.

---

## 4. Main-memory database systems

**OLTP Through the Looking Glass** (Harizopoulos, Abadi, Madden, Stonebraker, SIGMOD 2008) profiled the Shore engine on TPC-C with all data in memory.
Only about **12 %** of instructions did useful work; the rest went to **buffer management (~1/3), latching, locking and logging**. Main-memory
DBMSs remove these layers:

| System | Key ideas |
|--------|-----------|
| **H-Store / VoltDB** (Kallman et al., VLDB 2008) | data **partitioned**, one **single-threaded** executor per partition runs whole **stored procedures** serially, so no locks or latches; durability by **command logging** + snapshots; multi-partition transactions are slow |
| **Microsoft Hekaton** (Diaconu et al., SIGMOD 2013) | latch-free **Bw-tree** and hash indexes, optimistic **MVCC** with timestamps, stored procedures **compiled to C**, logical (redo-only) logging, no buffer pool |
| **HyPer** (Kemper & Neumann, ICDE 2011) | OLTP and OLAP in one system: **fork()** the process to get a copy-on-write snapshot for analytics; compiled queries (Chapter 15) |
| **SAP HANA** | columnar main store + row-oriented delta (Chapter 14 §5); dictionary compression; persistence via savepoints + log |
| **MemSQL / SingleStore**, **Oracle TimesTen / In-Memory**, **Redis** | lock-free skip lists, dual-format (row + column) caches, single-threaded event loop |

Other consequences: **indexes need not be persistent** (rebuild on restart); **tuples are referenced by pointers**, not page IDs; **logging can be
logical** because there are no dirty pages to recover; **checkpointing** uses copy-on-write or consistent snapshots instead of fuzzy checkpoints.

---

## 5. Between memory and disk

Pure in-memory designs are expensive once data outgrows RAM. Systems that keep in-memory speed for the hot set but scale to SSDs:

- **Anti-caching** (DeBrabant et al., VLDB 2013): the DBMS *evicts* cold tuples to disk, the reverse of a buffer pool.
- **Siberia** (Hekaton cold-data store), **2-tier** / **tiered storage** in HANA.
- **LeanStore** (Leis et al., ICDE 2018): a buffer manager with **pointer swizzling** (hot pages are accessed through raw pointers, with no hash table lookup),
  epoch-based **cooling** instead of LRU, and optimistic latches. It is as fast as an in-memory engine when data fits, and degrades gracefully when it doesn't.
- **Umbra** (Neumann & Freitag, CIDR 2020): LeanStore-style buffer manager with **variable-size pages** (64 KiB, 128 KiB, … for large objects) and compiled queries.
- **vmcache** (Leis et al., SIGMOD 2023): uses the OS's virtual memory with explicit control (`madvise`, *exmap* kernel module) for page-table-based buffer management.

---

## 6. New and specialized hardware

- **Persistent memory** (Intel Optane DC PMem, 2019–2022, discontinued): byte-addressable, durable, ~300 ns. It inspired a large body of work
  (persistent B-trees, write-behind logging; Arulraj, Perron, Pavlo VLDB 2016), and the lessons now apply to **CXL**-attached memory.
- **CXL** (Compute Express Link): memory expansion and **pooling** across servers with cache-coherent access, which opens the door to **disaggregated memory** for buffer pools.
- **GPUs**: massive bandwidth (HBM, > 3 TB/s) suits scans, joins and aggregation once data is on the device. PCIe transfer is the bottleneck.
  See HeavyDB/OmniSci, Crystal (Shanbhag, Madden, Yu, SIGMOD 2020), Sirius/RAPIDS, and GPU acceleration in cloud warehouses.
- **Computational storage / SmartNICs / DPUs / FPGAs**: push filters and decompression next to the data (AQUA for Redshift, Ibex, SmartSSD).
- **RDMA networks** make remote memory as fast as local storage. They are used by FaRM (Dragojević et al., SOSP 2015) and by distributed transactions (Chapter 20/21).

---

## 7. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/19-modern-hardware-and-in-memory-databases.sql
```

The [lab](../../labs/19-modern-hardware-and-in-memory-databases.sql) will:

1. run **`pg_test_fsync`** from inside SQL (`COPY … FROM PROGRAM`) and compare synced vs non-synced writes;
2. show the **memory hierarchy** without any disk I/O: the same index scan over **fully cached** data, sequential vs random heap order;
3. read the server's **shared memory layout** (`pg_shmem_allocations`) and a backend's **memory contexts** (`pg_backend_memory_contexts`);
4. check **huge pages**, `io_method`, `io_workers`, `io_combine_limit`, and measure a cold scan with I/O combining on and off;
5. emulate the main-memory trade-off: **unlogged**, no-fsync bulk ingestion vs fully durable ingestion.

## 8. Exercises

1. A hash join probes a 4 GiB hash table at random. Estimate TLB misses per probe with 4 KiB pages vs 2 MiB pages (assume 1 536 L2 TLB entries).
2. Why does an LSM-tree on a conventional SSD suffer *two* layers of garbage collection, and how does ZNS remove one?
3. Your cloud volume shows 900 fsyncs/s. What is the maximum commit rate for one client with `synchronous_commit = on`? With 50 clients? (Hint: group commit, Chapter 20.)
4. H-Store runs each partition single-threaded. Which workloads make that design shine, and which make it collapse?
5. Why can a main-memory DBMS use logical (command) logging when a disk-based system cannot?

## 9. Further reading

- U. Drepper — **What Every Programmer Should Know About Memory**, 2007.
- J. Rao, K. Ross — **Making B+-Trees Cache Conscious in Main Memory**, SIGMOD 2000.
- O. Kocberber, B. Falsafi, B. Grot — **Asynchronous Memory Access Chaining** (AMAC), VLDB 2015.
- G. Haas, V. Leis — **What Modern NVMe Storage Can Do, And How To Exploit It: High-Performance I/O for High-Performance Storage Engines**, VLDB 2023.
- M. Bjørling et al. — **ZNS: Avoiding the Block Interface Tax for Flash-based SSDs**, USENIX ATC 2021.
- S. Harizopoulos, D. Abadi, S. Madden, M. Stonebraker — **OLTP Through the Looking Glass, and What We Found There**, SIGMOD 2008.
- R. Kallman et al. — **H-Store: a High-Performance, Distributed Main Memory Transaction Processing System**, VLDB 2008.
- C. Diaconu et al. — **Hekaton: SQL Server's Memory-Optimized OLTP Engine**, SIGMOD 2013.
- A. Kemper, T. Neumann — **HyPer: A Hybrid OLTP & OLAP Main Memory Database System Based on Virtual Memory Snapshots**, ICDE 2011.
- F. Faerber et al. — **Main Memory Database Systems**, Foundations and Trends in Databases 8(1–2), 2017.
- J. DeBrabant et al. — **Anti-Caching: A New Approach to Database Management System Architecture**, VLDB 2013.
- V. Leis et al. — **LeanStore**, ICDE 2018; V. Leis et al. — **Virtual-Memory Assisted Buffer Management** (vmcache), SIGMOD 2023.
- J. Arulraj, M. Perron, A. Pavlo — **Write-Behind Logging**, VLDB 2016.
- A. Shanbhag, S. Madden, X. Yu — **A Study of the Fundamental Performance Characteristics of GPUs and CPUs for Database Analytics**, SIGMOD 2020.
- A. Dragojević et al. — **No Compromises: Distributed Transactions with Consistency, Availability, and Performance** (FaRM), SOSP 2015.
- C. Ringer — PostgreSQL *fsyncgate* thread and LWN: **PostgreSQL's fsync() surprise** (2018).
- CMU 15-721 — lectures *In-Memory Databases*, *Larger-than-Memory Databases*; TUM *moderndbs* — *Buffer Management*, *Main-Memory Databases*.
