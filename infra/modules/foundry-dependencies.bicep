metadata name = 'Foundry agent dependencies'
metadata description = 'Bring-your-own Cosmos DB (serverless), Azure AI Search, and Storage for a network-secured Foundry standard agent setup. Public network access is disabled on all three.'

/* Common */

@description('Azure region for the dependencies.')
param location string

@description('Tags applied to every resource.')
param tags object

/* Storage */

@description('Cosmos DB account name (thread storage).')
param cosmosName string

@description('Azure AI Search service name (vector store).')
param searchName string

@description('Storage account name (file storage).')
param storageName string

resource cosmos 'Microsoft.DocumentDB/databaseAccounts@2024-11-15' = {
  name: cosmosName
  location: location
  tags: tags
  kind: 'GlobalDocumentDB'
  properties: {
    databaseAccountOfferType: 'Standard'
    consistencyPolicy: {
      defaultConsistencyLevel: 'Session'
    }
    locations: [
      {
        locationName: location
        failoverPriority: 0
        isZoneRedundant: false
      }
    ]
    capabilities: [
      {
        name: 'EnableServerless'
      }
    ]
    disableLocalAuth: true
    publicNetworkAccess: 'Disabled'
    enableAutomaticFailover: false
    enableMultipleWriteLocations: false
    minimalTlsVersion: 'Tls12'
  }
}

resource search 'Microsoft.Search/searchServices@2024-06-01-preview' = {
  name: searchName
  location: location
  tags: tags
  sku: {
    name: 'basic'
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    replicaCount: 1
    partitionCount: 1
    hostingMode: 'default'
    publicNetworkAccess: 'disabled'
    disableLocalAuth: false
    authOptions: {
      aadOrApiKey: {
        aadAuthFailureMode: 'http401WithBearerChallenge'
      }
    }
    networkRuleSet: {
      bypass: 'None'
      ipRules: []
    }
    semanticSearch: 'disabled'
  }
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageName
  location: location
  tags: tags
  kind: 'StorageV2'
  sku: {
    name: 'Standard_LRS'
  }
  properties: {
    minimumTlsVersion: 'TLS1_2'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    supportsHttpsTrafficOnly: true
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      bypass: 'AzureServices'
      defaultAction: 'Deny'
    }
  }
}

/* Outputs */

@description('Cosmos DB account resource ID.')
output cosmosId string = cosmos.id

@description('Azure AI Search resource ID.')
output searchId string = search.id

@description('Storage account resource ID.')
output storageId string = storage.id
