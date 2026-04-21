// =============================================================================
// Fabric Capacity Autoscaler — main deployment
// Deploys: Log Analytics + DCR/DCE, Automation Account, runbooks, Logic App
// trigger, schedules, variables.
// RBAC at Management Group scope is deployed separately via rbac-mg.bicep.
// =============================================================================

targetScope = 'resourceGroup'

@description('Azure region for all resources.')
param location string = resourceGroup().location

@description('Prefix for all resource names. Keep short (<= 12 chars).')
@maxLength(12)
param prefix string = 'fabscl'

@description('Teams Incoming Webhook URL for admin notifications and approvals.')
@secure()
param teamsWebhookUrl string

@description('Global max SKU ceiling (overridable per-capacity via FabricMaxSku tag).')
@allowed([ 'F4', 'F8', 'F16', 'F32', 'F64', 'F128' ])
param globalMaxSku string = 'F128'

@description('Global min SKU floor (overridable per-capacity via FabricMinSku tag).')
@allowed([ 'F2', 'F4', 'F8', 'F16' ])
param globalMinSku string = 'F4'

@description('Cooldown window in minutes between scale actions on the same capacity.')
param cooldownMinutes int = 30

@description('Idle threshold in hours before a floor-level capacity is paused.')
param idlePauseHours int = 12

@description('Maximum silent scale-ups per capacity per day (further scales require approval).')
param dailyScaleUpBudget int = 4

@description('Power BI workspace ID hosting the Fabric Capacity Metrics app (primary metric source).')
param capacityMetricsWorkspaceId string

@description('Semantic model ID of the Fabric Capacity Metrics app.')
param capacityMetricsDatasetId string

@description('Minutes of quiet (no delay/rejection, CU<2%) required before a scale-DOWN or PAUSE is allowed.')
param scaleDownRequiresIdleMin int = 5

var uniq            = uniqueString(resourceGroup().id, prefix)
var lawName         = '${prefix}-law-${uniq}'
var dceName         = '${prefix}-dce-${uniq}'
var dcrName         = '${prefix}-dcr-${uniq}'
var automationName  = '${prefix}-aa-${uniq}'
var logicAppName    = '${prefix}-trigger-${uniq}'
var customTableName = 'FabricScaleActions_CL'

// ---------- Log Analytics Workspace ----------
resource law 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: lawName
  location: location
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 90
    features: { enableLogAccessUsingOnlyResourcePermissions: true }
  }
}

// Custom table for scale actions (Logs Ingestion API target)
resource customTable 'Microsoft.OperationalInsights/workspaces/tables@2023-09-01' = {
  parent: law
  name: customTableName
  properties: {
    schema: {
      name: customTableName
      columns: [
        { name: 'TimeGenerated',         type: 'datetime' }
        { name: 'CapacityId',            type: 'string' }
        { name: 'CapacityName',          type: 'string' }
        { name: 'SubscriptionId',        type: 'string' }
        { name: 'Region',                type: 'string' }
        { name: 'Action',                type: 'string' }   // ScaleUp, ScaleDown, Pause, Resume, ApprovalRequested, Skipped
        { name: 'FromSku',               type: 'string' }
        { name: 'ToSku',                 type: 'string' }
        { name: 'Reason',                type: 'string' }
        { name: 'CpuPercent',            type: 'real'   }   // CU% (avg last 10m) — kept name for PBI compatibility
        { name: 'InteractiveDelay',      type: 'real'   }   // % in last 2m
        { name: 'InteractiveRejection',  type: 'real'   }   // % in last 2m
        { name: 'BackgroundRejection',   type: 'real'   }   // % in last 5m
        { name: 'TransitionSeconds',     type: 'int'    }   // seconds from PATCH to Active
        { name: 'TransitionHealthy',     type: 'bool'   }   // reached Active within timeout
        { name: 'HourlyCostDeltaEUR',    type: 'real'   }   // negative = saving
        { name: 'BaselineSku',           type: 'string' }
        { name: 'ApprovalRequired',      type: 'bool'   }
        { name: 'Actor',                 type: 'string' }   // Autoscale | Schedule | Approval
        { name: 'CorrelationId',         type: 'string' }
      ]
    }
    retentionInDays: 365
    totalRetentionInDays: 365
  }
}

// ---------- Data Collection Endpoint + Rule ----------
resource dce 'Microsoft.Insights/dataCollectionEndpoints@2022-06-01' = {
  name: dceName
  location: location
  properties: {
    networkAcls: { publicNetworkAccess: 'Enabled' }
  }
}

