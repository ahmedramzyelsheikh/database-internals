# 07 — Query Optimization

> *"The query optimizer is the most complex part of a DBMS, and cardinality estimation is its Achilles heel."*
> — paraphrasing Leis et al., *How Good Are Query Optimizers, Really?* (VLDB 2015)

## Learning goals

- Describe the optimizer pipeline: **rewrite (heuristics) → enumerate plans → estimate cost → choose**.
- Explain the **System R** dynamic-programming join enumeration and **interesting orders**.
- Compute **selectivity** and **cardinality** estimates the way PostgreSQL does, by hand.
- Know where estimates fail (correlation, skew, joins) and fix them with **extended statistics**.
- Understand plan caching: **generic vs custom plans** for prepared statements.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Inside the optimizer**

```mermaid
flowchart LR
    QT["query tree"] --> RW["logical rewrites<br/>push-down, unnesting,<br/>view & CTE inlining"]
    RW --> ENUM["enumerate plans<br/>access paths x join orders<br/>x join algorithms"]
    STATS[("pg_statistic<br/>MCV, histogram,<br/>n_distinct, correlation")] --> CARD["cardinality<br/>estimation"]
    CARD --> COST["cost model<br/>seq_page_cost, random_page_cost,<br/>cpu_tuple_cost"]
    ENUM --> COST
    COST --> BEST(["cheapest plan"])
    ENUM -.->|"more than 12 relations"| GEQO["GEQO<br/>genetic search"]
```

**2. How a small error grows through joins**

```mermaid
flowchart LR
    F1["filter on A<br/>est 1 000, true 10 000"] -->|"10x off"| J1["A join B<br/>est 5 000, true 200 000"]
    J1 -->|"40x off"| J2["... join C<br/>est 2 000, true 900 000"]
    J2 -->|"450x off"| PLAN["plan chosen:<br/>nested loop, because<br/>'only 2 000 rows'"]
    PLAN --> SLOW(["query runs for minutes"])
```

**3. Prepared statements: custom vs generic plans**

```mermaid
stateDiagram-v2
    [*] --> Custom: first 5 executions
    Custom --> Custom: plan with the real parameter values
    Custom --> Generic: generic plan cost is not much worse than the average custom plan
    Generic --> Generic: reuse one plan with placeholder values
    note right of Generic
        Risky with skewed data:
        the estimate uses an average,
        not the actual value
    end note
```

---

## 1. The optimizer pipeline

```text
 query tree ──▶ logical rewrite ──▶ plan enumeration ──▶ cost model ──▶ cheapest plan
               (heuristics)          (search space)       (stats + formulas)
```

