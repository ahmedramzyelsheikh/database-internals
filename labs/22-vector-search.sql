-- =============================================================================
-- Lab 22 — Vector search with stock PostgreSQL: exact k-NN, the curse of
--          dimensionality, an IVF index in SQL, binary quantization + re-ranking
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/22-vector-search.sql
-- Uses contrib "cube" (n-dimensional points, <-> = Euclidean distance, GiST k-NN).
-- Takes ~1-2 minutes (k-means runs in SQL).
-- =============================================================================
\pset pager off
SET client_min_messages = warning;
SET max_parallel_workers_per_gather = 0;
CREATE EXTENSION IF NOT EXISTS cube;
SELECT setseed(0.22);

\echo '=== 1. 50 000 clustered 32-d embeddings + 20 queries; exact k-NN = ground truth ==='
DROP SCHEMA IF EXISTS vs CASCADE;
CREATE SCHEMA vs;

-- 64 cluster centres, then points = centre + gaussian noise (embeddings are clustered, not uniform)
CREATE TABLE vs.centres AS
SELECT c, array_agg(random_normal(0, 1) ORDER BY d) AS mu
FROM   generate_series(1, 64) c, generate_series(1, 32) d GROUP BY c;

CREATE TABLE vs.items AS
SELECT i AS id,
       cube((SELECT array_agg(mu[d] + random_normal(0, 0.35) ORDER BY d) FROM generate_series(1, 32) d)) AS v
FROM  (SELECT i, (SELECT mu FROM vs.centres WHERE c = 1 + (i * 7919) % 64) AS mu
       FROM generate_series(1, 50000) i) s;

CREATE TABLE vs.queries AS
SELECT q AS qid,
       cube((SELECT array_agg(mu[d] + random_normal(0, 0.35) ORDER BY d) FROM generate_series(1, 32) d)) AS v
FROM  (SELECT q, (SELECT mu FROM vs.centres WHERE c = 1 + (q * 31) % 64) AS mu
       FROM generate_series(1, 20) q) s;
ANALYZE vs.items, vs.queries;
SELECT count(*) AS vectors, (SELECT cube_dim(v) FROM vs.items LIMIT 1) AS dims FROM vs.items;

-- Exact top-10 for every query by brute force (a full scan per query)
CREATE TABLE vs.truth AS
SELECT q.qid, nn.id, nn.rank
FROM   vs.queries q
CROSS  JOIN LATERAL (SELECT id, row_number() OVER (ORDER BY i.v <-> q.v) AS rank
                     FROM vs.items i ORDER BY i.v <-> q.v LIMIT 10) nn;

EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY ON)
SELECT id FROM vs.items ORDER BY v <-> (SELECT v FROM vs.queries WHERE qid = 1) LIMIT 10;

\echo '=== 2. The curse of dimensionality: an exact tree index in 2-D vs 32-D ==='
CREATE TABLE vs.items2d AS SELECT id, cube(ARRAY[v->1, v->2]) AS v FROM vs.items;   -- first 2 coordinates
CREATE INDEX items2d_gist ON vs.items2d USING gist (v);
CREATE INDEX items_gist   ON vs.items   USING gist (v);
ANALYZE vs.items2d, vs.items;

-- 2-D: the GiST k-NN search visits a handful of pages
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY ON)
SELECT id FROM vs.items2d ORDER BY v <-> cube(ARRAY[0.1, 0.2]) LIMIT 10;
-- 32-D, CLUSTERED data (like real embeddings): the tree still prunes reasonably (~10% of pages)
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY ON)
SELECT id FROM vs.items ORDER BY v <-> (SELECT v FROM vs.queries WHERE qid = 1) LIMIT 10;

-- 32-D, UNIFORM data: bounding boxes overlap everywhere, so the "index" search reads the
-- WHOLE index plus heap pages: more buffers than a plain sequential scan of the table
CREATE TABLE vs.uniform AS
SELECT i AS id, cube((SELECT array_agg(random() + i * 0 ORDER BY d) FROM generate_series(1, 32) d)) AS v
FROM   generate_series(1, 50000) i;
CREATE INDEX uniform_gist ON vs.uniform USING gist (v);
ANALYZE vs.uniform;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF, SUMMARY ON)
SELECT id FROM vs.uniform ORDER BY v <-> cube(array_fill(0.5::float8, ARRAY[32])) LIMIT 10;

SELECT 'clustered 32-d' AS data, pg_relation_size('vs.items_gist') / 8192 AS index_pages, pg_relation_size('vs.items') / 8192 AS heap_pages
UNION ALL SELECT 'uniform 32-d', pg_relation_size('vs.uniform_gist') / 8192, pg_relation_size('vs.uniform') / 8192
UNION ALL SELECT '2-d',          pg_relation_size('vs.items2d_gist') / 8192, pg_relation_size('vs.items2d') / 8192;
DROP INDEX vs.items_gist;

\echo '=== 3. IVF: k-means into 100 cells, then probe only the nearest nprobe cells ==='
-- initialise centroids with 100 random items, then 5 Lloyd iterations (assign -> recompute means)
CREATE TABLE vs.centroids AS SELECT row_number() OVER () AS cid, v FROM (SELECT v FROM vs.items ORDER BY random() LIMIT 100) s;
CREATE TABLE vs.assign (id int PRIMARY KEY, cid int);

