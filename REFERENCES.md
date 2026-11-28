# References

An annotated bibliography for the whole repository. ⭐ marks the sources to read first.
The chapter column says where each one is used.

---

## 1. Books

### Database internals & storage engines

| | Book | Notes | Ch. |
|-|------|-------|-----|
| ⭐ | **Alex Petrov**, *Database Internals: A Deep Dive into How Distributed Data Systems Work*, O'Reilly, 2019. ISBN 978-1-492-04034-7 | Part I: B-Trees, file formats, recovery, LSM-trees. Part II: failure detection, replication, consensus. The closest match to this repo. | 01–05, 09–11 |
| ⭐ | **Martin Kleppmann, Chris Riccomini**, *Designing Data-Intensive Applications*, 2nd ed., O'Reilly, 2026. ISBN 978-1-098-11906-5 | Storage & retrieval, encoding, replication, sharding, transactions, consensus. The best book on *why* systems are designed as they are. (1st ed. 2017 by Kleppmann alone is still excellent.) | 05, 08, 11 |
| | **Hironobu Suzuki**, *The Internals of PostgreSQL*, online book, [interdb.jp/pg](https://www.interdb.jp/pg/) | Free, diagram-rich: heap, MVCC, VACUUM, buffer manager, WAL, planner. | 02, 03, 07, 09, 10 |
| ⭐ | **Egor Rogov**, *PostgreSQL 14 Internals*, Postgres Professional, 2023 ([free PDF](https://postgrespro.com/community/books/internals)) | The deepest book on PostgreSQL internals: isolation & MVCC, buffer cache & WAL, locks, query execution, index types. | 02, 03, 05, 06, 09, 10 |
| | **Hans-Jürgen Schönig**, *Mastering PostgreSQL* (latest ed.), Packt | Operations-oriented complement. | 09, 11 |
| | **Jeremy Cole**, [InnoDB internals blog series](https://blog.jcole.us/innodb/) | Page, record and B+Tree format of InnoDB, with diagrams. | 02, 04, 13 |
| | **Silvia Botros, Jeremy Tinley**, *High Performance MySQL*, 4th ed., O'Reilly, 2021 (3rd ed.: Schwartz, Zaitsev, Tkachenko, 2012) | InnoDB buffer pool, redo, locking and schema design in practice. | 13 |
| | **Jiang Chengyao (姜承尧)**, *MySQL技术内幕: InnoDB存储引擎* (*MySQL Internals: InnoDB Storage Engine*), 2nd ed., 2013 | Source-level walkthrough of InnoDB. | 13 |
| | **Sibsankar Haldar**, *SQLite Database System: Design and Implementation*, 2nd ed., 2015 | Source-level walkthrough of SQLite's pager, b-tree and VDBE. | 12 |
| | **Jay A. Kreibich**, *Using SQLite*, O'Reilly, 2010 | Practical SQLite, including transactions and the type system. | 12 |

### Textbooks

| | Book | Notes | Ch. |
|-|------|-------|-----|
| ⭐ | **Abraham Silberschatz, Henry F. Korth, S. Sudarshan**, *Database System Concepts*, 7th ed., McGraw-Hill, 2019 | The standard university textbook; storage, indexing, query processing/optimization, transactions, concurrency, recovery, distributed DBs. [db-book.com](https://www.db-book.com/) | all |
| | **Raghu Ramakrishnan, Johannes Gehrke**, *Database Management Systems*, 3rd ed., McGraw-Hill, 2003 | Excellent on storage, external sorting, join algorithms, cost formulas. | 02, 04, 06, 07 |
| | **Hector Garcia-Molina, Jeffrey D. Ullman, Jennifer Widom**, *Database Systems: The Complete Book*, 2nd ed., Pearson, 2008 | Implementation-oriented half: storage, indexes, query execution, recovery. | 02–07, 10 |

### Transactions, concurrency & recovery

| | Book | Notes | Ch. |
|-|------|-------|-----|
| ⭐ | **Jim Gray, Andreas Reuter**, *Transaction Processing: Concepts and Techniques*, Morgan Kaufmann, 1992 | The bible of transaction processing: locking, logging, recovery, TP monitors. | 08–10 |
| | **Philip A. Bernstein, Vassos Hadzilacos, Nathan Goodman**, *Concurrency Control and Recovery in Database Systems*, Addison-Wesley, 1987 ([free](https://www.microsoft.com/en-us/research/people/philbe/book/)) | Rigorous serializability theory, 2PL, T/O, MVCC, recovery. | 08–10 |
| | **Gerhard Weikum, Gottfried Vossen**, *Transactional Information Systems*, Morgan Kaufmann, 2001 | Formal and comprehensive; the reference for theory. | 08–10 |
| | **Philip A. Bernstein, Eric Newcomer**, *Principles of Transaction Processing*, 2nd ed., Morgan Kaufmann, 2009 | Practical, systems-level view. | 08, 11 |

### Surveys and monographs

| | Work | Ch. |
|-|------|-----|
| ⭐ | **J. M. Hellerstein, M. Stonebraker, J. Hamilton**, *Architecture of a Database System*, Foundations and Trends in Databases 1(2), 2007 | 01 |
| ⭐ | **P. Bailis, J. M. Hellerstein, M. Stonebraker (eds.)**, *Readings in Database Systems* ("Red Book"), 5th ed., 2015, [redbook.io](http://www.redbook.io/) | all |
| | **G. Graefe**, *Modern B-Tree Techniques*, Foundations and Trends in Databases 3(4), 2011 | 04 |
| | **D. Abadi, P. Boncz, S. Harizopoulos, S. Idreos, S. Madden**, *The Design and Implementation of Modern Column-Oriented Database Systems*, FnT DB 5(3), 2013 | 02, 06 |
| | **C. Luo, M. Carey**, *LSM-based Storage Techniques: A Survey*, VLDB Journal 29, 2020 | 05 |

### SQL performance

| Book | Ch. |
|------|-----|
| **Markus Winand**, *SQL Performance Explained*, 2012, and [use-the-index-luke.com](https://use-the-index-luke.com/) | 04, 07 |
| **Bill Karwin**, *SQL Antipatterns, Volume 1*, Pragmatic Bookshelf, 2022 | 04, 08 |

---

## 2. Papers (chronological)

### Foundations & storage
- E. F. Codd. *A Relational Model of Data for Large Shared Data Banks.* CACM 13(6), 1970.
- B. H. Bloom. *Space/Time Trade-offs in Hash Coding with Allowable Errors.* CACM 13(7), 1970. (05)
- R. Bayer, E. McCreight. *Organization and Maintenance of Large Ordered Indexes.* Acta Informatica 1, 1972. (04)
- D. Comer. *The Ubiquitous B-Tree.* ACM Computing Surveys 11(2), 1979. (04)
- M. Astrahan et al. *System R: Relational Approach to Database Management.* ACM TODS 1(2), 1976. (01)
- W. Effelsberg, T. Härder. *Principles of Database Buffer Management.* ACM TODS 9(4), 1984. (03)
- P. Lehman, S. B. Yao. *Efficient Locking for Concurrent Operations on B-Trees.* ACM TODS 6(4), 1981. (04)
- W. Pugh. *Skip Lists: A Probabilistic Alternative to Balanced Trees.* CACM 33(6), 1990. (05)
- E. O'Neil, P. O'Neil, G. Weikum. *The LRU-K Page Replacement Algorithm for Database Disk Buffering.* SIGMOD 1993. (03)
- T. Johnson, D. Shasha. *2Q: A Low Overhead High Performance Buffer Management Replacement Algorithm.* VLDB 1994. (03)
- J. M. Hellerstein, J. Naughton, A. Pfeffer. *Generalized Search Trees for Database Systems.* VLDB 1995. (05)
- ⭐ P. O'Neil, E. Cheng, D. Gawlick, E. O'Neil. *The Log-Structured Merge-Tree (LSM-Tree).* Acta Informatica 33, 1996. (05)
- A. Ailamaki, D. DeWitt, M. Hill, M. Skounakis. *Weaving Relations for Cache Performance* (PAX). VLDB 2001. (02)
- N. Megiddo, D. Modha. *ARC: A Self-Tuning, Low Overhead Replacement Cache.* FAST 2003. (03)
- M. Stonebraker et al. *C-Store: A Column-oriented DBMS.* VLDB 2005. (02)
- D. Abadi, S. Madden, N. Hachem. *Column-Stores vs. Row-Stores: How Different Are They Really?* SIGMOD 2008. (02)
- J. Levandoski, D. Lomet, S. Sengupta. *The Bw-Tree: A B-tree for New Hardware Platforms.* ICDE 2013. (04)
- V. Leis, A. Kemper, T. Neumann. *The Adaptive Radix Tree.* ICDE 2013. (05)
- M. Athanassoulis et al. *Designing Access Methods: The RUM Conjecture.* EDBT 2016. (01, 05)
- N. Dayan, M. Athanassoulis, S. Idreos. *Monkey: Optimal Navigable Key-Value Store.* SIGMOD 2017. (05)
- T. Kraska et al. *The Case for Learned Index Structures.* SIGMOD 2018. (05)
- V. Leis et al. *LeanStore: In-Memory Data Management Beyond Main Memory.* ICDE 2018. (03)
- N. Dayan, S. Idreos. *Dostoevsky.* SIGMOD 2018. (05)
- Y. Matsunobu, S. Dong, H. Lee. *MyRocks: LSM-Tree Database Storage Engine Serving Facebook's Social Graph.* VLDB 2020. (05)
- A. Crotty, V. Leis, A. Pavlo. *Are You Sure You Want to Use MMAP in Your Database Management System?* CIDR 2022. (03)
- K. P. Gaffney, M. Prammer, L. Brasfield, D. R. Hipp, D. Kennedy, J. M. Patel. *SQLite: Past, Present, and Future.* VLDB 2022. (12)
- M. Stonebraker, A. Pavlo. *What Goes Around Comes Around… And Around…* SIGMOD Record 53(2), 2024. (01)

### Query processing & optimization
- ⭐ P. Selinger et al. *Access Path Selection in a Relational Database Management System.* SIGMOD 1979. (07)
- D. DeWitt et al. *Implementation Techniques for Main Memory Database Systems.* SIGMOD 1984. (06)
- Y. Ioannidis, S. Christodoulakis. *On the Propagation of Errors in the Size of Join Results.* SIGMOD 1991. (07)
- ⭐ G. Graefe. *Query Evaluation Techniques for Large Databases.* ACM Computing Surveys 25(2), 1993. (06)
- G. Graefe. *Volcano: An Extensible and Parallel Query Evaluation System.* IEEE TKDE 6(1), 1994. (06)
- G. Graefe. *The Cascades Framework for Query Optimization.* IEEE Data Eng. Bull. 18(3), 1995. (07)
- Y. Ioannidis. *Query Optimization.* ACM Computing Surveys 28(1), 1996. (07)
- S. Chaudhuri. *An Overview of Query Optimization in Relational Systems.* PODS 1998. (07)
- P. Boncz, M. Zukowski, N. Nes. *MonetDB/X100: Hyper-Pipelining Query Execution.* CIDR 2005. (06)
- T. Neumann. *Efficiently Compiling Efficient Query Plans for Modern Hardware.* VLDB 2011. (06)
- V. Leis et al. *Morsel-Driven Parallelism.* SIGMOD 2014. (06)
- ⭐ V. Leis et al. *How Good Are Query Optimizers, Really?* VLDB 2015. (07)
- T. Kersten et al. *Everything You Always Wanted to Know About Compiled and Vectorized Queries But Were Afraid to Ask.* VLDB 2018. (06)
- T. Neumann, B. Radke. *Adaptive Optimization of Very Large Join Queries.* SIGMOD 2018. (07)

### Transactions, concurrency control & recovery
- J. Gray, R. Lorie, G. Putzolu, I. Traiger. *Granularity of Locks and Degrees of Consistency in a Shared Data Base.* 1976. (09)
- K. P. Eswaran, J. Gray, R. Lorie, I. Traiger. *The Notions of Consistency and Predicate Locks in a Database System.* CACM 19(11), 1976. (08, 09)
- H. T. Kung, J. Robinson. *On Optimistic Methods for Concurrency Control.* ACM TODS 6(2), 1981. (09)
- P. Bernstein, N. Goodman. *Multiversion Concurrency Control: Theory and Algorithms.* ACM TODS 8(4), 1983. (09)
- T. Härder, A. Reuter. *Principles of Transaction-Oriented Database Recovery.* ACM Computing Surveys 15(4), 1983. (08, 10)
- ⭐ C. Mohan et al. *ARIES: A Transaction Recovery Method Supporting Fine-Granularity Locking and Partial Rollbacks Using Write-Ahead Logging.* ACM TODS 17(1), 1992. (10)
- ⭐ H. Berenson et al. *A Critique of ANSI SQL Isolation Levels.* SIGMOD 1995. (08)
- A. Adya. *Weak Consistency: A Generalized Theory and Optimistic Implementations for Distributed Transactions.* PhD thesis, MIT, 1999. (08)
- A. Fekete et al. *Making Snapshot Isolation Serializable.* ACM TODS 30(2), 2005. (09)
- M. Cahill, U. Röhm, A. Fekete. *Serializable Isolation for Snapshot Databases.* SIGMOD 2008. (08, 09)
- G. Graefe. *A Survey of B-Tree Locking Techniques.* ACM TODS 35(3), 2010. (03, 04)
- D. Ports, K. Grittner. *Serializable Snapshot Isolation in PostgreSQL.* VLDB 2012. (08, 09)
- P. Bailis et al. *Highly Available Transactions: Virtues and Limitations.* VLDB 2014. (08)
- T. Wang, R. Johnson. *Scalable Logging through Emerging Non-Volatile Memory.* VLDB 2014. (10)
- ⭐ Y. Wu, J. Arulraj, J. Lin, R. Xian, A. Pavlo. *An Empirical Evaluation of In-Memory Multi-Version Concurrency Control.* VLDB 2017. (09)
- A. Verbitski et al. *Amazon Aurora: Design Considerations for High Throughput Cloud-Native Relational Databases.* SIGMOD 2017. (10, 11)

### Distributed systems
- L. Lamport. *Time, Clocks, and the Ordering of Events in a Distributed System.* CACM 21(7), 1978. (11)
- M. Fischer, N. Lynch, M. Paterson. *Impossibility of Distributed Consensus with One Faulty Process.* JACM 32(2), 1985. (11)
- M. Herlihy, J. Wing. *Linearizability: A Correctness Condition for Concurrent Objects.* ACM TOPLAS 12(3), 1990. (11)
- F. Schneider. *Implementing Fault-Tolerant Services Using the State Machine Approach.* ACM Computing Surveys 22(4), 1990. (11)
- D. Karger et al. *Consistent Hashing and Random Trees.* STOC 1997. (11)
- L. Lamport. *The Part-Time Parliament.* ACM TOCS 16(2), 1998; *Paxos Made Simple*, 2001. (11)
- S. Gilbert, N. Lynch. *Brewer's Conjecture and the Feasibility of Consistent, Available, Partition-Tolerant Web Services.* SIGACT News 33(2), 2002. (11)
- F. Chang et al. *Bigtable: A Distributed Storage System for Structured Data.* OSDI 2006. (05, 11)
- ⭐ G. DeCandia et al. *Dynamo: Amazon's Highly Available Key-value Store.* SOSP 2007. (11)
- D. Peng, F. Dabek. *Large-scale Incremental Processing Using Distributed Transactions and Notifications* (Percolator). OSDI 2010. (11)
- D. Abadi. *Consistency Tradeoffs in Modern Distributed Database System Design* (PACELC). IEEE Computer 45(2), 2012. (11)
- ⭐ J. Corbett et al. *Spanner: Google's Globally-Distributed Database.* OSDI 2012. (11)
- A. Thomson et al. *Calvin: Fast Distributed Transactions for Partitioned Database Systems.* SIGMOD 2012. (11)
- ⭐ D. Ongaro, J. Ousterhout. *In Search of an Understandable Consensus Algorithm* (Raft). USENIX ATC 2014. (11)
- R. Taft et al. *CockroachDB: The Resilient Geo-Distributed SQL Database.* SIGMOD 2020. (11)

---

## 3. Courses & lectures

The full list of advanced courses (TUM, BU, Harvard, Wisconsin, Berkeley, Stanford, EPFL, Edinburgh) and the chapters that cover each one
is in **[COURSES.md](COURSES.md)**.

| | Course | Link |
|-|--------|------|
| ⭐ | **CMU 15-445/645 Intro to Database Systems** (Andy Pavlo): lectures on YouTube, BusTub projects (buffer pool, B+Tree, executors, concurrency control) | [15445.courses.cs.cmu.edu](https://15445.courses.cs.cmu.edu/) |
| | **CMU 15-721 Advanced Database Systems**: in-memory/OLAP engines, MVCC, vectorization, compilation, optimizers | [15721.courses.cs.cmu.edu](https://15721.courses.cs.cmu.edu/) |
| | **UC Berkeley CS186 Introduction to Database Systems**: notes and RookieDB projects | [cs186berkeley.net](https://cs186berkeley.net/) |
| | **MIT 6.5830 / 6.830 Database Systems** | [dsg.csail.mit.edu/6.5830](http://dsg.csail.mit.edu/6.5830/) |
| | **MIT 6.5840 / 6.824 Distributed Systems**: Raft labs | [pdos.csail.mit.edu/6.824](https://pdos.csail.mit.edu/6.824/) |
| | **CMU Database Group YouTube channel**: courses plus the "Databases" seminar series with talks by engineers of real systems | [youtube.com/@CMUDatabaseGroup](https://www.youtube.com/@CMUDatabaseGroup) |

---

## 4. Official documentation & source code

| System | Resource |
|--------|----------|
| PostgreSQL | [Internals chapter](https://www.postgresql.org/docs/current/internals.html) · [Storage](https://www.postgresql.org/docs/current/storage.html) · [MVCC](https://www.postgresql.org/docs/current/mvcc.html) · [WAL](https://www.postgresql.org/docs/current/wal.html) · [Planner statistics](https://www.postgresql.org/docs/current/planner-stats.html) |
| PostgreSQL source READMEs | [`nbtree/README`](https://github.com/postgres/postgres/blob/master/src/backend/access/nbtree/README) · [`buffer/README`](https://github.com/postgres/postgres/blob/master/src/backend/storage/buffer/README) · [`heap/README.HOT`](https://github.com/postgres/postgres/blob/master/src/backend/access/heap/README.HOT) · [`lmgr/README-SSI`](https://github.com/postgres/postgres/blob/master/src/backend/storage/lmgr/README-SSI) · [`transam/README`](https://github.com/postgres/postgres/blob/master/src/backend/access/transam/README) · [`optimizer/README`](https://github.com/postgres/postgres/blob/master/src/backend/optimizer/README) |
| MySQL InnoDB | [InnoDB Architecture](https://dev.mysql.com/doc/refman/8.4/en/innodb-architecture.html) · [Locking](https://dev.mysql.com/doc/refman/8.4/en/innodb-locking.html) · [Redo log](https://dev.mysql.com/doc/refman/8.4/en/innodb-redo-log.html) |
| SQLite | [Architecture](https://www.sqlite.org/arch.html) · [File format](https://www.sqlite.org/fileformat2.html) · [Atomic commit](https://www.sqlite.org/atomiccommit.html) · [WAL mode](https://www.sqlite.org/wal.html) |
| RocksDB | [Wiki](https://github.com/facebook/rocksdb/wiki) (compaction, Bloom filters, tuning) |

---

## 5. Blogs, tools & communities

- **Jepsen** ([jepsen.io](https://jepsen.io/)): rigorous testing of distributed databases; the [consistency models map](https://jepsen.io/consistency).
- **Hermitage** ([github.com/ept/hermitage](https://github.com/ept/hermitage)): which anomalies each DBMS's isolation levels allow.
- **Andy Pavlo's yearly databases retrospective** ([cs.cmu.edu/~pavlo/blog](https://www.cs.cmu.edu/~pavlo/blog/)).
- **Murat Demirbas, *Metadata*** ([muratbuffalo.blogspot.com](https://muratbuffalo.blogspot.com/)): paper reviews on distributed systems and databases.
- **Database of Databases** ([dbdb.io](https://dbdb.io/)): a catalog of 1000+ DBMSs and their design choices.
- **explain.depesz.com** / **explain.dalibo.com**: visualize PostgreSQL `EXPLAIN` plans.
- **Use The Index, Luke!** ([use-the-index-luke.com](https://use-the-index-luke.com/)): indexing for developers.