1. **Logical rewrites** (always beneficial, no cost needed):
   - predicate **push-down** below joins, projection push-down,
   - subquery **flattening / decorrelation** (`IN`/`EXISTS` → semi-join),
   - view and CTE **inlining** (PostgreSQL 12+ inlines non-recursive, side-effect-free CTEs),
   - **constant folding**, removal of redundant joins (`LEFT JOIN` to a unique key whose columns aren't used),
   - **partition pruning**.
2. **Physical planning**: for each relation choose access paths (seq/index/bitmap), for each join
   choose algorithm (NL/merge/hash) and **join order**.
3. **Costing**: estimate the number of rows each node produces (**cardinality**) and the
   I/O + CPU work it costs.

### Search strategies

| Strategy | Systems |
|----------|---------|
| **Bottom-up dynamic programming** (System R, Selinger et al. 1979) — best plan for every subset of relations, keep the best per *interesting order* | PostgreSQL (≤ `geqo_threshold` = 12 relations), DB2, MySQL (greedy variant) |
| **Top-down / transformation-based** (Volcano/**Cascades**, Graefe 1995) — memoize groups of equivalent expressions, apply transformation rules with branch-and-bound | SQL Server, CockroachDB, Greenplum Orca, Calcite |
| **Randomized / genetic** | PostgreSQL **GEQO** for many-way joins |
| **Adaptive / runtime re-optimization** | Oracle adaptive plans, SQL Server adaptive joins |

The number of join orders explodes: for `n` relations there are `n!` left-deep and
`(2n−2)!/(n−1)!` bushy trees. DP reduces it to `O(3ⁿ)` but that's still why optimizers
cap exhaustive search.

**Interesting orders**: a plan that is more expensive but produces rows sorted on a join or
`ORDER BY` key can beat a cheaper unsorted plan *later*; System R keeps the best plan per
order (PostgreSQL calls these *pathkeys*).

---

## 2. The cost model (PostgreSQL)

Cost is in arbitrary units, normalized so a **sequential page read = 1.0**:

| Parameter | Default | Meaning |
|-----------|---------|---------|
| `seq_page_cost` | 1.0 | read a page sequentially |
| `random_page_cost` | 4.0 | read a page randomly (lower to ~1.1 on SSDs) |
| `cpu_tuple_cost` | 0.01 | process one row |
| `cpu_index_tuple_cost` | 0.005 | process one index entry |
| `cpu_operator_cost` | 0.0025 | evaluate one operator / function |
| `effective_cache_size` | 4 GB | how much data is probably cached (OS + shared_buffers) |

Example: a sequential scan with a filter costs
`relpages × seq_page_cost + reltuples × (cpu_tuple_cost + cpu_operator_cost)`.
The lab verifies this to the decimal against `EXPLAIN`.

Every node shows `cost=startup..total`: **startup** is the cost before the first row (huge for
`Sort`, ~0 for `Seq Scan`) — that is why `LIMIT` favors plans with low startup cost.

---

## 3. Statistics and cardinality estimation

`ANALYZE` samples `300 × default_statistics_target` rows (default 30 000) and stores per column in `pg_statistic` (readable through `pg_stats`):

| Statistic | Used for |
|-----------|----------|
| `null_frac` | `IS NULL` |
| `n_distinct` (negative = fraction of rows) | `GROUP BY` / equality on non-MCV values |
| `most_common_vals` + `most_common_freqs` (MCV list) | equality on frequent values (skew!) |
| `histogram_bounds` (equi-depth, excluding MCVs) | range predicates |
| `correlation` | physical order vs logical order → index scan cost |

### Selectivity formulas (simplified)

| Predicate | Estimate |
|-----------|----------|
| `col = c`, `c` in MCV | its `most_common_freq` |
| `col = c`, not in MCV | `(1 − Σ mcv_freqs − null_frac) / (n_distinct − #mcv)` |
| `col < c` | fraction of histogram buckets below `c` (linear interpolation inside a bucket), scaled by the non-MCV fraction, plus MCVs `< c` |
| `p1 AND p2` | `sel(p1) × sel(p2)` ← **independence assumption** |
| `p1 OR p2` | `sel(p1) + sel(p2) − sel(p1)·sel(p2)` |
| `R ⋈ S on R.a = S.b` | `|R|·|S| / max(ndistinct(a), ndistinct(b))` ← **containment assumption** |

### Where it breaks

- **Correlated columns**: `city = 'Cairo' AND country = 'EG'` — the independence assumption
  multiplies two selectivities that are really one, underestimating by orders of magnitude.
- **Skew** beyond the MCV list.
- **Joins**: errors **multiply** through each join level (Ioannidis & Christodoulakis, SIGMOD 1991).
  Leis et al. (VLDB 2015, the *Join Order Benchmark*) found estimates off by 10⁴× or more on
  real-world data, and that this — not the cost model — is what produces bad plans.
- **Functions / expressions**: `WHERE lower(email) = …` has no statistics unless there's an expression index.
- **Stale statistics** after bulk loads — autovacuum's `ANALYZE` may lag.

### Fixes

```sql
-- Extended statistics (PG10+): functional dependencies, n-distinct, multi-column MCV
CREATE STATISTICS addr_stats (dependencies, ndistinct, mcv) ON city, country FROM addresses;
ANALYZE addresses;

-- More detailed per-column statistics
ALTER TABLE orders ALTER COLUMN status SET STATISTICS 1000;

-- Expression statistics (PG14+)
CREATE STATISTICS email_lower ON (lower(email)) FROM users;
```

---

## 4. Plan caching

Prepared statements (and PL/pgSQL queries) can reuse a plan.
PostgreSQL plans the first **5** executions with the actual parameter values (*custom plans*),
then switches to a *generic plan* if its estimated cost isn't much worse. With skewed data this
can be a trap: a generic plan good for rare values is terrible for the common one.
`plan_cache_mode = force_custom_plan | force_generic_plan | auto` controls this.

---

## 5. Hints and plan stability

PostgreSQL deliberately has **no query hints** (extension `pg_hint_plan` exists). Its tools are
statistics, `enable_*` GUCs for diagnosis, `join_collapse_limit`, and query rewrites.
Oracle, SQL Server and MySQL offer hints, plan baselines / Query Store, and *optimizer switches*.

---

## 6. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/07-query-optimization.sql
```

The [lab](../../labs/07-query-optimization.sql) will:

1. read `pg_stats` (MCV list, histogram, `n_distinct`, `correlation`);
2. **reproduce the planner's row estimates by hand** for `=`, `<` and `AND`;
3. **reproduce the cost of a sequential scan** from the cost parameters;
4. create a **correlated-columns misestimate** and fix it with `CREATE STATISTICS`;
5. show join-order search, `join_collapse_limit` and the effect of `random_page_cost`;
6. observe the **custom → generic plan** switch for prepared statements on skewed data.

## 7. Exercises

1. A table has 1 M rows, `n_distinct(country) = 200`, MCVs cover 60 % of rows with 10 values.
   Estimate `WHERE country = 'XX'` for a non-MCV value.
2. Why does an error in the cardinality of the *first* join matter more than an error in the last?
3. When does lowering `random_page_cost` from 4 to 1.1 change a plan? Try it in the lab.
4. Explain why `ORDER BY created_at LIMIT 10` might choose a terrible plan if most matching rows are at the end of the index.

## 8. Further reading

- P. Selinger et al. — **Access Path Selection in a Relational Database Management System**, SIGMOD 1979. *(The paper that founded cost-based optimization.)*
- G. Graefe — **The Cascades Framework for Query Optimization**, IEEE Data Eng. Bull. 18(3), 1995.
- Y. Ioannidis — **Query Optimization**, *ACM Computing Surveys* 28(1), 1996.
- S. Chaudhuri — **An Overview of Query Optimization in Relational Systems**, PODS 1998.
- Y. Ioannidis, S. Christodoulakis — **On the Propagation of Errors in the Size of Join Results**, SIGMOD 1991.
- V. Leis et al. — **How Good Are Query Optimizers, Really?**, VLDB 2015.
- T. Neumann, B. Radke — **Adaptive Optimization of Very Large Join Queries**, SIGMOD 2018.
- Silberschatz et al. — **Database System Concepts**, 7th ed., ch. *Query Optimization*.
- PostgreSQL docs — [Row Estimation Examples](https://www.postgresql.org/docs/current/row-estimation-examples.html), [Planner Statistics](https://www.postgresql.org/docs/current/planner-stats.html), [Extended Statistics](https://www.postgresql.org/docs/current/planner-stats.html#PLANNER-STATS-EXTENDED).
- CMU 15-445 — Lectures *Query Planning & Optimization*; CMU 15-799 *Special Topics: Query Optimization*.