resource dcr 'Microsoft.Insights/dataCollectionRules@2022-06-01' = {
  name: dcrName
  location: location
  properties: {
    dataCollectionEndpointId: dce.id
    streamDeclarations: {
      'Custom-FabricScaleActions_CL': {
        columns: [
          { name: 'TimeGenerated',      type: 'datetime' }
          { name: 'CapacityId',         type: 'string' }
          { name: 'CapacityName',       type: 'string' }
          { name: 'SubscriptionId',     type: 'string' }
          { name: 'Region',             type: 'string' }
          { name: 'Action',             type: 'string' }
          { name: 'FromSku',            type: 'string' }
          { name: 'ToSku',              type: 'string' }
          { name: 'Reason',             type: 'string' }
          { name: 'CpuPercent',         type: 'real' }
          { name: 'InteractiveDelay',   type: 'real' }
          { name: 'InteractiveRejection', type: 'real' }
          { name: 'BackgroundRejection',  type: 'real' }
          { name: 'TransitionSeconds',  type: 'int' }
          { name: 'TransitionHealthy',  type: 'bool' }
          { name: 'HourlyCostDeltaEUR', type: 'real' }
          { name: 'BaselineSku',        type: 'string' }
          { name: 'ApprovalRequired',   type: 'bool' }
          { name: 'Actor',              type: 'string' }
          { name: 'CorrelationId',      type: 'string' }
        ]
      }
    }
    destinations: {
      logAnalytics: [
        { workspaceResourceId: law.id, name: 'law' }
      ]
    }
    dataFlows: [
      {
        streams: [ 'Custom-FabricScaleActions_CL' ]
        destinations: [ 'law' ]
        transformKql: 'source'
        outputStream: 'Custom-${customTableName}'
      }
    ]
  }
  dependsOn: [ customTable ]
}

// ---------- Automation Account (system-assigned MI) ----------
resource automation 'Microsoft.Automation/automationAccounts@2023-11-01' = {
  name: automationName
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    sku: { name: 'Basic' }
    publicNetworkAccess: true
  }
}

// Required PS modules. Az.Fabric is pulled from the gallery.
var requiredModules = [
  { name: 'Az.Accounts',       uri: 'https://www.powershellgallery.com/api/v2/package/Az.Accounts' }
  { name: 'Az.Resources',      uri: 'https://www.powershellgallery.com/api/v2/package/Az.Resources' }
  { name: 'Az.ResourceGraph',  uri: 'https://www.powershellgallery.com/api/v2/package/Az.ResourceGraph' }
  { name: 'Az.Monitor',        uri: 'https://www.powershellgallery.com/api/v2/package/Az.Monitor' }
  { name: 'Az.Automation',     uri: 'https://www.powershellgallery.com/api/v2/package/Az.Automation' }
]

resource modules 'Microsoft.Automation/automationAccounts/modules@2023-11-01' = [for m in requiredModules: {
  parent: automation
  name: m.name
  properties: {
    contentLink: { uri: m.uri }
  }
}]

// Shared FabricOps module (uploaded as PSM1 inside a zip via deploy script)
// Declared here so runbook dependencies are satisfied; content uploaded post-deploy.
resource fabricOpsModule 'Microsoft.Automation/automationAccounts/modules@2023-11-01' = {
  parent: automation
  name: 'FabricOps'
  properties: {
    contentLink: {
      // Placeholder; deploy script uploads the real package and republishes.
      uri: 'https://www.powershellgallery.com/api/v2/package/Az.Accounts'
    }
  }
}

// ---------- Variables (shared config) ----------
var vars = [
  { name: 'WorkspaceId',        value: law.properties.customerId, encrypted: false }
  { name: 'DceUri',             value: dce.properties.logsIngestion.endpoint, encrypted: false }
  { name: 'DcrImmutableId',     value: dcr.properties.immutableId, encrypted: false }
  { name: 'DcrStream',          value: 'Custom-FabricScaleActions_CL', encrypted: false }
  { name: 'TeamsWebhookUrl',    value: teamsWebhookUrl, encrypted: true }
  { name: 'GlobalMaxSku',       value: globalMaxSku, encrypted: false }
  { name: 'GlobalMinSku',       value: globalMinSku, encrypted: false }
  { name: 'CooldownMinutes',    value: string(cooldownMinutes), encrypted: false }
  { name: 'IdlePauseHours',     value: string(idlePauseHours), encrypted: false }
  { name: 'DailyScaleUpBudget', value: string(dailyScaleUpBudget), encrypted: false }
  { name: 'CapacityMetricsWorkspaceId', value: capacityMetricsWorkspaceId, encrypted: false }
  { name: 'CapacityMetricsDatasetId',   value: capacityMetricsDatasetId,   encrypted: false }
  { name: 'ScaleDownRequiresIdleMin',   value: string(scaleDownRequiresIdleMin), encrypted: false }
]

resource automationVars 'Microsoft.Automation/automationAccounts/variables@2023-11-01' = [for v in vars: {
  parent: automation
  name: v.name
  properties: {
    value: '"${v.value}"'
    isEncrypted: v.encrypted
  }
}]

