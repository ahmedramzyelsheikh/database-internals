# 04 — B+Tree Indexes

> *"The B-tree has become, de facto, a standard for file organization."* — D. Comer, *The Ubiquitous B-Tree*, 1979

## Learning goals

- Explain why B+Trees dominate on-disk indexing and compute their height and fan-out.
- Walk through search, insert (with **page splits**) and delete (with **merges**).
- Know the optimizations real systems use: **high keys & right-links (B-link trees)**,
  **suffix truncation**, **prefix compression**, **deduplication**, **bulk loading**.
- Distinguish **clustered vs. secondary**, **covering**, **composite** and **partial** indexes.
- Read a real PostgreSQL B-tree page by page and observe a split.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Searching for key 777777 (what the lab does by hand)**

```mermaid
flowchart TD
    M["Metapage, block 0<br/>root = 412, level = 2"] --> R["Root, block 412<br/>separators: 136K, 273K, ... 730K, 866K"]
    R -->|"rightmost separator ≤ 777777"| I["Internal, block 2128<br/>286 downlinks"]
    I -->|"rightmost separator ≤ 777777"| L["Leaf, block 2135<br/>367 keys, sorted"]
    L -->|"binary search hit"| T["heap TID (4953,156)"]
    T --> H[("heap page 4953, line pointer 156")]
    L <-->|"left / right sibling links"| L2["neighbour leaves<br/>for range scans"]
```

**2. Inserting a key**

```mermaid
flowchart TD
    S(["insert key k"]) --> F["descend to the correct leaf"]
    F --> Q{"room on the leaf?"}
    Q -->|"yes"| INS["insert in sorted position"] --> DONE(["done"])
    Q -->|"no"| SPL["split: allocate a new page,<br/>move upper half of the entries"]
    SPL --> RM{"rightmost leaf with<br/>ascending keys?"}
    RM -->|"yes"| UNEVEN["uneven split: left page<br/>stays ~fillfactor full"]
    RM -->|"no"| EVEN["50 / 50 split"]
    UNEVEN & EVEN --> UP["insert separator into the parent"]
    UP --> PQ{"parent full?"}
    PQ -->|"no"| DONE
    PQ -->|"yes"| SPL2["split the parent too"] --> ROOTQ{"was it the root?"}
    ROOTQ -->|"yes"| NEWROOT["new root: tree grows by one level"] --> DONE
    ROOTQ -->|"no"| UP
```

**3. Secondary-index lookup: PostgreSQL vs InnoDB**

```mermaid
sequenceDiagram
    participant Q as Query: WHERE email = 'a@b.c'
    participant SI as Secondary index (email)
    participant H as PostgreSQL heap
    participant CI as InnoDB clustered index (PK)
    Note over Q,H: PostgreSQL: index stores the TID
    Q->>SI: descend B+Tree
    SI-->>Q: TID (block 17, item 3)
    Q->>H: read heap page 17 directly
    Note over Q,CI: InnoDB: index stores the primary key
    Q->>SI: descend B+Tree
    SI-->>Q: PK value 98231
    Q->>CI: second descent by PK
    CI-->>Q: full row in the leaf
```

---

## 1. From binary search trees to B+Trees

A balanced binary tree on 1 billion keys has height ≈ 30 → 30 random I/Os per lookup.
A **B-tree** (Bayer & McCreight, 1972) stores *many* keys per node, sized to one disk page,
so the **fan-out** `F` is in the hundreds and the height is `⌈log_F N⌉`.

| Keys (N) | Fan-out 100 | Fan-out 500 |
|---------:|------------:|------------:|
| 10⁶      | 3 | 3 |
| 10⁹      | 5 | 4 |
| 10¹²     | 6 | 5 |

Since the root and upper levels are always cached (Chapter 03), a lookup in a billion-row
table usually costs **1–2 physical I/Os**.

A **B+Tree** (the variant every RDBMS uses) differs from the original B-tree:

- **Values live only in the leaves**; internal nodes hold *separator keys* + child pointers,
  so they are smaller and fan-out is higher.
- **Leaves are linked** (doubly, in PostgreSQL and InnoDB) → range scans walk the leaf level
  sequentially without going back up the tree.

