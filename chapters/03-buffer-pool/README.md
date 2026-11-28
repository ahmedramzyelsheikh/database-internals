# 03 — The Buffer Pool

## Learning goals

- Explain what the buffer manager does and why a DBMS does not simply trust the OS cache.
- Describe the page table, frames, **pin counts**, **dirty bits** and **latches**.
- Compare replacement policies: LRU, CLOCK, **LRU-K**, **2Q**, **ARC**, and PostgreSQL's clock-sweep.
- Understand **sequential flooding** and how *buffer rings* prevent it.
- Measure hits, misses and evictions in a running PostgreSQL instance.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. `fetch_page(pid)`: hit, miss, eviction**

```mermaid
flowchart TD
    REQ(["executor asks for page pid"]) --> LK{"pid in page table?"}
    LK -->|"hit"| PIN["pin++ and usage count++"] --> RET(["return frame"])
    LK -->|"miss"| FREE{"free frame available?"}
    FREE -->|"yes"| READ
    FREE -->|"no"| VICT["choose victim:<br/>unpinned, low usage count"]
    VICT --> DIRTY{"victim dirty?"}
    DIRTY -->|"no"| READ
    DIRTY -->|"yes"| WAL["flush WAL up to page LSN<br/>(write-ahead rule)"] --> WR["write victim page to disk"] --> READ
    READ["read pid from disk into frame<br/>update page table, pin = 1"] --> RET
```

**2. Life cycle of one buffer frame (clock-sweep)**

```mermaid
stateDiagram-v2
    [*] --> Free
    Free --> Pinned: page read in
    Pinned --> Unpinned: last user releases it
    Unpinned --> Pinned: hit, usage count +1 (max 5)
    Unpinned --> Unpinned: clock hand passes, usage count -1
    Unpinned --> Victim: clock hand finds usage count 0
    Victim --> Flushing: page is dirty
    Flushing --> Free: written to disk
    Victim --> Free: page is clean
```

**3. Why a big scan does not wipe the cache**

```mermaid
flowchart LR
    subgraph normal ["Normal access"]
        Q1["index lookups,<br/>small scans"] --> POOL[("whole shared_buffers<br/>hot pages stay")]
    end
    subgraph ring ["Bulk read / VACUUM / COPY"]
        Q2["seq scan of a table<br/>bigger than 1/4 of the pool"] --> RING[("small ring:<br/>256 KiB recycled")]
    end
    RING -. "never evicts" .-> POOL
```

---

## 1. What the buffer manager does

The execution engine asks for *pages*, never for disk I/O. The buffer manager keeps a
fixed array of in-memory **frames** and a **page table** (hash map) from `PageId → frame`.

```text
  executor ──"give me (rel 16384, block 7)"──▶ ┌──────────────────────────┐
                                                │ page table (hash)         │
                                                │  (16384,7) → frame 3      │
                                                └────────────┬─────────────┘
       frame:   0        1        2        3        4        5   …
             ┌──────┐ ┌──────┐ ┌──────┐ ┌──────┐ ┌──────┐ ┌──────┐
             │ page │ │ page │ │ free │ │ page │ │ page │ │ page │
             │pin=0 │ │pin=2 │ │      │ │pin=1 │ │pin=0 │ │pin=0 │
             │dirty │ │      │ │      │ │      │ │dirty │ │      │
             └──────┘ └──────┘ └──────┘ └──────┘ └──────┘ └──────┘
```

Per-frame metadata (a *buffer descriptor*):

| Field | Why |
|-------|-----|
| **page id** | which disk page occupies the frame |
| **pin / reference count** | number of threads currently using the page; a pinned page **cannot be evicted** |
| **dirty flag** | page was modified and must be written before eviction |
| **usage / recency info** | input to the replacement policy |
| **latch** (content lock) | short-term reader/writer lock protecting the page's bytes |
| **I/O in progress** | so two backends don't read the same page concurrently |