// ---------- Runbooks ----------
var runbooks = [
  { name: 'Invoke-FabricAutoscale',        file: '../runbooks/Invoke-FabricAutoscale.ps1' }
  { name: 'Invoke-FabricSchedule',         file: '../runbooks/Invoke-FabricSchedule.ps1' }
  { name: 'Invoke-FabricApprovalCallback', file: '../runbooks/Invoke-FabricApprovalCallback.ps1' }
]

resource autoscaleRb 'Microsoft.Automation/automationAccounts/runbooks@2023-11-01' = {
  parent: automation
  name: 'Invoke-FabricAutoscale'
  location: location
  properties: {
    runbookType: 'PowerShell72'
    logProgress: false
    logVerbose: true
    publishContentLink: { uri: 'https://raw.githubusercontent.com/PLACEHOLDER/runbooks/main/Invoke-FabricAutoscale.ps1' }
  }
}

resource scheduleRb 'Microsoft.Automation/automationAccounts/runbooks@2023-11-01' = {
  parent: automation
  name: 'Invoke-FabricSchedule'
  location: location
  properties: {
    runbookType: 'PowerShell72'
    logProgress: false
    logVerbose: true
    publishContentLink: { uri: 'https://raw.githubusercontent.com/PLACEHOLDER/runbooks/main/Invoke-FabricSchedule.ps1' }
  }
}

resource approvalRb 'Microsoft.Automation/automationAccounts/runbooks@2023-11-01' = {
  parent: automation
  name: 'Invoke-FabricApprovalCallback'
  location: location
  properties: {
    runbookType: 'PowerShell72'
    logProgress: false
    logVerbose: true
    publishContentLink: { uri: 'https://raw.githubusercontent.com/PLACEHOLDER/runbooks/main/Invoke-FabricApprovalCallback.ps1' }
  }
}

// Webhook exposing the autoscale runbook to the Logic App trigger.
// NOTE: webhooks cannot be fully created in ARM/Bicep (token generated at runtime).
// The deploy script creates the webhook post-deployment and writes its URL to the Logic App.

// ---------- Hourly fallback schedule (resilience) ----------
resource hourlySched 'Microsoft.Automation/automationAccounts/schedules@2023-11-01' = {
  parent: automation
  name: 'FabricAutoscale-HourlyFallback'
  properties: {
    startTime: dateTimeAdd(utcNow(), 'PT1H')
    frequency: 'Hour'
    interval: 1
    timeZone: 'UTC'
  }
}

resource hourlyJobLink 'Microsoft.Automation/automationAccounts/jobSchedules@2023-11-01' = {
  parent: automation
  name: guid(automation.id, 'autoscale-hourly')
  properties: {
    runbook: { name: autoscaleRb.name }
    schedule: { name: hourlySched.name }
  }
}

// ---------- Business-hours schedule (pause/resume every 15 min — evaluates tags) ----------
resource scheduleSched 'Microsoft.Automation/automationAccounts/schedules@2023-11-01' = {
  parent: automation
  name: 'FabricSchedule-Every15Min'
  properties: {
    startTime: dateTimeAdd(utcNow(), 'PT15M')
    frequency: 'Hour'  // Automation minimum is 1h; runbook loops internally for sub-hour granularity
    interval: 1
    timeZone: 'UTC'
  }
}

resource scheduleJobLink 'Microsoft.Automation/automationAccounts/jobSchedules@2023-11-01' = {
  parent: automation
  name: guid(automation.id, 'schedule-hourly')
  properties: {
    runbook: { name: scheduleRb.name }
    schedule: { name: scheduleSched.name }
  }
}

// ---------- Logic App: 1-minute trigger for autoscale runbook ----------
// Webhook URL is injected post-deployment via deploy script (cannot be generated in Bicep).
resource logicApp 'Microsoft.Logic/workflows@2019-05-01' = {
  name: logicAppName
  location: location
  properties: {
    state: 'Enabled'
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      parameters: {
        runbookWebhookUrl: {
          type: 'securestring'
          defaultValue: 'PENDING_POST_DEPLOY'
        }
      }
      triggers: {
        EveryMinute: {
          type: 'Recurrence'
          recurrence: { frequency: 'Minute', interval: 1 }
        }
      }
      actions: {
        CallAutoscaleRunbook: {
          type: 'Http'
          inputs: {
            method: 'POST'
            uri: '@parameters(\'runbookWebhookUrl\')'
            body: { trigger: 'LogicApp', correlationId: '@guid()' }
          }
          retryPolicy: { type: 'exponential', count: 2, interval: 'PT10S' }
        }
      }
    }
  }
}

// ---------- Outputs ----------
output automationAccountName string = automation.name
output automationPrincipalId string = automation.identity.principalId
output workspaceId           string = law.id
output logicAppName          string = logicApp.name
output dceUri                string = dce.properties.logsIngestion.endpoint
output dcrImmutableId        string = dcr.properties.immutableId
