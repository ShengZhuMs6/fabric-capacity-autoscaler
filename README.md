---
page_type: sample
languages:
  - powershell
  - bicep
  - kql
  - dax
  - yaml
products:
  - azure
  - azure-automation
  - azure-monitor
  - azure-resource-manager
  - power-bi
  - microsoft-fabric
  - microsoft-teams
name: "Microsoft Fabric Capacity Autoscaler"
description: "Tag-driven autoscale, pause, and resume for Microsoft Fabric F-SKU capacities, with Teams approvals and a Power BI savings dashboard."
urlFragment: "fabric-capacity-autoscaler"
---

# Fabric Capacity Autoscaler

Automated scale / pause / resume for Microsoft Fabric F-SKU capacities, with Teams-based approvals and a Power BI savings dashboard.

> **Disclaimer** — this is a reference sample, not a supported Microsoft product. Review, adapt, and test in a non-production tenant before any production rollout. See [SECURITY.md](./SECURITY.md) for vulnerability reporting and [CONTRIBUTING.md](./CONTRIBUTING.md) for contribution guidelines.

## Why this exists

Fabric has no native capacity autoscaler. Manual SKU changes and pause/resume are labour-intensive, error-prone, and usually lag demand by hours. This project closes the gap using Azure Automation + the **Fabric Capacity Metrics semantic model** (queried via Power BI REST `executeQueries`) + Log Analytics — all standard platform components that PBI admins and central teams already know.

## What it does

| Trigger | Action |
|---|---|
| `% Interactive Rejection` > 0 for 2 min | Scale up **+2** tiers (users being rejected) |
| `% Background Rejection` > 0 for 5 min | Scale up +1 tier |
| `% Interactive Delay` > 10% for 2 min | Scale up +1 tier |
| `% CU Used` > 85% for 10 min (safety net) | Scale up +1 tier |
| `% CU Used` < 20% for 10 min **AND** quiet | Scale down −1 tier |
| At floor + 12h idle (peak CU < 5%) | Pause (approval if any activity/rejection within 5 min) |
| Outside business hours (tag) | Pause; resume at start of next window |
| 5th scale-up in one day, or target ≥ F64 | Teams approval required |

Per-capacity tags control everything:

| Tag | Example | Effect |
|---|---|---|
| `FabricAutoScale` | `disabled` | Opt out entirely |
| `FabricAutoPause` | `disabled` | Scale but never pause (for overnight pipelines) |
| `FabricMaxSku` | `F64` | Cap ceiling below global |
| `FabricMinSku` | `F8` | Raise floor above global |
| `FabricBusinessHours` | `07-19` or `24x7` | Scheduled pause window (weekdays only) |
| `FabricTimeZone` | `Europe/Copenhagen` | IANA timezone for the schedule |

## Architecture

![Architecture](docs/architecture.png)

## Power BI savings dashboard

The included PBIP project produces this Overview page — MTD savings, pending approvals, tier history per capacity, savings by capacity, and a live action log. All cards refresh against Log Analytics in near-real time (DirectQuery).

![Power BI overview](docs/report-screenshot.png)

> *Mock data shown; numbers come from your `FabricScaleActions_CL` table once the runbooks have been scaling a real fleet for a few days.*

## Repository layout

```
fabric-autoscaler/
├── bicep/
│   ├── main.bicep                 RG-scoped infra
│   ├── rbac-mg.bicep              MG-scoped custom role + assignment
│   └── parameters.example.json
├── modules/FabricOps/             Shared PS helpers (MI auth, REST, cards)
├── runbooks/
│   ├── Invoke-FabricAutoscale.ps1          Decision engine (every 1 min)
│   ├── Invoke-FabricSchedule.ps1           Business-hours pause/resume
│   └── Invoke-FabricApprovalCallback.ps1   Teams button handler
├── adaptive-cards/                Sample card payloads
├── power-bi/
│   ├── queries.kql                7 KQL queries
│   └── report-spec.md             Visual layout + RLS
├── scripts/
│   └── Deploy-FabricAutoscaler.ps1        One-shot deployer
├── README.md                     (this file)
└── IMPLEMENTATION.md             Step-by-step deployment + test plan
```

## Quick start

1. Create a Teams channel + Incoming Webhook; paste URL into `bicep/parameters.example.json`.
2. `pwsh scripts/Deploy-FabricAutoscaler.ps1 -SubscriptionId <sub> -ResourceGroupName fabric-autoscaler-rg -ManagementGroupId <mg-id>`
3. Wait ~5 min for modules to import, then confirm `Invoke-FabricAutoscale` succeeds once.
4. Build the Power BI report from `power-bi/report-spec.md` against the deployed Log Analytics workspace.

Full details in [IMPLEMENTATION.md](./IMPLEMENTATION.md).

## Assumptions & honest limits

- **Metric source is the Fabric Capacity Metrics semantic model** (via Power BI REST `executeQueries`). Measure names used: `% Capacity Unit Used`, `% Interactive Delay`, `% Interactive Rejection`, `% Background Rejection`. If Microsoft renames measures in a future app release, update the four references at the top of `Get-CapacitySignals` in `FabricOps.psm1` — one-function change.
- **SKU PATCH is an online operation**, not a full capacity restart. Expect a ~5-second pause on query/refresh workloads during the transition. The runbook posts a pre-scale Teams notice, waits for the capacity to return to `Active`, and logs the transition duration. Scale-DOWN and PAUSE are gated by a quiet-window guard (no delay/rejection + CU<2% in the short window) so they never hit active workloads. Scale-UP fires immediately because users are already being throttled — 5s of transition is net better than continued rejection.
- **Pricing table** is hard-coded in `FabricOps.psm1` (`$script:SkuPricePerHourEUR`). Update yearly or connect to the retail prices API if you want dynamic pricing.
- **Pause during business hours via the idle-12h rule** is intentionally permitted — the schedule runbook only pauses *outside* business hours. The autoscale runbook's idle check can pause during hours if a capacity is genuinely unused.
- **Approval latency**: Teams Action.Http buttons fire immediately; if an admin does not respond within 30 min (next autoscale pass) the action may be re-requested. Look at `PendingApprovals` KQL for stale ones.
