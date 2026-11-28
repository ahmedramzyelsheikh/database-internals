# 02 — Storage: Files, Pages and Tuples

## Learning goals

- Explain why databases manage data in fixed-size **pages** and not in bytes or rows.
- Draw a **slotted page** and explain how it supports variable-length records.
- Read a real PostgreSQL heap page byte-by-byte with `pageinspect`.
- Understand tuple headers, alignment padding, **TOAST**, the **FSM** and the **VM**.
- Compare row stores (NSM), column stores (DSM) and hybrids (PAX).

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. From a table to a single value**

```mermaid
flowchart TD
    T["Table orders<br/>(relation, OID 16384)"] --> F["Files: base/db_oid/relfilenode<br/>1 GiB segments + _fsm + _vm forks"]
    F --> P["Page / block: 8 KiB<br/>unit of I/O, caching, WAL"]
    P --> H["Page header 24 B<br/>pd_lsn, pd_lower, pd_upper"]
    P --> LP["Line pointer array<br/>4 B each, grows forward"]
    P --> TU["Tuples, grow backward<br/>from the end of the page"]
    LP -->|"points to"| TU
    TU --> TH["Tuple header 23 B<br/>xmin, xmax, t_ctid, infomask"]
    TU --> NB["Null bitmap"]
    TU --> DATA["Column values<br/>aligned to typalign"]
    TID(["ctid = (block, line pointer)<br/>stable address used by indexes"]) -.-> LP
```

**2. What an `UPDATE` leaves on the page (MVCC)**

```mermaid
flowchart LR
    subgraph before ["Before"]
        V1a["v1: balance 1000<br/>xmin 686, xmax 0<br/>ctid (0,1)"]
    end
    subgraph after ["After UPDATE by xid 687"]
        V1b["v1: balance 1000<br/>xmin 686, xmax 687"] -->|"t_ctid"| V2["v2: balance 1050<br/>xmin 687, xmax 0<br/>ctid (6,59)"]
    end
    subgraph pruned ["After commit + next reader"]
        LPD["lp 1: LP_DEAD<br/>space reclaimed"]
        V2b["v2 stays at (6,59)"]
    end
    before --> after --> pruned
```

**3. Where does a wide value go? (TOAST)**

```mermaid
flowchart TD
    S(["Row being written"]) --> Q1{"Row bigger than<br/>~2 KiB?"}
    Q1 -->|"no"| IN["Store inline in the heap page"]
    Q1 -->|"yes"| C["Try compressing wide columns<br/>pglz or lz4"]
    C --> Q2{"Now small enough?"}
    Q2 -->|"yes"| INC["Store compressed, inline"]
    Q2 -->|"no"| OUT["Move value out of line<br/>into pg_toast table as ~2 KiB chunks"]
    OUT --> PTR["Heap keeps an 18-byte TOAST pointer"]
```

---

## 1. Why pages?

Storage devices are **block devices**: an SSD reads/writes in units of 4–16 KiB, an HDD
pays ~5–10 ms per random seek. A DBMS therefore groups records into fixed-size
**pages** (a.k.a. blocks) and makes the page the unit of I/O, caching, locking (latches)
and logging.

| System | Default page size |
|--------|-------------------|
| PostgreSQL | 8 KiB (`block_size`, compile time) |
| MySQL InnoDB | 16 KiB (`innodb_page_size`) |
| SQLite | 4 KiB (`PRAGMA page_size`) |
| Oracle | 8 KiB (`DB_BLOCK_SIZE`) |
| SQL Server | 8 KiB pages, grouped in 64 KiB extents |

Three different notions of "page" exist and should not be confused:
**hardware page** (what the device writes atomically, usually 4 KiB),
**OS page** (4 KiB virtual memory page) and **database page** (above). If a database
page is larger than the hardware's atomic write unit, a crash can leave a **torn page** —
which is why PostgreSQL writes **full-page images** to the WAL after each checkpoint
and InnoDB uses a **doublewrite buffer** (Chapter 10).

---

## 2. File organization

A table's data can be organized as:

- **Heap file** — unordered collection of pages; new tuples go wherever there is free space.
  PostgreSQL, Oracle (default) and SQL Server (heap tables) use this.
- **Clustered / index-organized table** — the table *is* a B+Tree keyed by the primary key.
  InnoDB, SQLite (`rowid` tables) and SQL Server clustered indexes use this.
- **Sorted / hashed files** — rarely used directly today.
- **Log-structured** — append-only segments merged in the background (LSM, Chapter 05).

In PostgreSQL each relation is one or more 1 GiB **segment files** under
`$PGDATA/base/<database-oid>/<relfilenode>`, plus *forks*:

