# 17 — Advanced Query Optimization

> **Part III: Advanced Topics.** Based on CMU 15-721 (*Optimizer Implementation*, *Cost Models*), CMU 15-799 (*Query Optimization*),
> Wisconsin CS 764 and TUM *Query Optimization*.
> **Assumes:** the optimizer pipeline, System R dynamic programming, the cost model, statistics, selectivity formulas,
> extended statistics and plan caching ([Ch. 07](../07-query-optimization/README.md)). Not repeated here.

## Learning goals

- Explain the **Cascades** framework in depth: memo, groups, rules, physical properties, enforcers, branch-and-bound.
- Compare join-enumeration algorithms **DPsize, DPsub, DPccp, DPhyp** and greedy heuristics, and know their complexity on chain/star/clique queries.
- **Unnest** correlated subqueries (Kim, magic sets, Neumann–Kemper *dependent join*), and know which forms PostgreSQL unnests.
- Apply query rewrites: **outer-join simplification**, transitive predicates, join elimination.
- Use **materialized views**, view matching and incremental view maintenance.
- Survey **adaptive** query processing and **learned** cardinality estimation and optimizers.

---

## Diagrams at a glance

> Rendered automatically by GitHub (Mermaid). Skim them before reading, and redraw them from memory after.

**1. Cascades: the memo and how it is explored**

```mermaid
flowchart TD
    G1["Group 1: orders ⋈ customers<br/>logical: Join(G2,G3), Join(G3,G2)<br/>physical: HashJoin, MergeJoin"]
    G2["Group 2: orders<br/>SeqScan, IndexScan"]
    G3["Group 3: customers<br/>SeqScan"]
    G1 --> G2
    G1 --> G3
    TR["transformation rules<br/>commute, associate, push down"] -.->|"add logical expressions"| G1
    IR["implementation rules<br/>Join to HashJoin / MergeJoin"] -.->|"add physical expressions"| G1
    PROP["required property: sorted by id"] -.-> ENF["enforcer: Sort"] -.-> G1
    BB["branch and bound:<br/>prune if cost exceeds best plan so far"] -.-> G1
```

**2. Unnesting a correlated subquery**

```mermaid
flowchart LR
    subgraph before ["Before: SubPlan per row"]
        C1["for each customer c"] --> SP["SubPlan: scan orders<br/>WHERE customer_id = c.id<br/>compute max(amount)"]
        SP -->|"loops = 20 000"| C1
    end
    subgraph after ["After: aggregate once, then join"]
        AG["orders GROUP BY customer_id<br/>max(amount)"] --> LJ["LEFT JOIN customers<br/>(keeps customers without orders)"]
        CU[("customers")] --> LJ
    end
    before -->|"rewrite"| after
```

**3. A learned optimizer that steers the classic one (Bao)**

```mermaid
flowchart TD
    Q(["query"]) --> HS["candidate hint sets<br/>(disable nested loop, disable index scan ...)"]
    HS --> OPT["classic optimizer<br/>plans once per hint set"]
    OPT --> MODEL["learned value model<br/>predicts each plan's latency"]
    MODEL --> PICK["run the best plan"]
    PICK --> EXP[("experience:<br/>plan, actual latency")]
    EXP -->|"retrain (Thompson sampling)"| MODEL
```

---

## 1. Cascades in depth (Graefe, 1995)

Cascades is **top-down**, **rule-driven** and **memoized**. It is used by SQL Server, Greenplum **Orca**, **Apache Calcite** (Volcano/Cascades
planner), CockroachDB (its `optgen` DSL) and Snowflake-style optimizers.

```text
 Memo
 ├─ Group 1  {orders ⋈ customers}          logical: Join(G2,G3), Join(G3,G2)      physical: HashJoin(G2,G3) cost 120 …
 ├─ Group 2  {orders}                       logical: Get(orders)                   physical: SeqScan cost 80, IndexScan …
 └─ Group 3  {customers}                    logical: Get(customers)                physical: SeqScan cost 20
```

