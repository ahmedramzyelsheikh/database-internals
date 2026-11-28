-- =============================================================================
-- 00-setup.sql  —  runs automatically on first container start
-- Installs the introspection extensions used throughout the labs.
-- All of them ship with PostgreSQL's contrib package (included in the
-- official Docker image).
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS pageinspect;        -- raw heap / index pages
CREATE EXTENSION IF NOT EXISTS pg_buffercache;     -- contents of shared_buffers
CREATE EXTENSION IF NOT EXISTS pg_freespacemap;    -- the Free Space Map (FSM)
CREATE EXTENSION IF NOT EXISTS pg_visibility;      -- the Visibility Map (VM)
CREATE EXTENSION IF NOT EXISTS pgstattuple;        -- tuple-level / bloat stats
CREATE EXTENSION IF NOT EXISTS pg_prewarm;         -- load relations into cache
CREATE EXTENSION IF NOT EXISTS pg_walinspect;      -- decode WAL records (PG15+)
CREATE EXTENSION IF NOT EXISTS pg_stat_statements; -- per-query statistics
CREATE EXTENSION IF NOT EXISTS dblink;             -- a 2nd session inside one script
CREATE EXTENSION IF NOT EXISTS bloom;              -- bloom-filter index AM
CREATE EXTENSION IF NOT EXISTS btree_gin;          -- scalar opclasses for GIN

SELECT extname, extversion FROM pg_extension ORDER BY extname;
