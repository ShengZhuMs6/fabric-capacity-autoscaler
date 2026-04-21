# Power BI assets

This folder contains a ready-to-open **PBIP (Power BI Project)** — the text-based Power BI format that works well in Git and CI. The semantic model is production-ready; the report file is **scaffolded** (two empty pages) and you add the visuals in Power BI Desktop.

## What's here

```
power-bi/
├── FabricAutoscaler.pbip                          Root pointer
├── FabricAutoscaler.SemanticModel/                Data model (ready)
│   ├── .platform
│   ├── definition.pbism
│   └── definition/
│       ├── database.tmdl
│       ├── model.tmdl                             Parameters + relationships
│       ├── cultures/en-US.tmdl
│       └── tables/
│           ├── Actions.tmdl                       DirectQuery over LAW (20 cols, 8 measures)
│           ├── SkuPrices.tmdl                     Hourly EUR prices (Import)
│           ├── DateTbl.tmdl                       Calendar 2024-2027 (Import)
│           └── OptOuts.tmdl                       Resource Graph (Import, 1h refresh)
├── FabricAutoscaler.Report/                       Report shell (scaffolded)
│   ├── .platform
│   ├── definition.pbir
│   └── definition/
│       ├── report.json
│       └── pages/
│           ├── pages.json
│           ├── Overview/page.json
│           └── CapacityDetail/page.json
├── queries.kql                                    Reference KQL (what the DirectQuery fetches)
└── report-spec.md                                 Visual layout specification
```

## First-time setup

1. **Power BI Desktop** (May 2024 or later) — PBIP support must be enabled:
   *File → Options → Preview features → **Power BI Project (.pbip) save option*** ✓
2. **Install these data connectors** (usually pre-installed):
   - Azure Data Explorer / Azure Monitor Logs
   - Azure Resource Graph (from the Power BI connector gallery)
3. Open `FabricAutoscaler.pbip`.

## Configure parameters

The model exposes one parameter: **`WorkspaceId`** — the GUID of the Log Analytics workspace created by the Bicep deployment (see `bicep/main.bicep` output `logAnalyticsWorkspaceId`).

- In Power BI Desktop: **Transform data → Manage parameters** → set `WorkspaceId` to the GUID.
- The `LogAnalyticsUri` expression in `model.tmdl` computes `https://api.loganalytics.io/v1/workspaces/<WorkspaceId>` and is used by every DirectQuery.

## Build the report visuals

Open `Overview` page and add the nine visuals per `report-spec.md`:

| # | Visual | Field / measure |
|---|---|---|
| 1 | KPI card | `Actions[MTD Savings EUR]` |
| 2 | KPI card | `Actions[Pending Approvals]` — conditional format red if > 0 |
| 3 | KPI card | `OptOuts[OptOut Count]` |
| 4 | Ribbon chart | Axis `Actions[TimeGenerated]` (hour) · Legend `Actions[CapacityName]` · Value `Actions[ToSku]` |
| 5 | Clustered bar | Axis `Actions[CapacityName]` · Value `Actions[MTD Savings EUR]` |
| 6 | Table | `TimeGenerated, CapacityName, Action, FromSku, ToSku, Reason, Actor` (sort desc by time, top 200) |
| 7 | Table | Filter `Actions[Action] = "ApprovalRequested"` minus approvals |
| 8 | Table | `OptOuts[Name, SubscriptionId, Sku, Justification]` |
| 9 | Card | Count of flap occurrences (custom DAX from `queries.kql` §5) |

Set **drill-through** from the capacity column to the `CapacityDetail` page.

Apply **RLS** by creating a `CapacityOwnerMapping` table and a role filtering `Actions[CapacityName]`.

## Save as PBIX (optional)

After adding visuals: **File → Save as** → `.pbix` — produces a binary that non-developers can open in the service without the PBIP preview flag.

## Publish to the service

- Publish to the same workspace that hosts the **Fabric Capacity Metrics** app, OR any Premium/Fabric-backed workspace (DirectQuery to Azure Monitor Logs requires Premium).
- Bind the dataset to a **service principal** or **Managed Identity** with Reader on the LAW and Azure Resource Graph.
- Enable scheduled refresh for the two Import tables (`SkuPrices` never changes; `DateTbl` never; `OptOuts` hourly).

## Troubleshooting

- *"Cannot connect to Azure Monitor"* — confirm the identity has **Log Analytics Reader** on the LAW resource.
- *"Empty data"* — no scale actions have run yet. Trigger the runbook manually once and recheck.
- *"Parameter WorkspaceId is required"* — you forgot step 3 above.