- A **group** is a set of logically equivalent expressions. Each **multi-expression** refers to child *groups*, not to concrete subplans,
  so the search space is shared and stored compactly.
- **Transformation rules** produce new logical expressions (join commutativity, associativity, push-down …).
  **Implementation rules** map logical to physical operators (Join → HashJoin, MergeJoin, NLJoin).
- **Physical properties** (sort order, distribution, partitioning) are *required* by parents and *provided* by children.
  **Enforcers** (Sort, Exchange/Repartition) are inserted when a child cannot provide the required property.
- **Optimization tasks** (`OptimizeGroup`, `ExploreGroup`, `ApplyRule`, `OptimizeInputs`) run on a stack. **Branch-and-bound**:
  a cost upper bound from the best plan so far prunes any partial plan already more expensive.
- Rule **promises** order the rules so that good plans are found early, which makes pruning effective.

Compared with System R's **bottom-up** DP: top-down can prune with bounds and handles properties and new operators more naturally.
Bottom-up enumerates join orders more efficiently. Modern systems often combine both: DP for the join core, rules for the rest.

---

## 2. Join enumeration: how many plans must you look at?

For `n` relations the number of *bushy* join trees without cross products depends on the **query graph** shape:

| Algorithm | Idea | Notes |
|-----------|------|-------|
| **DPsize** | build plans by size 1, 2, …, n; combine any two disjoint smaller plans | System R style; wastes time testing non-connected pairs |
| **DPsub** | iterate subsets in integer order; split each into two | good for cliques, bad for chains |
| **DPccp** (Moerkotte & Neumann, VLDB 2006) | enumerate only **connected subgraph / connected complement pairs** (csg-cmp) | optimal: work = number of csg-cmp pairs, for every graph shape |
| **DPhyp** (Moerkotte & Neumann, SIGMOD 2008) | DPccp on **hypergraphs** | handles non-inner joins and complex predicates (`a.x + b.y = c.z`) |
| **GOO / greedy, IKKBZ, linearized DP** | heuristics for very large queries | IKKBZ is optimal for left-deep trees on acyclic graphs under ASI cost functions |
| **Randomized** (iterative improvement, simulated annealing, genetic: PostgreSQL GEQO) | sample the space | used above a threshold of relations |

Number of csg-cmp pairs, i.e. the minimum DP work:

| Shape | csg-cmp pairs | n = 10 | n = 20 |
|-------|---------------|-------:|-------:|
| chain | (n³ − n)/6 | 165 | 1 330 |
| star | (n − 1)·2ⁿ⁻² | 2 304 | ~5·10⁶ |
| clique | (3ⁿ − 2ⁿ⁺¹ + 1)/2 | 28 501 | ~1.7·10⁹ |

That is why real optimizers stop exhaustive search somewhere between 10 and 20 relations, and why star schemas get special treatment.

---

## 3. Subquery unnesting

A correlated subquery executed naïvely runs **once per outer row**:

```sql
SELECT c.id, (SELECT max(o.amount) FROM orders o WHERE o.customer_id = c.id) FROM customers c;
```

Unnesting turns it into a join:

- **Kim (TODS 1982)** classified nested queries (type A, N, J, JA) and rewrote them as joins plus aggregation. Its "COUNT bug"
  (an empty group must give 0, not a missing row) was later fixed with **outer joins** (Ganski & Wong, SIGMOD 1987).
- **Magic sets / magic decorrelation** (Seshadri et al., SIGMOD 1996): compute the set of distinct correlation values first,
  evaluate the subquery once for that set, then join back.
- **Unnesting Arbitrary Queries** (Neumann & Kemper, BTW 2015): introduce a **dependent join** and push it down with algebraic rules
  until the dependency disappears. This decorrelates *any* query, and HyPer, Umbra and DuckDB implement it.

What PostgreSQL does:

| Form | PostgreSQL |
|------|-----------|
| `EXISTS (…)`, `IN (…)` | pulled up into **semi-join**; `NOT EXISTS` becomes an **anti-join** |
| `NOT IN (…)` | not an anti-join (NULL semantics differ): a hashed or plain **SubPlan** |
| correlated scalar subquery with aggregate | **SubPlan executed per row** (`loops = N`) unless you rewrite it |
| `LATERAL` | a parameterized nested loop by design |

---

## 4. Rewrites that change plan quality

- **Outer-join simplification**: `a LEFT JOIN b … WHERE b.x = 5` rejects the NULL-extended rows, so it is equivalent to an **inner join**,
  which can then be reordered freely (Galindo-Legaria & Rosenthal, TODS 1997, *Outerjoin Simplification and Reordering*).
- **Transitive closure / equivalence classes**: `a.x = b.x AND a.x = 5` implies `b.x = 5`, which can use an index on `b`.
- **Join elimination**: drop a join to a unique key whose columns are not used (`LEFT JOIN` in PostgreSQL; inner joins with foreign keys in SQL Server and Oracle).
- **Predicate move-around**, **group-by push-down / eager aggregation** (Yan & Larson, VLDB 1995): aggregate before a join when that reduces rows.
- **Common subexpression** detection and **CTE** materialization vs inlining.

---

## 5. Materialized views

- **Answering queries using views / view matching** (Halevy, VLDB Journal 2001; Goldstein & Larson, SIGMOD 2001): the optimizer
  recognizes that a query, or part of it, can be computed from a materialized view. Oracle *query rewrite*, SQL Server *indexed views*,
  Snowflake/BigQuery materialized views. PostgreSQL does **not** rewrite automatically.
- **Incremental View Maintenance (IVM)**: apply only the *delta* of base-table changes (Gupta & Mumick, 1995). Higher-order IVM
  (DBToaster, VLDB 2012) maintains deltas of deltas. PostgreSQL offers full `REFRESH MATERIALIZED VIEW [CONCURRENTLY]`; the
  `pg_ivm` extension adds IVM. Streaming systems (Materialize, RisingWave, Feldera/DBSP) are IVM engines at heart.

---

## 6. Adaptive and robust query processing

- **Eddies** (Avnur & Hellerstein, SIGMOD 2000): route each tuple through operators in an order that adapts continuously.
- **Progressive optimization / POP** (Markl et al., SIGMOD 2004): insert **checkpoints** that compare actual vs estimated cardinalities and
  re-optimize the rest of the plan if they diverge.
- **Commercial adaptivity**: SQL Server adaptive joins, interleaved execution and memory-grant feedback; Oracle adaptive plans and statistics feedback;
  PostgreSQL's runtime hash-join repartitioning (Chapter 16).
- **Robustness**: prefer plans whose cost degrades gracefully when estimates are wrong (e.g., hash joins over nested loops at uncertain cardinalities).

---

## 7. Better estimates: sampling and learning

- **Sampling-based estimation**: run the predicate (or the join) on a sample at optimization time. **Index-based join sampling**
  (Leis et al., CIDR 2017) dramatically improves multi-join estimates on JOB.
- **Learned cardinality estimation**: query-driven models (**MSCN**, Kipf et al., CIDR 2019) and data-driven models (**Naru**, Yang et al.,
  VLDB 2020; **DeepDB**, Hilprecht et al., VLDB 2020). Accurate, but they must be retrained as data changes and they are hard to debug.
- **Learned optimizers**: **Neo** (Marcus et al., VLDB 2019) learns the whole optimizer. **Bao** (Marcus et al., SIGMOD 2021) *steers* an existing
  optimizer by choosing hint sets with a bandit, which is practical and safe. Balsa (SIGMOD 2022) learns without expert demonstrations.
- **Knob tuning**: OtterTune (Van Aken, Pavlo et al., SIGMOD 2017) applies ML to configuration.

---

## 8. Lab

```bash
docker compose exec db psql -U postgres -d lab -f /labs/17-advanced-query-optimization.sql
```