| Fork | File suffix | Purpose |
|------|-------------|---------|
| main | (none) | the data itself |
| fsm  | `_fsm` | **Free Space Map** — how much free space each page has |
| vm   | `_vm`  | **Visibility Map** — 2 bits/page: *all-visible*, *all-frozen* |
| init | `_init` | only for unlogged tables |

To find a page: **(file, block number)** → offset = `block_no × 8192`.
To find a tuple: **TID / ctid = (block, line pointer)**, e.g. `(0,1)`.

---

## 3. The slotted page

```text
 0                                                                    8191
 ┌──────────────┬────┬────┬────┬────┬─────────────────┬──────┬──────┬──────┬────────┐
 │ PageHeader   │lp1 │lp2 │lp3 │ →  │   free space    │  ←   │tuple3│tuple2│ tuple1 │ special │
 │ (24 bytes)   │    │    │    │    │                 │      │      │      │        │ (index) │
 └──────────────┴────┴────┴────┴────┴─────────────────┴──────┴──────┴──────┴────────┘
                ▲ pd_lower                             ▲ pd_upper               ▲ pd_special
```

- The **line pointer array** (slot array) grows forward from the header.
- **Tuples** grow backward from the end of the page.
- Free space is the gap between `pd_lower` and `pd_upper`.
- External references (indexes, `ctid`s) point at the **slot**, not at the byte offset,
  so the page can be **compacted** (defragmented) without changing any TID.

Each 4-byte line pointer stores `(lp_off, lp_flags, lp_len)`. Flags are
`LP_UNUSED`, `LP_NORMAL`, `LP_REDIRECT` (used by HOT chains, Chapter 09) and `LP_DEAD`.

### PostgreSQL page header (24 bytes)

| Field | Meaning |
|-------|---------|
| `pd_lsn` | LSN of the last WAL record that modified the page — the WAL rule check |
| `pd_checksum` | page checksum (if `data_checksums` on; default **on** since PG18 `initdb`) |
| `pd_flags` | `PD_HAS_FREE_LINES`, `PD_PAGE_FULL`, `PD_ALL_VISIBLE` |
| `pd_lower`, `pd_upper` | bounds of free space |
| `pd_special` | start of the special area (used by index pages) |
| `pd_pagesize_version` | page size and layout version |
| `pd_prune_xid` | oldest XID that might be prunable — hint for HOT pruning |

---

## 4. Tuple layout

```text
 HeapTupleHeader (23 bytes, padded to 24)
 ┌────────┬────────┬───────────────┬─────────┬────────────┬───────────┬────────┬────────────┐
 │ t_xmin │ t_xmax │ t_cid/t_xvac  │ t_ctid  │ t_infomask2│ t_infomask│ t_hoff │ null bitmap│ … user data (aligned)
 │ 4 B    │ 4 B    │ 4 B           │ 6 B     │ 2 B        │ 2 B       │ 1 B    │ optional   │
 └────────┴────────┴───────────────┴─────────┴────────────┴───────────┴────────┴────────────┘
```

- `t_xmin` / `t_xmax` — the inserting / deleting transaction IDs → the basis of MVCC.
- `t_ctid` — points to itself, or to the **newer version** of this row after an `UPDATE`.
- `t_infomask` — hint bits (`HEAP_XMIN_COMMITTED`, `HEAP_XMAX_INVALID`, …) that cache commit status.
- **Alignment**: each column starts at a multiple of its type's `typalign`
  (`c`=1, `s`=2, `i`=4, `d`=8). Column order therefore changes the row size!

```sql
-- 4 columns, same data, different order
SELECT pg_column_size(ROW(true, 1::bigint, true, 2::bigint)) AS bad_order,   -- 56
       pg_column_size(ROW(1::bigint, 2::bigint, true, true)) AS good_order; -- 42
-- bad:  24 header + [bool + 7 pad] + [bigint] + [bool + 7 pad] + [bigint] = 56
-- good: 24 header + [bigint] + [bigint] + [bool][bool]                     = 42
```

InnoDB rows look different: a variable-length header, `DB_TRX_ID` (6 B) and
`DB_ROLL_PTR` (7 B) pointing at the **undo log** record that can rebuild the previous
version; the row is stored **inside the clustered B+Tree leaf**.

---

## 5. Large values: overflow and TOAST

A tuple must fit in a page. When a row exceeds `TOAST_TUPLE_THRESHOLD` (~2 KiB),
PostgreSQL applies **TOAST** (*The Oversized-Attribute Storage Technique*):

1. try to **compress** wide columns in-line (`pglz` or `lz4`, setting `default_toast_compression`);
2. if still too big, move values **out-of-line** into the relation's TOAST table
   (`pg_toast.pg_toast_<oid>`), split into ~2 KiB chunks, leaving an 18-byte pointer.