DO $$
BEGIN
    FOR it IN 1..5 LOOP
        TRUNCATE vs.assign;
        INSERT INTO vs.assign
        SELECT i.id, (SELECT c.cid FROM vs.centroids c ORDER BY c.v <-> i.v LIMIT 1) FROM vs.items i;
        -- new centroid = mean of its members, dimension by dimension
        UPDATE vs.centroids c SET v = m.v
        FROM  (SELECT a.cid, cube(array_agg(avgd ORDER BY d)) AS v
               FROM (SELECT a.cid, d, avg(i.v -> d) AS avgd
                     FROM vs.assign a JOIN vs.items i USING (id), generate_series(1, 32) d
                     GROUP BY a.cid, d) a
               GROUP BY a.cid) m
        WHERE  c.cid = m.cid;
    END LOOP;
END $$;

SELECT count(*) AS cells, min(n) AS smallest_list, max(n) AS largest_list, round(avg(n)) AS avg_list
FROM  (SELECT cid, count(*) AS n FROM vs.assign GROUP BY cid) s;

-- Search: rank centroids by distance, scan the members of the nprobe nearest cells
CREATE FUNCTION vs.ivf_search(q cube, nprobe int, k int DEFAULT 10)
RETURNS TABLE (id int, scanned bigint) LANGUAGE sql STABLE AS $$
    WITH cells AS (SELECT cid FROM vs.centroids ORDER BY v <-> q LIMIT nprobe),
         cand  AS (SELECT a.id, i.v FROM vs.assign a JOIN cells USING (cid) JOIN vs.items i USING (id))
    SELECT c.id, (SELECT count(*) FROM cand) FROM cand c ORDER BY c.v <-> q LIMIT k
$$;

SELECT nprobe,
       round(avg(hits) * 10, 1)                    AS recall_at_10_pct,
       round(avg(scanned) * 100.0 / 50000, 1)      AS pct_of_vectors_scanned
FROM  (SELECT p.nprobe, q.qid,
              count(*) FILTER (WHERE t.id IS NOT NULL) AS hits, max(r.scanned) AS scanned
       FROM   unnest(ARRAY[1, 2, 4, 8, 16]) AS p(nprobe)
       CROSS  JOIN vs.queries q
       CROSS  JOIN LATERAL vs.ivf_search(q.v, p.nprobe) r
       LEFT   JOIN vs.truth t ON t.qid = q.qid AND t.id = r.id
       GROUP  BY p.nprobe, q.qid) s
GROUP  BY nprobe ORDER BY nprobe;

\echo '=== 4. Binary quantization (32 bits/vector) + Hamming distance + exact re-ranking ==='
-- bit d = 1 if coordinate d is above the global mean of that coordinate
CREATE TABLE vs.means AS SELECT d, avg(i.v -> d) AS m FROM vs.items i, generate_series(1, 32) d GROUP BY d;
CREATE FUNCTION vs.binarize(x cube) RETURNS bit(32) LANGUAGE sql STABLE AS $$
    SELECT string_agg(CASE WHEN x -> d > m THEN '1' ELSE '0' END, '' ORDER BY d)::bit(32) FROM vs.means
$$;
ALTER TABLE vs.items ADD COLUMN b bit(32);
UPDATE vs.items SET b = vs.binarize(v);

-- Search: top-N by Hamming distance (cheap, 4 bytes per vector), then re-rank those N exactly
CREATE FUNCTION vs.bq_search(q cube, n_candidates int, k int DEFAULT 10)
RETURNS TABLE (id int) LANGUAGE sql STABLE AS $$
    WITH qb AS (SELECT vs.binarize(q) AS b),
         cand AS (SELECT i.id, i.v FROM vs.items i, qb ORDER BY bit_count(i.b # qb.b) LIMIT n_candidates)
    SELECT id FROM cand ORDER BY v <-> q LIMIT k
$$;

SELECT n_candidates,
       round(avg(hits) * 10, 1) AS recall_at_10_pct
FROM  (SELECT n.n_candidates, q.qid, count(t.id) AS hits
       FROM   unnest(ARRAY[10, 50, 200, 1000]) AS n(n_candidates)
       CROSS  JOIN vs.queries q
       CROSS  JOIN LATERAL vs.bq_search(q.v, n.n_candidates) r
       LEFT   JOIN vs.truth t ON t.qid = q.qid AND t.id = r.id
       GROUP  BY n.n_candidates, q.qid) s
GROUP  BY n_candidates ORDER BY n_candidates;
-- 10 candidates = binary distance alone (low recall); re-ranking a few hundred restores it.

\echo '=== 5. Memory per vector ==='
SELECT 'float32 (d=32)' AS encoding, 32 * 4 AS bytes_per_vector, pg_size_pretty(50000 * 32 * 4::bigint) AS for_50k
UNION ALL SELECT 'float16 / halfvec', 32 * 2, pg_size_pretty(50000 * 32 * 2::bigint)
UNION ALL SELECT 'SQ8 (int8)',        32,     pg_size_pretty(50000 * 32::bigint)
UNION ALL SELECT 'binary (1 bit/dim)', 4,     pg_size_pretty(50000 * 4::bigint);
-- Scale to 100M vectors x 768 dims: float32 = 307 GB, binary = 9.6 GB (fits in RAM, re-rank from SSD).

\echo '=== Done. ==='
