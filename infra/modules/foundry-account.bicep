metadata name = 'Foundry account'
metadata description = 'Microsoft Foundry (AIServices) account with agent network injection into a delegated subnet and a small model deployment.'

/* Common */

@description('Azure region for the Foundry account (must match the VNet region).')
param location string

@description('Tags applied to every resource.')
param tags object

@description('Foundry account name, also used as the custom subdomain.')
param name string

/* Networking */

@description('Public network access for the Foundry account endpoints.')
@allowed([
  'Enabled'
  'Disabled'
])
param publicNetworkAccess string

@description('Subnet resource ID (delegated to Microsoft.App/environments) used for agent network injection.')
param agentSubnetId string

/* Compute */

@description('Model name to deploy.')
param modelName string

@description('Model version to deploy.')
param modelVersion string

@description('Model deployment SKU, for example GlobalStandard.')
param modelSkuName string

@description('Model deployment capacity in thousands of tokens per minute.')
param modelCapacity int

resource account 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' = {
  name: name
  location: location
  tags: tags
  kind: 'AIServices'
  sku: {
    name: 'S0'
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    allowProjectManagement: true
    customSubDomainName: name
    publicNetworkAccess: publicNetworkAccess
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
      ipRules: []
      virtualNetworkRules: []
    }
    networkInjections: [
      {
        scenario: 'agent'
        subnetArmId: agentSubnetId
        useMicrosoftManagedNetwork: false
      }
    ]
    disableLocalAuth: true
  }
}

resource modelDeployment 'Microsoft.CognitiveServices/accounts/deployments@2025-04-01-preview' = {
  parent: account
  name: modelName
  sku: {
    name: modelSkuName
    capacity: modelCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: modelName
      version: modelVersion
    }
    versionUpgradeOption: 'NoAutoUpgrade'
  }
}

/* Outputs */

@description('Foundry account resource ID.')
output id string = account.id

@description('Foundry account name.')
output name string = account.name

@description('Model deployment name.')
output modelDeploymentName string = modelDeployment.name
