metadata name = 'Foundry project'
metadata description = 'Foundry project with bring-your-own Cosmos DB, Storage, and AI Search connections plus an OpenAPI connection that authenticates to the private APIM gateway with the project managed identity.'

/* Common */

@description('Azure region for the project.')
param location string

@description('Tags applied to every resource.')
param tags object

@description('Existing Foundry account name.')
param accountName string

@description('Project name.')
param projectName string

/* Storage */

@description('Existing Cosmos DB account name used for thread storage.')
param cosmosName string

@description('Existing Azure AI Search service name used for vector stores.')
param searchName string

@description('Existing Storage account name used for agent files.')
param storageName string

/* Gateway */

@description('Name of the OpenAPI project connection to the APIM gateway.')
param gatewayConnectionName string

@description('Base URL of the Fabric gateway API on APIM.')
param gatewayBaseUrl string

@description('Audience the project managed identity requests when calling the gateway.')
param gatewayAudience string

resource account 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' existing = {
  name: accountName
}

resource cosmos 'Microsoft.DocumentDB/databaseAccounts@2024-11-15' existing = {
  name: cosmosName
}

resource search 'Microsoft.Search/searchServices@2024-06-01-preview' existing = {
  name: searchName
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: storageName
}

resource project 'Microsoft.CognitiveServices/accounts/projects@2025-04-01-preview' = {
  parent: account
  name: projectName
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    displayName: 'Rayfin Fabric private link test'
    description: 'Network-secured agent project that reaches Fabric through a private APIM gateway.'
  }
}

resource cosmosConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2025-04-01-preview' = {
  parent: project
  name: cosmosName
  properties: {
    category: 'CosmosDB'
    target: cosmos.properties.documentEndpoint
    authType: 'AAD'
    metadata: {
      ApiType: 'Azure'
      ResourceId: cosmos.id
      location: cosmos.location
    }
  }
}

resource storageConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2025-04-01-preview' = {
  parent: project
  name: storageName
  properties: {
    category: 'AzureStorageAccount'
    target: storage.properties.primaryEndpoints.blob
    authType: 'AAD'
    metadata: {
      ApiType: 'Azure'
      ResourceId: storage.id
      location: storage.location
    }
  }
}

resource searchConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2025-04-01-preview' = {
  parent: project
  name: searchName
  properties: {
    category: 'CognitiveSearch'
    target: 'https://${searchName}.search.windows.net'
    authType: 'AAD'
    metadata: {
      ApiType: 'Azure'
      ResourceId: search.id
      location: search.location
    }
  }
}

// ProjectManagedIdentity connections are newer than the published Bicep types, so the body is untyped.
resource gatewayConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2025-06-01' = {
  parent: project
  name: gatewayConnectionName
  properties: any({
    category: 'OpenAPI'
    authType: 'ProjectManagedIdentity'
    target: gatewayBaseUrl
    audience: gatewayAudience
    metadata: {
      type: 'openapi'
    }
  })
}

/* Outputs */

@description('Project name.')
output name string = project.name

@description('Project resource ID.')
output id string = project.id

@description('Object ID of the project system-assigned managed identity.')
output principalId string = project.identity.principalId

@description('Internal workspace ID of the project (32 hex characters).')
#disable-next-line BCP053
output internalId string = project.properties.internalId

@description('Foundry project endpoint used by the Agents SDK.')
output endpoint string = 'https://${accountName}.services.ai.azure.com/api/projects/${projectName}'

@description('Connection names for the bring-your-own agent resources.')
output connectionNames object = {
  cosmos: cosmosConnection.name
  storage: storageConnection.name
  search: searchConnection.name
}

@description('Full resource ID of the OpenAPI connection to the APIM gateway.')
output gatewayConnectionId string = gatewayConnection.id