```text
                         ┌──────────────┐
                         │   30 │ 60    │                 ← root (internal)
                         └──┬────┬────┬─┘
             ┌──────────────┘    │    └───────────────┐
      ┌──────────────┐   ┌──────────────┐    ┌──────────────┐
      │  10 │ 20     │   │  40 │ 50     │    │  70 │ 80     │ ← internal
      └─┬────┬────┬──┘   └─┬────┬────┬──┘    └─┬────┬────┬──┘
        ▼    ▼    ▼        ▼    ▼    ▼         ▼    ▼    ▼
      [1..9]⇄[10..19]⇄[20..29]⇄[30..39]⇄ … ⇄[70..79]⇄[80..99]  ← leaves (keys + TIDs / rows)
```

### Invariants (order *m*)

- every node except the root is at least **half full** (`⌈m/2⌉ − 1` keys);
- all leaves are at the **same depth** → the tree is always balanced;
- keys in each node are sorted; separator `kᵢ` satisfies `left subtree < kᵢ ≤ right subtree`.

---

## 2. Operations

### Search — `O(log_F N)` page reads
Binary search inside each node to choose the child, descend to the leaf, binary search there.

### Insert
1. Find the leaf; if there is room, insert in sorted position — done.
2. Otherwise **split**: allocate a new page, move the upper half of the entries, insert the
   new separator (the first key of the new right page) into the parent.
3. If the parent overflows, split it too; a split of the root grows the tree by one level.

**Rightmost-split optimization**: when keys arrive in ascending order (serial IDs,
timestamps), PostgreSQL and InnoDB split *unevenly* (leaving the left page ~90–100 % full)
instead of 50/50, avoiding half-empty pages. Random keys (e.g. UUIDv4) cause splits all
over the tree, ~70 % average fill and poor cache locality — one reason **UUIDv7**
(time-ordered, `uuidv7()` built-in since PostgreSQL 18) is preferred for primary keys.

### Delete
Remove the entry; if the node underflows, **borrow** from a sibling or **merge** with it
and remove a separator from the parent. Many real systems (PostgreSQL included) *don't*
merge eagerly; PostgreSQL deletes only completely empty pages during `VACUUM`, and since
v14 performs **bottom-up index deletion** to remove obsolete MVCC versions before splitting.

---

## 3. Concurrency: latch crabbing and B-link trees

Many threads traverse and modify the tree concurrently.

- **Latch crabbing / coupling**: hold the parent's latch until the child is latched; release
  ancestors once the child is *safe* (won't split/merge). Writers start pessimistically
  (exclusive latches from the root) or optimistically (shared latches, restart on unsafe leaf).
- **B-link tree** (Lehman & Yao, TODS 1981): every node stores a **high key** and a
  **right-link** to its sibling. A reader that arrives at a node *during* a split simply
  follows the right-link if its key is greater than the high key. This lets readers hold
  only **one latch at a time**. PostgreSQL's `nbtree` is a Lehman-Yao tree (see
  `src/backend/access/nbtree/README`).

---

## 4. Optimizations used in practice

| Technique | Idea | Where |
|-----------|------|-------|
| **Suffix truncation** | separators only need enough bytes to distinguish children (`"Smith"` vs `"Smyth"` → `"Smi"`/`"Smy"`) | PostgreSQL 12+, many others |
| **Prefix compression** | store common key prefix once per page | InnoDB (compressed), WiredTiger, SQL Server |
| **Deduplication** | store a duplicated key once with a *posting list* of TIDs | PostgreSQL 13+ (`deduplicate_items`) |
| **Bulk loading** | sort the keys, build leaves left-to-right, then upper levels → full pages, no splits | `CREATE INDEX`, InnoDB sorted index builds |
| **Fill factor** | leave room in pages for future inserts (default 90 for PG B-tree) | everywhere |
| **Pointer swizzling** | replace page IDs by memory pointers when cached | LeanStore, in-memory DBMSs |
| **Bw-Tree** | latch-free, delta records + mapping table | SQL Server Hekaton |
| **Skip scan** | use a multicolumn index even when the leading column is not constrained | Oracle, MySQL 8.0, **PostgreSQL 18** |

---

## 5. Index design in SQL

### Clustered vs. secondary

- **InnoDB / SQL Server clustered index / SQLite rowid tables**: rows are stored *in* the
  primary-key B+Tree. Secondary indexes store **the primary key**, so a secondary lookup
  is two tree traversals (*bookmark lookup*).
