metadata name = 'Foundry project capability host'
metadata description = 'Binds the project to its bring-your-own thread, file, and vector storage so agents run in the network-injected standard setup.'

/* Resources */

@description('Existing Foundry account name.')
param accountName string

@description('Existing Foundry project name.')
param projectName string

@description('Capability host name.')
param capabilityHostName string

@description('Cosmos DB connection name (thread storage).')
param cosmosConnectionName string

@description('Storage connection name (file storage).')
param storageConnectionName string

@description('Azure AI Search connection name (vector store).')
param searchConnectionName string

resource account 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' existing = {
  name: accountName
}

resource project 'Microsoft.CognitiveServices/accounts/projects@2025-04-01-preview' existing = {
  parent: account
  name: projectName
}

resource capabilityHost 'Microsoft.CognitiveServices/accounts/projects/capabilityHosts@2025-04-01-preview' = {
  parent: project
  name: capabilityHostName
  properties: {
    // The published Bicep type omits capabilityHostKind, but the API requires it.
    #disable-next-line BCP037
    capabilityHostKind: 'Agents'
    threadStorageConnections: [
      cosmosConnectionName
    ]
    storageConnections: [
      storageConnectionName
    ]
    vectorStoreConnections: [
      searchConnectionName
    ]
  }
}

/* Outputs */

@description('Capability host name.')
output name string = capabilityHost.name
