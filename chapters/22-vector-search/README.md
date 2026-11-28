# 22 — Vector Search & Similarity Indexes

> **Part III: Advanced Topics.** Based on CMU 15-721 (recent offerings' *vector databases* material), the CMU Database Group
> *Vector Databases* seminar series, Stanford CS 245, and the research literature below.
> **Assumes:** GiST / R-tree-style indexes ([Ch. 05](../05-lsm-and-other-indexes/README.md)), quantization and compression ideas
> ([Ch. 14](../14-columnar-storage-and-compression/README.md)), learned components in DBMSs ([Ch. 17 §7](../17-advanced-query-optimization/README.md), [Ch. 18 §3](../18-adaptive-and-learned-indexes/README.md)). Not repeated here.

## Learning goals

- Explain **embeddings** and **similarity metrics** (L2, inner product, cosine) and why exact k-NN does not scale.
- Understand the **curse of dimensionality**: why R-trees and k-d trees break down above ~10–20 dimensions.
- Explain the main **approximate nearest neighbour (ANN)** families: **IVF** (clustering), **PQ / SQ / binary quantization**, **graphs (HNSW, DiskANN/Vamana)**, and **LSH**.
- Reason about the **recall vs latency vs memory** trade-off and the tuning knobs (`nlist`, `nprobe`, `M`, `ef_search`).
- Handle **filtered** and **hybrid** (keyword + vector) search, and compare dedicated vector databases with vector support inside a DBMS (pgvector).

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. IVF search**

```mermaid
flowchart TD
    Q(["query vector"]) --> CENT["compare with the 100 centroids<br/>(k-means, built offline)"]
    CENT --> TOP["pick the nprobe nearest cells"]
    TOP --> SCAN["scan only those cells' vectors<br/>(e.g. 4.6% of all vectors)"]
    SCAN --> RANK["exact distance, keep top k"]
    RANK --> OUT(["k nearest neighbours<br/>recall depends on nprobe"])
```

**2. HNSW: greedy search, layer by layer**

```mermaid
flowchart TD
    E(["entry point, top layer"]) --> L2["Layer 2: few nodes, long links<br/>greedy walk toward the query"]
    L2 -->|"closest node found:<br/>go down"| L1["Layer 1: more nodes<br/>continue the greedy walk"]
    L1 -->|"go down"| L0["Layer 0: every vector, M links each<br/>beam search with ef_search candidates"]
    L0 --> OUT(["top k results"])
```

**3. Picking an approximate nearest-neighbour index**

```mermaid
flowchart TD
    S(["vectors to search"]) --> SIZE{"fits in RAM<br/>with a graph?"}
    SIZE -->|"yes"| LAT{"lowest latency,<br/>high recall?"}
    LAT -->|"yes"| HNSW["HNSW"]
    LAT -->|"cheaper build,<br/>less memory"| IVF["IVF (IVFFlat)"]
    SIZE -->|"no"| BIG{"billions of vectors?"}
    BIG -->|"on one machine with SSD"| DANN["DiskANN: graph on SSD,<br/>PQ codes in RAM"]
    BIG -->|"compress aggressively"| IVFPQ["IVF-PQ or binary quantization<br/>+ exact re-ranking"]
    S --> FILT{"heavy metadata filters?"}
    FILT -->|"yes"| FAW["filter-aware index (ACORN,<br/>Filtered-DiskANN) or partition by the filter"]
```

---

## 1. Embeddings and similarity

A model maps text, images or users to **dense vectors** (typically 384–3072 dimensions) such that semantic similarity ≈ geometric proximity.
A query finds the **k nearest neighbours** of the query vector:

| Metric | Formula | Notes |
|--------|---------|-------|
| Euclidean (L2) | ‖x − y‖₂ | — |
| Inner product | −x·y (as a distance) | maximum inner product search (MIPS); recommendation models |
| Cosine | 1 − x·y / (‖x‖‖y‖) | = L2 on **normalized** vectors, so most systems normalize and use L2/IP |

Exact k-NN is a full scan: `n · d` multiply-adds per query. For 100 M vectors × 768 dimensions that is ~77 G FLOPs and ~300 GB of float32 per query.

---

## 2. Why classic spatial indexes fail

R-trees, k-d trees and GiST (Chapter 05) prune by bounding regions. As dimensionality grows:

- distances **concentrate**: the nearest and farthest points become almost equally far (Beyer et al., ICDT 1999, *When Is "Nearest Neighbor" Meaningful?*);
- bounding boxes overlap almost everywhere, so a tree search **visits most nodes**: worse than a scan, because it adds random I/O
  (Weber, Schek, Blott, VLDB 1998 showed that beyond ~10 dimensions a sequential scan, or the compressed *VA-file*, wins).

The way out is to give up exactness: **ANN** returns *most* of the true neighbours (**recall@k**) much faster.

---

## 3. ANN index families

### Inverted file (IVF)

Cluster the vectors with **k-means** into `nlist` cells (Voronoi partitions), with each vector stored in its centroid's list.
A query compares itself with the centroids, scans only the `nprobe` closest lists, and ranks those candidates.
More `nprobe` gives higher recall at more cost. It is simple, memory-efficient and fast to build; vectors near cell borders are the source of missed neighbours.

### Quantization: compress the vectors

| Method | Idea | Size for d = 768 |
|--------|------|-----------------:|
| float32 | — | 3072 B |
| **Scalar quantization** (SQ8, `halfvec`) | each dimension → int8 / float16 | 768 B / 1536 B |
| **Binary quantization** | keep the sign of each dimension; compare with **Hamming distance** (`popcount(a XOR b)`) | 96 B |
| **Product quantization** (PQ; Jégou, Douze, Schmid, TPAMI 2011) | split into `m` sub-vectors, k-means each into 256 centroids, store `m` one-byte codes; distances via **lookup tables** (ADC) | m = 96 → 96 B |
| OPQ, ScaNN's anisotropic quantization (Guo et al., ICML 2020), RaBitQ (Gao & Long, SIGMOD 2024) | rotate or learn the quantizer to reduce error; RaBitQ gives error bounds | — |

Quantized search is always followed by **re-ranking**: take the top candidates by approximate distance, then recompute exact distances on the full vectors.
**IVF-PQ** (FAISS, Johnson, Douze, Jégou, 2017/2019) combines both and is the workhorse for billion-scale search.

### Proximity graphs

- **HNSW** (Malkov & Yashunin, TPAMI 2018): a multi-layer **navigable small-world graph**. The top layers are sparse long-range "express lanes", and the bottom layer contains
  every vector linked to ~`M` neighbours. Search is greedy: start at the top entry point, walk towards the query, descend a layer, and repeat, keeping a
  candidate list of size `ef_search`. It has excellent recall/latency, but needs memory for the graph (~`M`·2·4 bytes per vector), is slow to build, and deletes are hard.
- **DiskANN / Vamana** (Subramanya et al., NeurIPS 2019): a single-layer graph with **α-pruning** that keeps long edges. The graph and full vectors live on **SSD**
  and compressed PQ vectors live in RAM, which serves billion-point indexes from one machine. **FreshDiskANN** adds streaming updates.
- **LSH** (Indyk & Motwani, STOC 1998): random hash functions that collide for close vectors. It has theoretical guarantees but is usually beaten in practice by graphs and IVF.

### Benchmarks

**ann-benchmarks** (Aumüller, Bernhardsson, Faithfull, 2020) and **big-ann-benchmarks** (NeurIPS 2021/2023) plot **recall vs queries/second**.
Graph indexes dominate in memory; IVF-PQ and DiskANN dominate at billion scale under memory limits.

---

## 4. Vector search inside a database

| Concern | What happens |
|---------|--------------|
| **Filtered search** (`WHERE tenant = 7 ORDER BY v <-> q LIMIT 10`) | **post-filtering** an ANN result may return fewer than k rows; **pre-filtering** forces a scan. Solutions: filter-aware graphs (Filtered-DiskANN, ACORN, Patel et al., SIGMOD 2024), partitioning by the filter column, pgvector's **iterative index scans** |
| **Hybrid search** | combine BM25 / full-text (Chapter 05 GIN) and vector scores; **Reciprocal Rank Fusion** (Cormack et al., SIGIR 2009) is the common merge |
| **Transactions & freshness** | an in-DBMS index is updated transactionally and is MVCC-visible, while separate vector stores are usually eventually consistent |
| **Cost-based planning** | the optimizer must pick ANN index vs exact scan vs filter-first, and needs selectivity estimates for vector predicates |

Systems: **pgvector** (PostgreSQL extension: `vector`, `halfvec`, `bit`, `sparsevec` types; IVFFlat and HNSW indexes), pgvectorscale (StreamingDiskANN),
Milvus (Wang et al., SIGMOD 2021), Weaviate, Qdrant, Pinecone, LanceDB (columnar Lance format), Elasticsearch/OpenSearch, and the vector features of Oracle,
SQL Server, MongoDB, Redis, DuckDB (`vss`) and ClickHouse. *Survey of Vector Database Management Systems* (Pan, Wang, Li, VLDB Journal 2024) maps the space.

```sql
-- pgvector (not installed in this lab's image; shown for reference)
CREATE EXTENSION vector;
CREATE TABLE docs (id bigserial PRIMARY KEY, body text, embedding vector(768));
CREATE INDEX ON docs USING hnsw (embedding vector_cosine_ops) WITH (m = 16, ef_construction = 64);
SET hnsw.ef_search = 100;
SELECT id FROM docs ORDER BY embedding <=> $1 LIMIT 10;
```

---

## 5. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/22-vector-search.sql
```

The [lab](../../labs/22-vector-search.sql) uses only PostgreSQL contrib (`cube`, which supports up to 100 dimensions with a GiST k-NN index), so it runs in the stock image:

1. generate 50 000 clustered 32-dimensional embeddings and 20 query vectors; compute **exact** k-NN as ground truth;
2. show the **curse of dimensionality**: an exact GiST k-NN search reads ~20 pages in 2-D, ~10 % of the index on clustered 32-D data,
   and the **entire index** (more than a sequential scan) on uniform 32-D data. Real embeddings are clustered, which is what ANN methods exploit;
3. build an **IVF index in SQL** (k-means with 100 centroids) and plot **recall@10 vs `nprobe`** and the fraction of vectors scanned;
4. apply **binary quantization** (32 bits per vector, Hamming distance with `bit_count`) and **re-ranking**, and measure recall vs candidate count;
5. compare memory: float32 vs SQ8 vs binary per vector.

## 6. Exercises

1. Prove that ranking by cosine similarity equals ranking by L2 distance when all vectors are normalized.
2. With `nlist = 4096` and `nprobe = 32` on 100 M vectors, roughly what fraction of vectors does an IVF query scan? What limits recall?
3. Compute the HNSW graph memory for 100 M vectors with `M = 32` (bottom layer only, 4-byte IDs). Compare with the float32 vectors at d = 768.
4. A tenant filter keeps 0.1 % of rows. Why does post-filtering an HNSW result fail, and what are two fixes?
5. Why must quantized search re-rank with exact distances, and how many candidates should it re-rank?

## 7. Further reading

- R. Weber, H.-J. Schek, S. Blott — **A Quantitative Analysis and Performance Study for Similarity-Search Methods in High-Dimensional Spaces**, VLDB 1998.
- K. Beyer et al. — **When Is "Nearest Neighbor" Meaningful?**, ICDT 1999.
- P. Indyk, R. Motwani — **Approximate Nearest Neighbors: Towards Removing the Curse of Dimensionality**, STOC 1998.
- H. Jégou, M. Douze, C. Schmid — **Product Quantization for Nearest Neighbor Search**, IEEE TPAMI 33(1), 2011.
- J. Johnson, M. Douze, H. Jégou — **Billion-scale Similarity Search with GPUs** (FAISS), IEEE Trans. Big Data, 2019.
- Y. Malkov, D. Yashunin — **Efficient and Robust Approximate Nearest Neighbor Search Using Hierarchical Navigable Small World Graphs**, IEEE TPAMI 2018.
- S. J. Subramanya et al. — **DiskANN: Fast Accurate Billion-point Nearest Neighbor Search on a Single Node**, NeurIPS 2019.
- R. Guo et al. — **Accelerating Large-Scale Inference with Anisotropic Vector Quantization** (ScaNN), ICML 2020.
- J. Gao, C. Long — **RaBitQ: Quantizing High-Dimensional Vectors with a Theoretical Error Bound**, SIGMOD 2024.
- L. Patel, P. Kraft, C. Guestrin, M. Zaharia — **ACORN: Performant and Predicate-Agnostic Search Over Vector Embeddings and Structured Data**, SIGMOD 2024.
- J. Wang et al. — **Milvus: A Purpose-Built Vector Data Management System**, SIGMOD 2021.
- J. J. Pan, J. Wang, G. Li — **Survey of Vector Database Management Systems**, VLDB Journal 33, 2024.
- M. Aumüller, E. Bernhardsson, A. Faithfull — **ANN-Benchmarks**, Information Systems 87, 2020.
- G. Cormack, C. Clarke, S. Büttcher — **Reciprocal Rank Fusion Outperforms Condorcet and Individual Rank Learning Methods**, SIGIR 2009.
- pgvector — [github.com/pgvector/pgvector](https://github.com/pgvector/pgvector) (IVFFlat, HNSW, iterative index scans, quantized types).