- **PostgreSQL / Oracle heap tables**: every index (including the PK) is secondary and
  stores the **TID**. `CLUSTER` re-sorts the heap once, but it isn't maintained.

### Composite indexes and the leftmost-prefix rule

An index on `(country, city, created_at)` is sorted by `country`, then `city`, then time.
It serves `WHERE country = ?`, `WHERE country = ? AND city = ?`, and
`WHERE country = ? AND city = ? ORDER BY created_at` (no sort needed). Traditionally it does
*not* help `WHERE city = ?` — unless the DBMS supports **skip scan**.

**Rule of thumb** (Winand, *SQL Performance Explained*): put **equality** columns first,
**range** columns last.

### Covering indexes and index-only scans

```sql
CREATE INDEX orders_cust_inc ON orders (customer_id) INCLUDE (total);
-- Can be answered from the index alone when the visibility map says the heap page is all-visible:
SELECT customer_id, sum(total) FROM orders WHERE customer_id BETWEEN 100 AND 200 GROUP BY 1;
```

### Partial and expression indexes

```sql
CREATE INDEX ON orders (created_at) WHERE status = 'pending';   -- small, hot subset
CREATE INDEX ON users (lower(email));                          -- WHERE lower(email) = …
```

### When is an index *not* used?

Low selectivity (the optimizer prefers a sequential scan above a few percent of rows),
functions on the column, implicit casts, leading-wildcard `LIKE '%x'`, stale statistics —
see Chapter 07.

---

## 6. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/04-btree-indexes.sql
```

The [lab](../../labs/04-btree-indexes.sql) will:

1. inspect the metapage, root, internal and leaf pages of a real index with `bt_*` functions;
2. follow a key from the root to the heap tuple by hand;
3. compare **sequential vs. random** key insertion (index size, page fill, leaf count);
4. measure **deduplication** on a low-cardinality column;
5. see **index-only scans**, **covering** (`INCLUDE`) and **partial** indexes;
6. demonstrate the **leftmost-prefix rule** and PostgreSQL 18 **skip scan**.

## 7. Exercises

1. An 8 KiB page, 8-byte keys, 6-byte TIDs, 8-byte index tuple header and 4-byte line pointers:
   estimate fan-out and the height of an index on 500 M rows. Check with `bt_metap()` on a big table.
2. Why do B+Tree leaves need *sibling* pointers but a B-tree's do not strictly need them?
3. Using `pgstatindex()`, compare `avg_leaf_density` of a UUIDv4 and a UUIDv7 primary key after 1 M inserts.
4. Explain why `WHERE a = 1 ORDER BY b LIMIT 10` is fast with an index on `(a, b)` but not on `(b, a)`.

## 8. Further reading

- R. Bayer, E. McCreight — **Organization and Maintenance of Large Ordered Indexes**, *Acta Informatica* 1, 1972.
- D. Comer — **The Ubiquitous B-Tree**, *ACM Computing Surveys* 11(2), 1979.
- P. Lehman, S. B. Yao — **Efficient Locking for Concurrent Operations on B-Trees**, ACM TODS 6(4), 1981.
- G. Graefe — **Modern B-Tree Techniques**, *Foundations and Trends in Databases* 3(4), 2011. *(The definitive survey.)*
- G. Graefe — **A Survey of B-Tree Locking Techniques**, ACM TODS 35(3), 2010.
- J. Levandoski, D. Lomet, S. Sengupta — **The Bw-Tree: A B-tree for New Hardware Platforms**, ICDE 2013.
- A. Petrov — **Database Internals**, Ch. 2 *B-Tree Basics*, Ch. 4 *Implementing B-Trees*, Ch. 6 *B-Tree Variants*.
- M. Winand — **SQL Performance Explained** (2012) and [use-the-index-luke.com](https://use-the-index-luke.com/).
- PostgreSQL source — [`src/backend/access/nbtree/README`](https://github.com/postgres/postgres/blob/master/src/backend/access/nbtree/README).
- PostgreSQL docs — [B-Tree Indexes](https://www.postgresql.org/docs/current/btree.html), [Index-Only Scans](https://www.postgresql.org/docs/current/indexes-index-only-scans.html).
- CMU 15-445 — Lectures *Indexes & Filters*, *Index Concurrency Control*; Project #2 *B+Tree*.
