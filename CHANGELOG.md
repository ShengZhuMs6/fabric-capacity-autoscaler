# Changelog

All notable changes to this project are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.0] — 2026-04-21

Initial public release.

### Added

**Decision engine**
- Azure Automation runbook `Invoke-FabricAutoscale` triggered every 1 minute via a consumption-plan Logic App (Automation's minimum schedule is 1 hour, so a Logic App wraps it).
- Rules driven by Fabric throttling signals rather than raw CPU:
  - `% Interactive Rejection > 0` for 2 min → **+2 tiers** (users being rejected)
  - `% Background Rejection > 0` for 5 min → +1 tier
  - `% Interactive Delay > 10%` for 2 min → +1 tier
  - `% CU Used > 85%` for 10 min → +1 tier (safety net for metric lag)
  - `% CU Used < 20%` for 10 min **and** quiet → −1 tier
  - At floor and `% CU Used < 5%` for 12 h → pause (activity-aware)
- `Invoke-FabricSchedule` for business-hours pause/resume driven by per-capacity `FabricBusinessHours` / `FabricTimeZone` tags.
- `Invoke-FabricApprovalCallback` webhook handler for Teams Action.Http approval buttons.

**Signal and control sources**
- Metrics sourced from the **Fabric Capacity Metrics** semantic model via Power BI REST `executeQueries` (DAX), not Azure Monitor platform metrics — the only supported path to rejection/delay signals today.
- Capacity discovery via **Azure Resource Graph** with opt-out filter (`FabricAutoScale=disabled`).
- SKU transitions via the Fabric ARM REST API: graceful `PATCH sku` (online operation, not a full restart), `POST /suspend`, `POST /resume`, with a `Wait-CapacityActive` health probe and logged transition duration.
- Quiet-window guard gates non-urgent actions (scale-down, pause); scale-ups fire immediately because users are already being throttled.

**Governance**
- Per-capacity tag schema: `FabricAutoScale`, `FabricMaxSku`, `FabricMinSku`, `FabricAutoPause`, `FabricBusinessHours`, `FabricTimeZone`.
- Global `FabricMaxSku` / `FabricMinSku` ceilings (default `F128` / `F4`).
- 30-minute cooldown between actions per capacity (anti-flap).
- Daily scale-up budget of 4 per capacity; 5th scale-up or any target ≥ F64 requires Teams adaptive-card approval.

**Infrastructure**
- Bicep template (`bicep/main.bicep`) deploying Log Analytics workspace + DCR/DCE, Automation account with system-assigned managed identity, three runbooks, FabricOps module, consumption-plan Logic App, and all Automation Variables.
- Management-group-scoped custom RBAC role (`bicep/rbac-mg.bicep`) granting the Automation MI the minimum Fabric control-plane rights.
- One-shot deployer `scripts/Deploy-FabricAutoscaler.ps1`.

**Telemetry and reporting**
- 20-column custom Log Analytics table `FabricScaleActions_CL` written via the Logs Ingestion API.
- Seven reference KQL queries (`power-bi/queries.kql`) covering action log, tier history, MTD savings, flap detection, pending approvals, transition health, and opt-out exposure.
- Power BI PBIP project (`power-bi/FabricAutoscaler.pbip`) with a production-ready semantic model (four tables, eight measures, DirectQuery + composite model) and a scaffolded two-page report. Report visuals are added by the user per `report-spec.md`.

**Quality**
- Pester tests for SKU math and quiet-window logic (`tests/FabricOps.Tests.ps1`).
- Static cross-file validator (`working/validate.py`) that checks JSON well-formedness, PowerShell brace balance, Bicep parameter coverage, DCR↔LAW↔code column consistency, and Automation Variables read-vs-declared.
- Azure DevOps pipeline (`azure-pipelines.yml`) for internal forks: validate + deploy with OIDC.
- GitHub Actions workflow (`.github/workflows/validate.yml`) for public forks: PSScriptAnalyzer, Bicep build, Pester, JSON/PBIP well-formedness, adaptive-card schema, gitleaks secret scan.

**Documentation**
- `README.md`, `IMPLEMENTATION.md` (step-by-step deployment + test plan, including Capacity Metrics app prerequisites), `power-bi/README.md`, and `docs/architecture.png`.
- Azure-Samples compliance: `LICENSE` (MIT), `SECURITY.md`, `CODE_OF_CONDUCT.md`, `CONTRIBUTING.md`, README YAML front-matter.

### Known limitations

- Measure names in the Fabric Capacity Metrics app are hardcoded in one helper (`Get-CapacitySignals` in `FabricOps.psm1`). If Microsoft renames them in a future app release, update the four references there.
- Hourly SKU pricing is hardcoded in `FabricOps.psm1` (EUR). Refresh yearly or wire to the retail prices API for dynamic pricing.
- Teams `Action.Http` approval responses have no hard deadline — if an admin does not respond within one autoscale pass (1 min), the action may be re-requested. Stale entries surface in the `PendingApprovals` KQL.
- PATCH for SKU change causes a ~5-second pause on query/refresh workloads during the transition. Scale-down and pause are gated behind a quiet window so they never hit active users; scale-up fires immediately because the cost of continued throttling exceeds 5 s of transition.

[1.0.0]: https://github.com/Azure-Samples/fabric-capacity-autoscaler/releases/tag/v1.0.0