> **Locks vs. latches** — *Locks* protect logical database content (rows, tables) for the
> duration of a transaction and are visible to deadlock detection. *Latches* protect
> in-memory data structures (a page, a hash bucket) for microseconds and must be
> deadlock-free by design (ordering rules). See Graefe, *A Survey of B-Tree Locking
> Techniques*, TODS 2010.

### The `fetch_page` algorithm

```text
fetch_page(pid):
    if pid in page_table:            # hit
        frame = page_table[pid]; frame.pin++; return frame
    frame = free_list.pop() or choose_victim()   # miss
    if frame.dirty:
        ensure WAL flushed up to frame.page.lsn  # write-ahead rule (Chapter 10)
        write(frame)                             # write-back
    read(pid) into frame; frame.pin = 1; page_table[pid] = frame
    return frame
```

---

## 2. Why not just use the OS page cache (or `mmap`)?

The DBMS knows things the OS doesn't:

- **Write ordering** — a dirty page may only be written after its WAL record is durable. With
  `mmap` the OS can write pages back *at any time*.
- **Access patterns** — the DBMS knows a scan is sequential, an index root is hot, a
  `VACUUM` touches each page once.
- **Prefetching** — the plan tells it exactly which pages it will need next.
- **Error handling & stalls** — a page fault on `mmap` blocks the thread invisibly; I/O
  errors arrive as `SIGBUS`.

Crotty, Leis & Pavlo, *Are You Sure You Want to Use MMAP in Your Database Management
System?* (CIDR 2022) documents these problems in detail. Notably, **PostgreSQL does use
the OS cache as a second-level cache** (buffered I/O; *double buffering*) — which is why
`shared_buffers` is typically ~25 % of RAM and `effective_cache_size` tells the planner
how much the OS cache adds. InnoDB uses `O_DIRECT` and gives most RAM to
`innodb_buffer_pool_size`. PostgreSQL 18 introduced an **asynchronous I/O** subsystem
(`io_method = worker | io_uring | sync`) and an experimental `debug_io_direct`.

---

## 3. Replacement policies

| Policy | Idea | Weakness |
|--------|------|----------|
| **LRU** | evict least recently used | one big scan evicts everything (*sequential flooding*); needs a lock-protected list |
| **CLOCK** | approximation of LRU: a reference bit per frame + a rotating "hand"; skip & clear frames with bit = 1 | same flooding problem |
| **LRU-K** (O'Neil, O'Neil, Weikum, SIGMOD 1993) | evict the page whose *K-th* most recent access is oldest; captures frequency | bookkeeping cost |
| **2Q** (Johnson & Shasha, VLDB 1994) | new pages enter a FIFO probation queue; only re-referenced pages enter the main LRU | tuning of queue sizes |
| **ARC** (Megiddo & Modha, FAST 2003) | self-tuning balance between recency and frequency lists with ghost entries | patents (historically) |
| **PostgreSQL clock-sweep** | CLOCK with a **usage count 0–5** instead of 1 bit; each hit increments, each sweep pass decrements | — |
| **InnoDB midpoint LRU** | LRU split into *young* (5/8) and *old* (3/8) sublists; new pages inserted at the midpoint, promoted only after `innodb_old_blocks_time` ms | — |

### Sequential flooding and buffer rings

A `SELECT * FROM huge_table` would push every hot page out of the cache. PostgreSQL uses a
**buffer access strategy**: large sequential scans (bigger than ¼ of `shared_buffers`),
`VACUUM` and bulk writes (`COPY`, `CREATE TABLE AS`) recycle a small **ring** of buffers
(256 KiB for reads, 16 MiB for bulk writes; `VACUUM`'s ring is configurable with
`vacuum_buffer_usage_limit`, PG16+) instead of polluting the whole pool.

