// =============================================================================
// Management-Group-scoped RBAC for the Fabric Autoscaler managed identity.
// Grants the Automation Account's MI the rights to read/scale/pause all Fabric
// capacities across every subscription under the management group.
// =============================================================================

targetScope = 'managementGroup'

@description('Object (principal) ID of the Automation Account system-assigned managed identity.')
param automationPrincipalId string

@description('Management Group ID where the capacities live.')
param managementGroupId string = managementGroup().name

// Built-in "Reader" role — needed for Resource Graph discovery
var readerRoleId = 'acdd72a7-3385-48ef-bd42-f606fba81ae7'

// Custom role: Fabric Capacity Operator (scale/suspend/resume only)
resource fabricOperatorRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(managementGroupId, 'FabricCapacityOperator')
  properties: {
    roleName: 'Fabric Capacity Operator (Autoscaler)'
    description: 'Read, scale, suspend, and resume Microsoft.Fabric/capacities. No create/delete.'
    type: 'CustomRole'
    assignableScopes: [ managementGroup().id ]
    permissions: [
      {
        actions: [
          'Microsoft.Fabric/capacities/read'
          'Microsoft.Fabric/capacities/write'       // PATCH for SKU change (not PUT — no create)
          'Microsoft.Fabric/capacities/suspend/action'
          'Microsoft.Fabric/capacities/resume/action'
          'Microsoft.Resources/subscriptions/read'
          'Microsoft.Resources/subscriptions/resourceGroups/read'
          'Microsoft.Insights/metrics/read'
          'Microsoft.Insights/metricDefinitions/read'
        ]
        notActions: [
          'Microsoft.Fabric/capacities/delete'
        ]
        dataActions: []
        notDataActions: []
      }
    ]
  }
}

resource fabricOperatorAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(managementGroupId, automationPrincipalId, 'FabricCapacityOperator')
  properties: {
    principalId: automationPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: fabricOperatorRole.id
  }
}

resource readerAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(managementGroupId, automationPrincipalId, 'Reader')
  properties: {
    principalId: automationPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', readerRoleId)
  }
}

output customRoleId string = fabricOperatorRole.id
