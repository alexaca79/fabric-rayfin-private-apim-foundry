metadata name = 'API Management gateway'
metadata description = 'APIM Standard v2 with a user-assigned identity, outbound VNet integration, and a Fabric gateway API whose backends resolve to the Fabric workspace private endpoint and a private SQL API.'

/* Common */

@description('Azure region for API Management (must match the VNet region).')
param location string

@description('Tags applied to every resource.')
param tags object

@description('API Management service name.')
param name string

@description('Publisher email shown on the API Management instance.')
param publisherEmail string

@description('Publisher name shown on the API Management instance.')
param publisherName string

/* Identity */

@description('Name of the existing user-assigned identity APIM uses to call Fabric.')
param identityName string

@description('Audience (App ID URI) that callers must request tokens for.')
param gatewayAudience string

@description('Application (client) ID of the gateway app registration. Accepted as an alternative audience for v2 tokens.')
param gatewayAppId string

@description('Object IDs of the managed identities allowed to call the gateway.')
param allowedObjectIds string[]

/* Networking */

@description('Public network access for the gateway. Can only be Disabled after the inbound private endpoint exists.')
@allowed([
  'Enabled'
  'Disabled'
])
param publicNetworkAccess string

@description('Subnet resource ID (delegated to Microsoft.Web/serverFarms) for outbound VNet integration.')
param integrationSubnetId string

/* Fabric */

@description('Fabric workspace ID (GUID).')
param fabricWorkspaceId string

@description('Fabric lakehouse ID (GUID).')
param fabricLakehouseId string

@description('Workspace-specific Fabric REST API host ({workspaceId}.z{xy}.w.api.fabric.microsoft.com).')
param fabricApiHost string

@description('Workspace-specific OneLake DFS host ({workspaceId}.z{xy}.dfs.fabric.microsoft.com).')
param fabricDfsHost string

/* SQL API */

@description('Default host name of the private SQL API web app.')
param sqlApiHost string

@secure()
@description('Shared secret APIM sends to the private SQL API.')
param sqlApiKey string

/* Foundry */

@description('Azure OpenAI host of the Foundry account ({account}.openai.azure.com), reached through its private endpoint.')
param foundryOpenAiHost string

@description('Foundry model deployment name used by the Foundry gateway API.')
param foundryModelDeploymentName string

@description('Object IDs allowed to call the Foundry gateway API (test runner, Fabric notebook or Rayfin app owners).')
param foundryAllowedObjectIds string[]

/* Variables */

var allowedObjectIdValues = join(map(allowedObjectIds, oid => '          <value>${oid}</value>'), '\n')
var apiPolicyXml = replace(loadTextContent('../policies/api-fabric-gateway.xml'), '__ALLOWED_OBJECT_IDS__', allowedObjectIdValues)
var foundryAllowedObjectIdValues = join(map(foundryAllowedObjectIds, oid => '          <value>${oid}</value>'), '\n')
var foundryApiPolicyXml = replace(loadTextContent('../policies/api-foundry-gateway.xml'), '__ALLOWED_OBJECT_IDS__', foundryAllowedObjectIdValues)
var sqlPolicyTemplate = loadTextContent('../policies/op-sql-api.xml')
var jsonResponse = [
  {
    statusCode: 200
    description: 'Success.'
    representations: [
      {
        contentType: 'application/json'
      }
    ]
  }
]

