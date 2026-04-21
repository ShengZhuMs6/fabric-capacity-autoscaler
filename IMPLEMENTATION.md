# Implementation guide

End-to-end deployment + validation. Expected wall-clock time: **~2 hours**, of which ~30 min is active work.

---

## 0 · What you (the customer) need to provide

| Item | Who | Notes |
|---|---|---|
| Azure subscription for the hub | Cloud platform team | Any size; resources are tiny (~€15/month) |
| Resource group for the hub (or permission to create) | Cloud platform team | Recommend `rg-fabric-autoscaler` |
| Management Group ID covering every subscription that hosts Fabric capacities | Azure tenant admin | Needed for the custom role assignment |
| Owner / User Access Administrator on the MG | Azure tenant admin | One-time, for RBAC deploy only; can be removed after |
| Teams channel for approvals + an Incoming Webhook URL | PBI admin team | Channel should include both central team and capacity owners |
| (Optional) Azure Monitor Action Group email distribution | Ops team | For deploy-failure alerts |
| List of capacities where `FabricAutoPause=disabled` should be pre-set | PBI admins | Those running overnight pipelines |
| **Fabric Capacity Metrics app installed + a dedicated workspace hosting it** | Fabric admin | Primary metric source — see §1a |
| **"Service principals can use Power BI APIs" enabled in tenant settings** | Fabric admin | Needed for the MI to query the metrics dataset |
| **An AAD security group containing the Automation Account's managed identity, added as a Member of the Capacity Metrics workspace** | Fabric admin | Grants dataset read rights to the MI |

---

## 1a · Prepare the Fabric Capacity Metrics app (new — PRIMARY metric source)

1. Fabric portal → **Admin portal → Monitoring → Capacity metrics app → Install**.
2. Create a dedicated workspace (recommended name: `ws-fabric-metrics`) and move the installed app's semantic model + report there.
3. Open the semantic model → **Settings → Gateway and cloud connections** → set credentials if required.
4. Wait for the first refresh to complete (≤ 30 min). Open the report and confirm the capacities you expect are visible.
5. Capture two values you will feed into the deploy script:
   - **Workspace ID** (GUID in the workspace URL)
   - **Dataset ID** of the "Fabric Capacity Metrics" semantic model (from Settings → dataset URL)