Per-column strategy: `PLAIN`, `MAIN`, `EXTERNAL`, `EXTENDED` (`ALTER TABLE … ALTER COLUMN … SET STORAGE`).
InnoDB uses **overflow pages** (`DYNAMIC` row format stores a 20-byte pointer);
SQLite uses **overflow page chains**.

---

## 6. Row stores vs column stores

| | **NSM** (row store) | **DSM** (column store) | **PAX** (hybrid) |
|-|---------------------|------------------------|------------------|
| Layout | all attributes of a row together | each attribute in its own file/segment | row groups; columns contiguous *within* a page/group |
| Good for | OLTP: point lookups, inserts, updates | OLAP: scans over few columns, aggregates | Both-ish; Parquet / ORC use this idea |
| Compression | modest | excellent (RLE, dictionary, bit-packing, delta) | good |
| Examples | PostgreSQL, InnoDB, Oracle | Vertica, ClickHouse, DuckDB, Snowflake | Parquet, ORC, many HTAP systems |

The key insight (Abadi, Madden, Hachem, *Column-Stores vs. Row-Stores: How Different Are
They Really?*, SIGMOD 2008): a column store's speed comes not just from reading fewer
bytes but from **late materialization**, **compression-aware execution** and
**block iteration** — a row store can't simply emulate it with vertical partitioning.

---

## 7. Free space management

When inserting, the DBMS needs a page with enough room — scanning the whole file would be
too slow. PostgreSQL's **FSM** is a small tree (one byte per heap page, storing free
space in 1/256ths of a page) that answers "give me a page with ≥ N bytes free".
`fillfactor` (default 100 for tables, 90 for B-tree indexes) reserves space in each page
for future updates, enabling **HOT** updates on the same page.

---

## 8. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/02-storage-and-pages.sql
```

The [lab](../../labs/02-storage-and-pages.sql) will:

1. create a table and locate its file on disk;
2. dump the page header and line pointers of block 0 with `pageinspect`;
3. watch `UPDATE` create a **new tuple version** with a new `ctid`, the old one get `xmax`,
   and then get **pruned** (`LP_DEAD`) by the next reader;
4. show that reordering columns shrinks a table by **~20 %** because of alignment padding;
5. push 1 MB values into TOAST (one compressible, one not) and find the chunks;
6. inspect the **FSM** and **VM** before and after `VACUUM`.

## 9. Exercises

1. Compute by hand how many `(int, int)` rows fit in one 8 KiB PostgreSQL page.
   (Header 24 B; line pointer 4 B; tuple header 24 B; data 8 B; MAXALIGN 8.) Verify with
   `SELECT count(*) FROM t WHERE (ctid::text::point)[0] = 0;`.
2. Why does PostgreSQL never need to move a tuple to another page to compact a page?
3. InnoDB secondary indexes store the **primary key**, PostgreSQL indexes store the **ctid**.
   What is the cost of each choice when (a) a row is updated, (b) a secondary index is used?
4. Create a table with `fillfactor = 70`. How does its size compare, and what does it buy you?

## 10. Further reading

- A. Petrov — **Database Internals**, Ch. 3 *File Formats* (slotted pages, cell layout, checksumming).
- Silberschatz et al. — **Database System Concepts**, 7th ed., ch. *Physical Storage Systems* and *Data Storage Structures*.
- R. Ramakrishnan, J. Gehrke — **Database Management Systems**, 3rd ed., ch. 9 *Storing Data: Disks and Files*.
- A. Ailamaki, D. DeWitt, M. Hill, M. Skounakis — **Weaving Relations for Cache Performance** (PAX), VLDB 2001.
- D. Abadi, S. Madden, N. Hachem — **Column-Stores vs. Row-Stores: How Different Are They Really?**, SIGMOD 2008.
- M. Stonebraker et al. — **C-Store: A Column-oriented DBMS**, VLDB 2005.
- E. Rogov — **PostgreSQL Internals** (Postgres Professional, free PDF), Part I *Isolation and MVCC* → *Pages and Tuples*.
- PostgreSQL docs — [Database Physical Storage](https://www.postgresql.org/docs/current/storage.html), [pageinspect](https://www.postgresql.org/docs/current/pageinspect.html).
- SQLite — [Database File Format](https://www.sqlite.org/fileformat2.html).
- MySQL docs — [InnoDB Row Formats](https://dev.mysql.com/doc/refman/8.4/en/innodb-row-format.html).
- CMU 15-445 — Lectures *Database Storage I/II*, *Storage Models & Compression*.
