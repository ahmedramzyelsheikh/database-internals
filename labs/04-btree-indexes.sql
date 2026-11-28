-- =============================================================================
-- Lab 04 — B+Tree indexes from the inside
-- Run:  docker compose exec db psql -U postgres -d lab -f /labs/04-btree-indexes.sql
-- Needs: pageinspect, pgstattuple.  Section 7 needs PostgreSQL 18 (skip scan, uuidv7).
-- =============================================================================
\pset pager off
SET client_min_messages = warning;

\echo '=== 1. Build a table with a 1M-row primary key ==='
DROP TABLE IF EXISTS items CASCADE;
CREATE TABLE items (
    id       int PRIMARY KEY,
    category int NOT NULL,           -- low cardinality: 20 values
    price    numeric(10,2) NOT NULL,
    status   text NOT NULL
);
INSERT INTO items
SELECT g, g % 20, round((random() * 1000)::numeric, 2),
       CASE WHEN g % 100 = 0 THEN 'pending' ELSE 'done' END
FROM   generate_series(1, 1000000) g;
VACUUM ANALYZE items;

\echo '=== 2. The metapage: where is the root and how tall is the tree? ==='
-- level = height of the root above the leaves (0 = root is a leaf)
SELECT root, level, fastroot, fastlevel FROM bt_metap('items_pkey');

-- Overall shape of the index
SELECT tree_level, index_size, root_block_no, internal_pages, leaf_pages,
       avg_leaf_density, leaf_fragmentation
FROM   pgstatindex('items_pkey');

\echo '=== 3. Look at the root page ==='
-- type r = root, i = internal, l = leaf.  live_items = number of downlinks.
SELECT blkno, type, live_items, avg_item_size, free_size, btpo_prev, btpo_next, btpo_level
FROM   bt_page_stats('items_pkey', (SELECT root FROM bt_metap('items_pkey')));

-- Each internal item = (separator key, downlink).  ctid's block number = child page.
-- The first item has no key ("minus infinity"): everything smaller than item 2.
SELECT itemoffset, ctid, itemlen, data
FROM   bt_page_items('items_pkey', (SELECT root FROM bt_metap('items_pkey')))
LIMIT  5;

\echo '=== 4. Walk the tree by hand: root -> ... -> leaf -> heap ==='
-- Helper: decode a little-endian int4 key from the hex dump pageinspect shows.
CREATE OR REPLACE FUNCTION le_int4(hex text) RETURNS bigint
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN coalesce(hex, '') = '' THEN NULL
           ELSE (SELECT sum(get_byte(b, i)::bigint << (8 * i))
                 FROM   decode(replace(hex, ' ', ''), 'hex') AS b,
                        generate_series(0, 3) AS i)
           END
$$;

-- A small B+Tree search implemented on top of raw index pages.
CREATE OR REPLACE FUNCTION btree_descend(idx text, search_key int)
RETURNS TABLE (level int, blkno bigint, page_type "char", items int,
               chosen_offset int, chosen_key bigint, points_to text)
LANGUAGE plpgsql AS $$
DECLARE
    blk  bigint;
    st   record;
    it   record;
    pick record;
BEGIN
    SELECT m.root INTO blk FROM bt_metap(idx) m;
    LOOP
        SELECT * INTO st FROM bt_page_stats(idx, blk);
        pick := NULL;
        FOR it IN
            SELECT i.itemoffset, i.ctid, i.htid, le_int4(i.data) AS k
            FROM   bt_page_items(idx, blk) i
            -- on every page except the rightmost of its level, item 1 is the HIGH KEY
            WHERE  NOT (st.btpo_next <> 0 AND i.itemoffset = 1)
            ORDER  BY i.itemoffset
        LOOP
            IF st.type = 'l' THEN
                IF it.k = search_key THEN pick := it; EXIT; END IF;
            ELSIF it.k IS NULL OR it.k <= search_key THEN
                pick := it;                 -- rightmost separator <= key
            ELSE
                EXIT;
            END IF;
        END LOOP;

        level := st.btpo_level; blkno := blk; page_type := st.type;
        items := st.live_items; chosen_offset := pick.itemoffset; chosen_key := pick.k;

        IF st.type = 'l' THEN
            points_to := 'heap tuple ' || pick.htid::text;
            RETURN NEXT;
            RETURN;
        END IF;
        blk := (pick.ctid::text::point)[0]::bigint;   -- downlink = child block
        points_to := 'child page ' || blk;
        RETURN NEXT;
    END LOOP;
END $$;

SELECT * FROM btree_descend('items_pkey', 777777);

-- Verify: the heap tuple at that ctid really is id 777777
SELECT ctid, * FROM items WHERE id = 777777;

-- The executor does exactly this: ~ (tree height + 1) buffer accesses
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT * FROM items WHERE id = 777777;

