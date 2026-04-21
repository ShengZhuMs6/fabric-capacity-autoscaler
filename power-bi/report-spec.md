# Fabric Autoscaler — Power BI report spec

Single-page report over the `FabricScaleActions_CL` table in the deployed Log Analytics workspace. All visuals use DirectQuery for freshness; Azure Resource Graph queries are imported on a 1-hour refresh.

## Data model

| Table | Source | Mode |
|---|---|---|
| `Actions` | KQL query 1 (action log) | DirectQuery |
| `TierHistory` | KQL query 2 | DirectQuery |
| `SavingsByCapacity` | KQL query 3 | DirectQuery |
| `MtdSavingsKpi` | KQL query 4 | DirectQuery |
| `Flaps` | KQL query 5 | DirectQuery |
| `PendingApprovals` | KQL query 6 | DirectQuery |
| `OptOuts` | Azure Resource Graph (see `queries.kql` §7) | Import (1h refresh) |

## Visuals

| # | Visual | Source | Purpose |
|---|---|---|---|
| 1 | KPI card — **MTD savings €** | `MtdSavingsKpi` | Top-left headline |
| 2 | KPI card — **Pending approvals** | count of `PendingApprovals` | Red if > 0 for > 2h |
| 3 | KPI card — **Opt-outs** | count of `OptOuts` | Drill-through to list |
| 4 | Ribbon chart — **Tier history per capacity** (24h) | `TierHistory` | Spot flap patterns at a glance |
| 5 | Bar — **Savings by capacity (MTD)** | `SavingsByCapacity` | Identifies biggest wins and laggards |
| 6 | Table — **Action log (last 200)** | `Actions` | Filterable by capacity, action, actor |
| 7 | Table — **Pending approvals** | `PendingApprovals` | Age-sorted; red if `AgeHours > 4` |
| 8 | Table — **Opt-outs** (drill-through) | `OptOuts` | Shows justification tag |
| 9 | Alert card — **Flaps detected** | `Flaps` | Only shown if non-empty |

## Row-level security

Apply an RLS role filtering `Actions[CapacityName]` by a `CapacityOwnerMapping` table so Power BI admins see only their own capacities. Central team has a Reader role without RLS.

## Drill-through

From any visual filtered by capacity → page `CapacityDetail` showing: tier history, action log, KPI tiles (scale-ups today / budget remaining / last action).