var operations = [
  {
    name: 'whoami'
    displayName: 'Gateway diagnostics'
    urlTemplate: '/whoami'
    description: 'Returns the validated caller identity and whether the request arrived through the APIM private endpoint.'
    queryParameters: []
    policy: loadTextContent('../policies/op-whoami.xml')
  }
  {
    name: 'get-workspace'
    displayName: 'Get Fabric workspace'
    urlTemplate: '/workspace'
    description: 'Gets the Fabric workspace through the workspace private endpoint.'
    queryParameters: []
    policy: loadTextContent('../policies/op-fabric-workspace.xml')
  }
  {
    name: 'list-items'
    displayName: 'List Fabric workspace items'
    urlTemplate: '/items'
    description: 'Lists the items in the Fabric workspace through the workspace private endpoint.'
    queryParameters: []
    policy: loadTextContent('../policies/op-fabric-items.xml')
  }
  {
    name: 'read-seed-file'
    displayName: 'Read lakehouse seed file'
    urlTemplate: '/lakehouse/seed-file'
    description: 'Reads a file from Files/seed in the lakehouse through the OneLake private endpoint.'
    queryParameters: [
      {
        name: 'name'
        type: 'string'
        required: true
        description: 'Seed file name, for example canary.json.'
      }
    ]
    policy: loadTextContent('../policies/op-onelake-seed-file.xml')
  }
  {
    name: 'sql-products'
    displayName: 'List products (SQL)'
    urlTemplate: '/sql/products'
    description: 'Lists products from the lakehouse SQL analytics endpoint.'
    queryParameters: []
    policy: replace(sqlPolicyTemplate, '__SQL_API_PATH__', '/api/products')
  }
  {
    name: 'sql-sales-by-category'
    displayName: 'Sales by category (SQL)'
    urlTemplate: '/sql/sales-by-category'
    description: 'Aggregates units and revenue by product category from the lakehouse SQL analytics endpoint.'
    queryParameters: []
    policy: replace(sqlPolicyTemplate, '__SQL_API_PATH__', '/api/sales-by-category')
  }
  {
    name: 'sql-canary'
    displayName: 'Canary code (SQL)'
    urlTemplate: '/sql/canary'
    description: 'Returns the canary verification row from the lakehouse SQL analytics endpoint.'
    queryParameters: []
    policy: replace(sqlPolicyTemplate, '__SQL_API_PATH__', '/api/canary')
  }
  {
    name: 'sql-diagnostics'
    displayName: 'SQL API network diagnostics'
    urlTemplate: '/sql/diag'
    description: 'Shows how the SQL API resolves the Fabric private endpoint host names.'
    queryParameters: []
    policy: replace(sqlPolicyTemplate, '__SQL_API_PATH__', '/api/diag')
  }
]

/* Resources */

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: identityName
}

resource apim 'Microsoft.ApiManagement/service@2024-05-01' = {
  name: name
  location: location
  tags: tags
  sku: {
    name: 'StandardV2'
    capacity: 1
  }
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identity.id}': {}
    }
  }
  properties: {
    publisherEmail: publisherEmail
    publisherName: publisherName
    publicNetworkAccess: publicNetworkAccess
    virtualNetworkType: 'External'
    virtualNetworkConfiguration: {
      subnetResourceId: integrationSubnetId
    }
  }
}

var namedValues = [
  {
    name: 'tenant-id'
    value: tenant().tenantId
    secret: false
  }
  {
    name: 'gateway-audience'
    value: gatewayAudience
    secret: false
  }
  {
    name: 'gateway-app-id'
    value: gatewayAppId
    secret: false
  }
  {
    name: 'fabric-workspace-id'
    value: fabricWorkspaceId
    secret: false
  }
  {
    name: 'fabric-lakehouse-id'
    value: fabricLakehouseId
    secret: false
  }
  {
    name: 'foundry-openai-host'
    value: foundryOpenAiHost
    secret: false
  }
  {
    name: 'foundry-model-deployment'
    value: foundryModelDeploymentName
    secret: false
  }
]

resource apimNamedValues 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = [
  for nv in namedValues: {
    parent: apim
    name: nv.name
    properties: {
      displayName: nv.name
      value: nv.value
      secret: nv.secret
    }
  }
]

resource apimIdentityClientIdNamedValue 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = {
  parent: apim
  name: 'apim-identity-client-id'
  properties: {
    displayName: 'apim-identity-client-id'
    value: identity.properties.clientId
    secret: false
  }
}

resource sqlApiKeyNamedValue 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = {
  parent: apim
  name: 'sqlapi-key'
  properties: {
    displayName: 'sqlapi-key'
    value: sqlApiKey
    secret: true
  }
}

resource backendFabricApi 'Microsoft.ApiManagement/service/backends@2024-05-01' = {
  parent: apim
  name: 'fabric-api'
  properties: {
    description: 'Fabric REST API through the workspace-level private endpoint.'
    protocol: 'http'
    url: 'https://${fabricApiHost}'
    tls: {
      validateCertificateChain: true
      validateCertificateName: true
    }
  }
}

resource backendOneLake 'Microsoft.ApiManagement/service/backends@2024-05-01' = {
  parent: apim
  name: 'onelake-dfs'
  properties: {
    description: 'OneLake DFS endpoint through the workspace-level private endpoint.'
    protocol: 'http'
    url: 'https://${fabricDfsHost}'
    tls: {
      validateCertificateChain: true
      validateCertificateName: true
    }
  }
}

resource backendSqlApi 'Microsoft.ApiManagement/service/backends@2024-05-01' = {
  parent: apim
  name: 'sql-api'
  properties: {
    description: 'Private SQL API (App Service private endpoint) that queries the Fabric SQL analytics endpoint.'
    protocol: 'http'
    url: 'https://${sqlApiHost}'
    tls: {
      validateCertificateChain: true
      validateCertificateName: true
    }
  }
}