\echo '=== 5. Sequential vs random insertion order: page splits and fill ==='
DROP TABLE IF EXISTS seq_keys, rnd_keys;
CREATE TABLE seq_keys (k int);
CREATE TABLE rnd_keys (k int);
CREATE INDEX seq_keys_k ON seq_keys (k);
CREATE INDEX rnd_keys_k ON rnd_keys (k);

INSERT INTO seq_keys SELECT g FROM generate_series(1, 500000) g;                 -- ascending
INSERT INTO rnd_keys SELECT g FROM generate_series(1, 500000) g ORDER BY random(); -- random

-- Ascending keys hit the "rightmost split" optimization: pages ~90% full (fillfactor)
-- Random keys split 50/50 all over the tree: ~70% full, more pages.
SELECT 'ascending' AS insert_order, leaf_pages, avg_leaf_density, pg_size_pretty(index_size) AS size
FROM   pgstatindex('seq_keys_k')
UNION ALL
SELECT 'random', leaf_pages, avg_leaf_density, pg_size_pretty(index_size)
FROM   pgstatindex('rnd_keys_k');

-- Same story for UUID primary keys: random v4 vs time-ordered v7 (PG18)
DROP TABLE IF EXISTS uuid_v4, uuid_v7;
CREATE TABLE uuid_v4 (id uuid PRIMARY KEY DEFAULT gen_random_uuid());
CREATE TABLE uuid_v7 (id uuid PRIMARY KEY DEFAULT uuidv7());
INSERT INTO uuid_v4 SELECT FROM generate_series(1, 300000);
INSERT INTO uuid_v7 SELECT FROM generate_series(1, 300000);

SELECT 'uuidv4' AS key_type, leaf_pages, avg_leaf_density, pg_size_pretty(index_size) AS size
FROM   pgstatindex('uuid_v4_pkey')
UNION ALL
SELECT 'uuidv7', leaf_pages, avg_leaf_density, pg_size_pretty(index_size)
FROM   pgstatindex('uuid_v7_pkey');

\echo '=== 6. Deduplication of duplicate keys (PG13+) ==='
CREATE INDEX items_cat_dedup   ON items (category);
CREATE INDEX items_cat_nodedup ON items (category) WITH (deduplicate_items = off);

SELECT indexrelid::regclass AS index, pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM   pg_index WHERE indexrelid IN ('items_cat_dedup'::regclass, 'items_cat_nodedup'::regclass);

-- A posting-list tuple: one key, many heap TIDs
SELECT itemoffset, itemlen, htid, array_length(tids, 1) AS tids_in_posting_list
FROM   bt_page_items('items_cat_dedup', 1)
WHERE  tids IS NOT NULL
LIMIT  3;

DROP INDEX items_cat_nodedup;

\echo '=== 7. Index-only scans, covering, partial and composite indexes ==='
CREATE INDEX items_cat_price ON items (category) INCLUDE (price);   -- covering index
VACUUM items;                                                     -- set visibility-map bits

-- "Index Only Scan" with "Heap Fetches: 0": heap never touched
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT category, sum(price) FROM items WHERE category = 7 GROUP BY category;

-- Partial index: only the 1% of hot rows
CREATE INDEX items_pending ON items (id) WHERE status = 'pending';
SELECT pg_size_pretty(pg_relation_size('items_pkey'))    AS full_index,
       pg_size_pretty(pg_relation_size('items_pending')) AS partial_index;

EXPLAIN (COSTS OFF)
SELECT id FROM items WHERE status = 'pending' AND id > 990000;

-- Composite index and the leftmost-prefix rule
DROP TABLE IF EXISTS events;
CREATE TABLE events (region int, user_id int, created_at timestamptz);
INSERT INTO events
SELECT g % 4, (random() * 100000)::int, now() - g * interval '1 second'
FROM   generate_series(1, 400000) g;
CREATE INDEX events_region_user ON events (region, user_id);
VACUUM ANALYZE events;

-- Uses the index (leading column constrained)
EXPLAIN (COSTS OFF) SELECT * FROM events WHERE region = 2 AND user_id = 4242;

-- Leading column NOT constrained.  PostgreSQL 18 can use SKIP SCAN: it performs one
-- index search per distinct region (+1 or 2 probes to find the next region)
-- -> "Index Searches: ~6" and ~20 buffers instead of a full index scan.
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF)
SELECT region, user_id FROM events WHERE user_id = 4242;

\echo '=== 8. Bulk loading: CREATE INDEX on existing data builds full, sorted pages ==='
DROP INDEX rnd_keys_k;
CREATE INDEX rnd_keys_k ON rnd_keys (k);   -- sort + bottom-up build: no random splits
SELECT 'random, rebuilt' AS insert_order, leaf_pages, avg_leaf_density
FROM   pgstatindex('rnd_keys_k');

\echo '=== Done. ==='