The [lab](../../labs/17-advanced-query-optimization.sql) will:

1. measure **planning time** as the number of joined tables grows, and watch **GEQO** take over at 12;
2. compute csg-cmp counts for chain, star and clique graphs;
3. **unnest** a correlated scalar subquery by hand (SubPlan `loops=N` → one hash join) and time both;
4. show `EXISTS` → semi-join, `NOT EXISTS` → anti-join, and why `NOT IN` stays a SubPlan (with the NULL trap);
5. see **outer-join simplification** and **transitive predicates** in plans;
6. use a **materialized view**, refresh it concurrently, and compare costs;
7. estimate a correlated join's cardinality from a **sample** and compare with the planner and the truth.

## 9. Exercises

1. Derive the csg-cmp formula for chain queries. Why does DPsub waste most of its time on chains?
2. In Cascades, why are enforcers better than letting every implementation rule handle every sort order?
3. Unnest `SELECT * FROM c WHERE c.credit > (SELECT avg(o.amount) FROM o WHERE o.cid = c.id)` with the magic-set technique. What happens to customers without orders?
4. Show with an example that `NOT IN` and `NOT EXISTS` differ when the subquery returns a NULL.
5. Bao chooses among hint sets instead of building plans. Why is that safer in production than Neo's approach?

## 10. Further reading

- G. Graefe — **The Cascades Framework for Query Optimization**, IEEE Data Eng. Bull. 18(3), 1995; G. Graefe, W. McKenna — **The Volcano Optimizer Generator**, ICDE 1993.
- M. Soliman et al. — **Orca: A Modular Query Optimizer Architecture for Big Data**, SIGMOD 2014.
- E. Begoli et al. — **Apache Calcite**, SIGMOD 2018.
- G. Moerkotte, T. Neumann — **Analysis of Two Existing and One New Dynamic Programming Algorithm for the Generation of Optimal Bushy Join Trees without Cross Products** (DPccp), VLDB 2006; **Dynamic Programming Strikes Back** (DPhyp), SIGMOD 2008.
- G. Moerkotte — **Building Query Compilers** (free book draft, University of Mannheim).
- W. Kim — **On Optimizing an SQL-like Nested Query**, ACM TODS 7(3), 1982; R. Ganski, H. Wong — **Optimization of Nested SQL Queries Revisited**, SIGMOD 1987.
- P. Seshadri et al. — **Cost-Based Optimization for Magic: Algebra and Implementation**, SIGMOD 1996.
- T. Neumann, A. Kemper — **Unnesting Arbitrary Queries**, BTW 2015.
- C. Galindo-Legaria, A. Rosenthal — **Outerjoin Simplification and Reordering for Query Optimization**, ACM TODS 22(1), 1997.
- W. Yan, P.-Å. Larson — **Eager Aggregation and Lazy Aggregation**, VLDB 1995.
- A. Halevy — **Answering Queries Using Views: A Survey**, VLDB Journal 10(4), 2001; J. Goldstein, P.-Å. Larson — **Optimizing Queries Using Materialized Views**, SIGMOD 2001.
- Y. Ahmad et al. — **DBToaster: Higher-order Delta Processing for Dynamic, Frequently Fresh Views**, VLDB 2012.
- R. Avnur, J. Hellerstein — **Eddies: Continuously Adaptive Query Processing**, SIGMOD 2000; V. Markl et al. — **Robust Query Processing through Progressive Optimization**, SIGMOD 2004.
- V. Leis et al. — **Cardinality Estimation Done Right: Index-Based Join Sampling**, CIDR 2017.
- A. Kipf et al. — **Learned Cardinalities**, CIDR 2019; R. Marcus et al. — **Neo**, VLDB 2019; **Bao: Making Learned Query Optimization Practical**, SIGMOD 2021.
- D. Van Aken, A. Pavlo, G. Gordon, B. Zhang — **Automatic Database Management System Tuning Through Large-scale Machine Learning** (OtterTune), SIGMOD 2017.