6. Fabric admin portal → **Tenant settings** →
   - Enable **"Service principals can use Power BI APIs"** (scope to the security group you'll create in step 7)
   - Enable **"Service principals can access read-only admin APIs"** (same scope)
7. Create an AAD security group (e.g. `sg-fabric-autoscaler-mi`), add the Automation Account's managed identity once it exists after step 3 of §3, then add this group as **Member** of `ws-fabric-metrics`.

> ⚠️ If Microsoft renames a measure in a future version of the Capacity Metrics app (e.g., `% Interactive Delay`), update the four measure references at the top of `Get-CapacitySignals` in `FabricOps.psm1`.

---

## 1 · Prerequisites (local machine)

```powershell
# PowerShell 7.2+, Az module 11+
Install-Module Az -Scope CurrentUser -Force
Install-Module Az.Fabric -Scope CurrentUser -AllowPrerelease -Force
az bicep install   # or bicep CLI installed

Connect-AzAccount -TenantId <tenant>
```

---

## 2 · Fill in parameters

Edit `bicep/parameters.example.json`:

```json
{
  "location":          { "value": "westeurope" },
  "prefix":            { "value": "fabscl" },
  "teamsWebhookUrl":   { "value": "<paste incoming webhook URL>" },
  "globalMaxSku":      { "value": "F128" },
  "globalMinSku":      { "value": "F4" },
  "cooldownMinutes":   { "value": 30 },
  "idlePauseHours":    { "value": 12 },
  "dailyScaleUpBudget":{ "value": 4 }
}
```

---

## 3 · Deploy

From the repo root:

```powershell
pwsh scripts/Deploy-FabricAutoscaler.ps1 `
  -SubscriptionId             "<hub-subscription-guid>" `
  -ResourceGroupName          "rg-fabric-autoscaler" `
  -ManagementGroupId          "<mg-id>" `
  -Location                   "westeurope" `
  -CapacityMetricsWorkspaceId "<pbi-workspace-guid>" `
  -CapacityMetricsDatasetId   "<pbi-dataset-guid>"
```

The two `CapacityMetrics*` IDs are written into Automation Variables `CapacityMetricsWorkspaceId` and `CapacityMetricsDatasetId`, consumed by the runbook's DAX queries. You can change them later (e.g., if the app is moved) by editing the variables — no redeploy.

The script will:

1. Deploy the RG-scoped Bicep (LAW, DCR, Automation, Logic App).
2. Package and upload the `FabricOps` PowerShell module to a temporary storage account.
3. Upload and publish all three runbooks.
4. Create webhooks for the autoscale and approval runbooks; inject the autoscale URL into the Logic App and store the approval URL as a secure Automation Variable.
5. Deploy the MG-scoped custom role + assignment.

**Expected output:** `✅ Deployment complete.`

---

## 4 · Tag your capacities

Nothing auto-enrolls with overrides — only the opt-out tag works by absence. For each capacity that needs special treatment:

```powershell
# Example: production capacity with overnight pipelines, ceiling F32
Update-AzTag -ResourceId "/subscriptions/.../capacities/prodfabric01" `
  -Tag @{
    FabricMaxSku          = 'F32'
    FabricAutoPause       = 'disabled'
    FabricBusinessHours   = '24x7'
    FabricTimeZone        = 'Europe/Copenhagen'
  } -Operation Merge
```

Bulk-enroll-with-overrides via Azure Policy recommended — `audit` mode until PBI admins confirm tags.

---

## 5 · Validate

### 5a · Smoke test the autoscale runbook

```powershell
Start-AzAutomationRunbook -Name 'Invoke-FabricAutoscale' `
  -ResourceGroupName rg-fabric-autoscaler -AutomationAccountName <aa-name> -Wait
```

Expected: `Evaluating N enrolled capacities…` with per-capacity verdicts. No errors.

### 5b · Confirm Logic App is firing

Portal → Logic App `fabscl-trigger-*` → **Run history**. You should see a green run every minute.

### 5c · Simulate a scale-up

1. Identify a low-traffic dev capacity at F2/F4.
2. In a Fabric notebook, run a load-generator (`spark.range(1e9).count()`) and wait for the Capacity Metrics app to refresh (up to 15 min; you can force it in the metrics workspace).
3. Within 5 min the runbook should log a `ScaleUp` action.
4. Query in Log Analytics:
   ```kql
   FabricScaleActions_CL | where CapacityName == 'yourdevcap' | order by TimeGenerated desc
   ```

### 5d · Test approval flow

Temporarily set `dailyScaleUpBudget` to `0`:
```powershell
Set-AzAutomationVariable -ResourceGroupName rg-fabric-autoscaler -AutomationAccountName <aa> `
  -Name DailyScaleUpBudget -Value "0" -Encrypted $false
```
Trigger load again. You should see a Teams card; click **Approve** → capacity scales → row appears with `Actor='Approval'`. Revert the variable.

### 5e · Test scheduled pause

Tag a dev capacity with `FabricBusinessHours=08-09` (1-hour window), wait until current local time is outside the window, and watch the schedule runbook pause it within 15 min.

---

## 6 · Build the Power BI report

1. Power BI Desktop → Get Data → **Azure Monitor Logs** → workspace ID from deployment output.
2. Paste each KQL from `power-bi/queries.kql` into its own query.
3. Build visuals as per `power-bi/report-spec.md`.
4. Publish to a shared workspace; configure RLS roles if central team + PBI admins should see different slices.

---

## 7 · Handover checklist

- [ ] Runbooks appear as **Published** in the Automation Account
- [ ] Logic App shows ≥ 1 successful run/min for 1 hour
- [ ] Log Analytics query returns ≥ 1 action row after a simulated load
- [ ] Teams channel receives a test approval card and button click lands a row with `Actor='Approval'`
- [ ] MG-scoped role assignment visible in Azure Portal → Management Groups → Access control
- [ ] PBI report published and shared with central + admin teams
- [ ] Runbook source committed to the customer's Azure DevOps / GitHub repo with source-control integration enabled on the Automation Account

---

## 8 · Day-2 operations

| Task | How |
|---|---|
| **Opt a capacity out** | Add tag `FabricAutoScale=disabled` + `Justification=<reason>` |
| **Raise a ceiling temporarily** | Set `FabricMaxSku=F256` on that capacity |
| **Pause everything for a maintenance window** | Disable the Logic App trigger + disable the schedule runbook |
| **Update pricing** | Edit `$script:SkuPricePerHourEUR` in `FabricOps.psm1`, re-upload module |
| **Tune thresholds** | Change Automation Variables (`CooldownMinutes`, `IdlePauseHours`, `DailyScaleUpBudget`) — no redeploy |
| **Debug a decision** | Verbose runbook output → Automation → Jobs → All Logs |

---

## 9 · Decommission

```powershell
Remove-AzManagementGroupDeployment -ManagementGroupId <mg> -Name <rbac-deployment-name>
Remove-AzResourceGroup -Name rg-fabric-autoscaler -Force
# Capacities return to manual control immediately — no cleanup of tags required.
```
