# Glossary

Short definitions of the terms used in this repository. The number in brackets is the chapter that covers it in depth.

| Term | Definition |
|------|------------|
| **ACID** | Atomicity, Consistency, Isolation, Durability: the guarantees of a transaction. [08] |
| **Access method** | The code that stores and retrieves tuples of a relation: heap, B+Tree, hash, GIN, BRIN … [02, 04, 05] |
| **ARIES** | The standard recovery algorithm: analysis, redo ("repeating history"), undo with CLRs. [10] |
| **Bitmap scan** | Collect matching TIDs from an index into a bitmap, then read each heap page once in physical order. [06] |
| **B-link tree** | A B+Tree whose nodes have a high key and a right-sibling link, so readers can recover from concurrent splits (Lehman & Yao). [04] |
| **Bloom filter** | Probabilistic set membership: "definitely not" or "probably yes". Used by LSM-trees to skip files. [05] |
| **BRIN** | Block Range INdex: per-range summaries (min/max) of physically ordered data; tiny and lossy. [05] |
| **Buffer pool** | The DBMS's in-memory cache of disk pages (`shared_buffers` in PostgreSQL). [03] |
| **CAP theorem** | During a network partition, a system must choose consistency (linearizability) or availability. [11] |
| **Cardinality estimation** | Predicting how many rows an operator will produce; the main source of bad plans. [07] |
| **Checkpoint** | Flushing dirty pages and recording a REDO point so crash recovery can start there. [10] |
| **CLOCK** | An approximation of LRU using a reference bit and a rotating hand; PostgreSQL uses a usage-count variant. [03] |
| **CLOG / pg_xact** | PostgreSQL's commit log: 2 bits of status per transaction ID. [09] |
| **CLR** | Compensation Log Record, written while undoing a change so that undo is never repeated. [10] |
| **Clustered index** | An index whose leaf level *is* the table (InnoDB, SQL Server); rows are stored in key order. [02, 04] |
| **Compaction** | Merging LSM-tree runs to remove obsolete versions and tombstones and bound read cost. [05] |
| **Consensus** | Getting a set of nodes to agree on a value or a log despite failures (Paxos, Raft). [11] |
| **Consistent hashing** | Placing nodes and keys on a hash ring so that adding a node moves only ~1/N of the keys. [11] |
| **Covering index** | An index containing all columns a query needs, allowing an index-only scan (`INCLUDE`). [04] |
| **ctid / TID** | A tuple's physical address: (block number, line pointer). [02] |
| **Deadlock** | A cycle of transactions each waiting for a lock held by the next. [09] |
| **Deduplication** | Storing a repeated B-tree key once with a posting list of TIDs (PG13+). [04] |
| **Dirty page** | A buffer modified in memory but not yet written to disk. [03] |
| **External merge sort** | Sorting data larger than memory: produce sorted runs, then k-way merge them. [06] |
| **Fan-out** | The number of children per B+Tree node; determines tree height. [04] |
| **Fill factor** | Percentage of a page filled on insert; the rest is reserved for updates. [02, 04, 09] |
| **Freezing** | Marking old tuples as visible to everyone so 32-bit XIDs can safely wrap around. [09] |
| **FSM** | Free Space Map: tracks free space per heap page for inserts. [02] |
| **Full-page write (FPI)** | Logging an entire page image on its first change after a checkpoint, to repair torn pages. [10] |
| **GIN** | Generalized Inverted Index: maps each element (word, array item, JSON key) to the rows containing it. [05] |
| **GiST** | Generalized Search Tree: a balanced tree framework for R-tree-like indexes (geometry, ranges). [05] |
| **Group commit** | Making many transactions durable with a single log flush. [10] |
| **Hash join** | Build a hash table on the smaller input, probe it with the larger; Grace/hybrid variants spill to disk. [06] |
| **Hint bits** | Cached commit status in a tuple header so visibility checks avoid CLOG lookups. [03, 09] |
| **Histogram (equi-depth)** | Bucket boundaries with equal row counts, used to estimate range predicates. [07] |
| **HOT update** | Heap-Only Tuple: an update that creates no new index entries (no indexed column changed, same page). [09] |
| **Index-only scan** | Answering a query from the index alone, checking the visibility map instead of the heap. [04] |
| **Isolation level** | The degree to which concurrent transactions are protected from each other's effects. [08] |
| **Latch** | A short-term lock protecting an in-memory structure (page, hash bucket), not visible to deadlock detection. [03, 04] |
| **Linearizability** | Single-object operations appear atomic and respect real-time order. [11] |
| **Lock (2PL)** | A transaction-duration logical lock; two-phase locking guarantees serializability. [09] |
| **Logical decoding** | Turning WAL into a stream of row changes (INSERT/UPDATE/DELETE) for replication and CDC. [11] |
| **LSM-tree** | Log-Structured Merge-tree: buffered in memory, flushed as immutable sorted runs, merged by compaction. [05] |
| **LSN** | Log Sequence Number: a position in the WAL; each page stores the LSN of its last change (pageLSN). [10] |
| **MCV list** | Most-common values and their frequencies, kept per column by `ANALYZE`. [07] |
| **Memtable** | The in-memory, sorted write buffer of an LSM-tree. [05] |
| **Merge join** | Joining two inputs sorted on the join key in one coordinated pass. [06] |
| **MVCC** | Multi-Version Concurrency Control: keep several row versions so readers use a snapshot and never block writers. [09] |
| **Nested loop join** | For each outer row, scan (or index-probe) the inner input. [06] |
| **NSM / DSM / PAX** | Row-store, column-store and hybrid (column-within-page) layouts. [02] |
| **OCC** | Optimistic concurrency control: execute, then validate for conflicts at commit. [09] |
| **Page / block** | The fixed-size unit of I/O and caching (8 KiB in PostgreSQL, 16 KiB in InnoDB). [02] |
| **Partition pruning** | Skipping partitions that cannot contain matching rows. [11] |
| **Phantom** | A row that appears in a repeated predicate read because another transaction inserted it. [08] |
| **Pin** | A reference count on a buffer that prevents its eviction while in use. [03] |
| **Raft** | A leader-based consensus algorithm with terms, elections and log replication. [11] |
| **Read / write / space amplification** | Extra work or space an index needs relative to the logical data; the RUM trade-off. [05] |
| **Replication slot** | A server-side cursor into the WAL that keeps WAL until a consumer has received it. [11] |
| **Ring buffer (buffer strategy)** | A small, recycled set of buffers for big scans/VACUUM so they don't flush the cache. [03] |
| **Selectivity** | The fraction of rows a predicate keeps. [07] |
| **Serializability** | The result equals some serial execution of the same transactions. [08] |
| **Skip scan** | Using a multicolumn B-tree when the leading column is unconstrained by probing each distinct prefix (PG18). [04] |
| **Slotted page** | Page layout with a slot (line pointer) array at the front and tuples packed from the end. [02] |
| **Snapshot** | The set of transactions whose effects a statement or transaction can see (`xmin:xmax:xip`). [09] |
| **Snapshot Isolation (SI)** | Each transaction reads a consistent snapshot; write-write conflicts abort; allows write skew. [08] |
| **SSI** | Serializable Snapshot Isolation: SI plus detection of dangerous rw-dependency structures. [08, 09] |
| **SSTable** | Sorted String Table: an immutable, sorted, indexed file in an LSM-tree. [05] |
| **STEAL / FORCE** | Buffer policies: may uncommitted pages be written (steal)? Must committed pages be written at commit (force)? [10] |
| **TOAST** | PostgreSQL's mechanism for compressing and storing large values out of line. [02] |
| **Tombstone** | A marker recording a delete in an append-only structure (LSM-tree). [05] |
| **Torn page** | A page only partially written during a crash. [10] |
| **Two-phase commit (2PC)** | Atomic commit across participants: prepare/vote, then commit/abort; blocking if the coordinator fails. [11] |
| **VACUUM** | Removes dead tuple versions, updates FSM/VM, freezes old XIDs. [09] |
| **Vectorized execution** | Operators process batches of values per call for CPU efficiency. [06] |
| **Visibility map (VM)** | Per-page bits: all-visible (enables index-only scans) and all-frozen. [02, 09] |
| **Volcano / iterator model** | Each operator implements `next()` and pulls one tuple at a time from its children. [06] |
| **WAL** | Write-Ahead Log: changes are logged durably before data pages are written. [10] |
| **Write skew** | Two transactions read overlapping data and write different rows, together violating an invariant. [08] |
| **xmin / xmax** | The inserting / deleting (or locking) transaction IDs stored in each PostgreSQL tuple header. [02, 09] |
| **xmin horizon** | The oldest XID any snapshot may still need; VACUUM cannot remove versions newer than it. [09] |