> **Gotcha found in the lab:** the *first* scan after a bulk load sets **hint bits** on every
> tuple, which dirties every page. A ring will not recycle a dirty buffer that first needs a
> WAL flush, so it grabs a fresh buffer from the main pool instead and the whole table
> ends up cached anyway. After `VACUUM` + `CHECKPOINT` the same scan stays inside the ring.

---

## 4. Writing dirty pages

| Writer | Role |
|--------|------|
| **Backend** | if it needs a frame and the victim is dirty it must write it itself — slow, counted in `pg_stat_io` |
| **Background writer** (`bgwriter`) | trickles dirty, low-usage pages to disk ahead of demand |
| **Checkpointer** | at each checkpoint, writes *all* dirty pages so recovery can start from the checkpoint's REDO point; spreads I/O with `checkpoint_completion_target` |

`pg_stat_io` (PG16+) breaks down reads, writes, extends, hits and evictions by backend
type, object and context (normal, bulkread, bulkwrite, vacuum).

---

## 5. Other memory pools

- **Sort / hash memory** — `work_mem` per operation; spills to temp files (Chapter 06).
- **WAL buffers** — `wal_buffers`.
- **Catalog / plan caches** — per-backend in PostgreSQL.
- **Query result caches** — e.g. MySQL's (removed in 8.0 because invalidation didn't scale).

---

## 6. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/03-buffer-pool.sql
```

The [lab](../../labs/03-buffer-pool.sql) will:

1. list which relations occupy `shared_buffers` and their **usage-count** distribution;
2. show the same query go from `shared read` (miss) to `shared hit`;
3. evict a relation's pages with `pg_buffercache_evict_relation()` (PG18) and watch misses return;
4. demonstrate the **ring buffer** for a large sequential scan;
5. compute the instance's buffer **hit ratio** and read `pg_stat_io`.

## 7. Exercises

1. Implement CLOCK in ~30 lines of Python. Feed it the trace `1 2 3 4 1 2 5 1 2 3 4 5` with 3
   frames and compare page faults to LRU and FIFO. Do you observe Bélády's anomaly for FIFO with 4 frames?
2. Why must a pinned page never be evicted, and what bug appears if a thread forgets to unpin?
3. PostgreSQL's usage count saturates at 5. What would go wrong if it were unbounded?
4. Explain why `shared_buffers = 90 % of RAM` is usually a *bad* idea for PostgreSQL but
   `innodb_buffer_pool_size = 75 % of RAM` is normal for MySQL.

## 8. Further reading

- A. Petrov — **Database Internals**, Ch. 5 *Transaction Processing and Recovery* → *Buffer Management*.
- W. Effelsberg, T. Härder — **Principles of Database Buffer Management**, ACM TODS 9(4), 1984.
- E. O'Neil, P. O'Neil, G. Weikum — **The LRU-K Page Replacement Algorithm for Database Disk Buffering**, SIGMOD 1993.
- T. Johnson, D. Shasha — **2Q: A Low Overhead High Performance Buffer Management Replacement Algorithm**, VLDB 1994.
- N. Megiddo, D. Modha — **ARC: A Self-Tuning, Low Overhead Replacement Cache**, FAST 2003.
- A. Crotty, V. Leis, A. Pavlo — **Are You Sure You Want to Use MMAP in Your DBMS?**, CIDR 2022.
- V. Leis et al. — **LeanStore: In-Memory Data Management Beyond Main Memory**, ICDE 2018 (pointer swizzling).
- PostgreSQL source — [`src/backend/storage/buffer/README`](https://github.com/postgres/postgres/blob/master/src/backend/storage/buffer/README).
- PostgreSQL docs — [pg_buffercache](https://www.postgresql.org/docs/current/pgbuffercache.html), [pg_stat_io](https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-IO-VIEW).
- MySQL docs — [InnoDB Buffer Pool](https://dev.mysql.com/doc/refman/8.4/en/innodb-buffer-pool.html).
- CMU 15-445 — Lecture *Memory & Disk I/O Management*; Project #1 *Buffer Pool Manager*.