resource api 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: apim
  name: 'fabric-gateway'
  properties: {
    displayName: 'Rayfin Fabric gateway'
    description: 'Private gateway to a Fabric workspace protected by workspace-level Private Link.'
    path: 'fabric'
    protocols: [
      'https'
    ]
    subscriptionRequired: false
    serviceUrl: 'https://${fabricApiHost}'
    type: 'http'
  }
}

resource apiPolicy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: api
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: apiPolicyXml
  }
  dependsOn: [
    apimNamedValues
    apimIdentityClientIdNamedValue
  ]
}

resource apiOperations 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = [
  for op in operations: {
    parent: api
    name: op.name
    properties: {
      displayName: op.displayName
      method: 'GET'
      urlTemplate: op.urlTemplate
      description: op.description
      request: {
        queryParameters: op.queryParameters
      }
      responses: jsonResponse
    }
  }
]

resource apiOperationPolicies 'Microsoft.ApiManagement/service/apis/operations/policies@2024-05-01' = [
  for (op, i) in operations: {
    parent: apiOperations[i]
    name: 'policy'
    properties: {
      format: 'rawxml'
      value: op.policy
    }
    dependsOn: [
      apiPolicy
      apimNamedValues
      apimIdentityClientIdNamedValue
      sqlApiKeyNamedValue
      backendFabricApi
      backendOneLake
      backendSqlApi
    ]
  }
]

/* Foundry gateway API (APIM -> Foundry model through the Foundry private endpoint) */

resource backendFoundryOpenAi 'Microsoft.ApiManagement/service/backends@2024-05-01' = {
  parent: apim
  name: 'foundry-openai'
  properties: {
    description: 'Foundry (Azure OpenAI v1) endpoint, resolved to the Foundry private endpoint through VNet integration.'
    protocol: 'http'
    url: 'https://${foundryOpenAiHost}/openai/v1'
    tls: {
      validateCertificateChain: true
      validateCertificateName: true
    }
  }
}

resource foundryApi 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: apim
  name: 'foundry-gateway'
  properties: {
    displayName: 'Rayfin Foundry gateway'
    description: 'Private gateway to a Foundry model deployment. Reachable only through APIM private endpoints, including Fabric managed private endpoints.'
    path: 'foundry'
    protocols: [
      'https'
    ]
    subscriptionRequired: false
    serviceUrl: 'https://${foundryOpenAiHost}/openai/v1'
    type: 'http'
  }
}

resource foundryApiPolicy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: foundryApi
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: foundryApiPolicyXml
  }
  dependsOn: [
    apimNamedValues
    apimIdentityClientIdNamedValue
  ]
}

resource foundryChatOperation 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = {
  parent: foundryApi
  name: 'chat'
  properties: {
    displayName: 'Chat with the Foundry model'
    method: 'POST'
    urlTemplate: '/chat'
    description: 'Sends {"prompt": "..."} to the Foundry model deployment and returns the answer with gateway evidence.'
    request: {
      representations: [
        {
          contentType: 'application/json'
        }
      ]
    }
    responses: jsonResponse
  }
}

resource foundryChatPolicy 'Microsoft.ApiManagement/service/apis/operations/policies@2024-05-01' = {
  parent: foundryChatOperation
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: loadTextContent('../policies/op-foundry-chat.xml')
  }
  dependsOn: [
    foundryApiPolicy
    apimNamedValues
    apimIdentityClientIdNamedValue
    backendFoundryOpenAi
  ]
}

resource foundryWhoamiOperation 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = {
  parent: foundryApi
  name: 'whoami'
  properties: {
    displayName: 'Gateway diagnostics'
    method: 'GET'
    urlTemplate: '/whoami'
    description: 'Returns the validated caller identity and which private endpoint connection the request arrived through.'
    responses: jsonResponse
  }
}

resource foundryWhoamiPolicy 'Microsoft.ApiManagement/service/apis/operations/policies@2024-05-01' = {
  parent: foundryWhoamiOperation
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: loadTextContent('../policies/op-whoami.xml')
  }
  dependsOn: [
    foundryApiPolicy
  ]
}

/* Outputs */

@description('API Management resource ID.')
output id string = apim.id

@description('API Management service name.')
output name string = apim.name

@description('Gateway host name.')
output gatewayHost string = '${apim.name}.azure-api.net'

@description('Base URL of the Fabric gateway API.')
output fabricGatewayBaseUrl string = 'https://${apim.name}.azure-api.net/${api.properties.path}'

@description('Base URL of the Foundry gateway API.')
output foundryGatewayBaseUrl string = 'https://${apim.name}.azure-api.net/${foundryApi.properties.path}'
