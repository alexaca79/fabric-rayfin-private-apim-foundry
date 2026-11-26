metadata name = 'Rayfin Fabric workspace private link end-to-end test'
metadata description = 'Deploys a VNet, private DNS, a Fabric workspace-level private link, a private APIM Standard v2 gateway with outbound VNet integration, a private SQL API, and a network-injected Foundry agent environment that calls Fabric only through private endpoints.'

targetScope = 'resourceGroup'

/* Common */

@description('Azure region for all regional resources.')
param location string = resourceGroup().location

@description('Short lowercase prefix used in resource names.')
@minLength(3)
@maxLength(10)
param namePrefix string

@description('Tags applied to every resource that supports tags.')
param tags object = {}

/* Identity */

@description('Audience (App ID URI) of the gateway app registration that APIM requires on caller tokens.')
param gatewayAudience string

@description('Application (client) ID of the gateway app registration.')
param gatewayAppId string

/* Networking */

@description('Address space of the test VNet.')
param vnetAddressPrefix string = '10.70.0.0/16'

/* Fabric */

@description('Fabric workspace ID (GUID) protected by the workspace-level private link.')
param fabricWorkspaceId string

@description('Fabric lakehouse ID (GUID) that holds the seed data.')
param fabricLakehouseId string

@description('Lakehouse name, used as the SQL database name.')
param fabricLakehouseName string

@description('Fabric SQL analytics endpoint host for the workspace private link ({tenant}-{workspace}.z{xy}.datawarehouse.fabric.microsoft.com).')
param fabricSqlServerHost string

/* API Management */

@description('Publisher email for API Management.')
param apimPublisherEmail string

@description('Publisher name for API Management.')
param apimPublisherName string = 'Rayfin private link test'

@description('APIM public network access. Deploy with Enabled first; it can only be Disabled after the inbound private endpoint exists.')
@allowed([
  'Enabled'
  'Disabled'
])
param apimPublicNetworkAccess string = 'Enabled'

/* Security */

@secure()
@description('Shared secret APIM sends to the private SQL API.')
param sqlApiKey string

/* Foundry */

@description('Public network access for the Foundry account.')
@allowed([
  'Enabled'
  'Disabled'
])
param foundryPublicNetworkAccess string = 'Disabled'

@description('Model to deploy for the agent.')
param foundryModelName string = 'gpt-5.4-nano'

@description('Model version to deploy.')
param foundryModelVersion string = '2026-03-17'

@description('Model deployment SKU.')
param foundryModelSkuName string = 'GlobalStandard'

@description('Model deployment capacity in thousands of tokens per minute.')
param foundryModelCapacity int = 50

@description('Creates the Foundry project capability host. Set to false on redeploys when it already exists, because capability hosts cannot be updated in place.')
param deployCapabilityHost bool = true

/* Fabric bridge */

@description('Object IDs of the users that own the Rayfin app and run the Fabric bridge notebook. They may call the Foundry gateway with Power BI audience tokens.')
param fabricCallerObjectIds string[] = []

/* Variables */

var suffix = substring(uniqueString(resourceGroup().id, namePrefix), 0, 5)
var workspaceIdNoDash = toLower(replace(fabricWorkspaceId, '-', ''))
var workspaceZone = 'z${substring(workspaceIdNoDash, 0, 2)}'

var fabricHosts = {
  api: '${workspaceIdNoDash}.${workspaceZone}.w.api.fabric.microsoft.com'
  portal: '${workspaceIdNoDash}.${workspaceZone}.c.fabric.microsoft.com'
  onelake: '${workspaceIdNoDash}.${workspaceZone}.onelake.fabric.microsoft.com'
  dfs: '${workspaceIdNoDash}.${workspaceZone}.dfs.fabric.microsoft.com'
  blob: '${workspaceIdNoDash}.${workspaceZone}.blob.fabric.microsoft.com'
  sql: fabricSqlServerHost
}

var names = {
  vnet: 'vnet-${namePrefix}-${suffix}'
  fabricPrivateLink: 'pls-fabric-${namePrefix}-${suffix}'
  apim: 'apim-${namePrefix}-${suffix}'
  appPlan: 'asp-${namePrefix}-${suffix}'
  sqlApi: 'app-${namePrefix}-sql-${suffix}'
  foundry: 'aif-${namePrefix}-${suffix}'
  foundryProject: 'proj-${namePrefix}'
  cosmos: 'cosmos-${namePrefix}-${suffix}'
  search: 'srch-${namePrefix}-${suffix}'
  storage: 'st${namePrefix}${suffix}'
  apimIdentity: 'id-${namePrefix}-apim'
  sqlApiIdentity: 'id-${namePrefix}-sqlapi'
  runnerIdentity: 'id-${namePrefix}-runner'
  gatewayConnection: 'apim-fabric-gateway'
  capabilityHost: 'caphostproj'
}

var apimGatewayBaseUrl = 'https://${names.apim}.azure-api.net/fabric'

var dnsZones = {
  fabric: 'privatelink.fabric.microsoft.com'
  apim: 'privatelink.azure-api.net'
  webApps: 'privatelink.azurewebsites.net'
  aiServices: 'privatelink.services.ai.azure.com'
  openAi: 'privatelink.openai.azure.com'
  cognitiveServices: 'privatelink.cognitiveservices.azure.com'
  cosmos: 'privatelink.documents.azure.com'
  search: 'privatelink.search.windows.net'
  blob: 'privatelink.blob.${environment().suffixes.storage}'
}

/* Identities (created earlier by identities.bicep so Fabric roles can be granted before deployment) */

resource runnerIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: names.runnerIdentity
}

resource apimIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: names.apimIdentity
}

/* Network and private DNS */

module network 'modules/network.bicep' = {
  name: 'network'
  params: {
    location: location
    tags: tags
    vnetName: names.vnet
    vnetAddressPrefix: vnetAddressPrefix
  }
}

module privateDns 'modules/private-dns-zones.bicep' = {
  name: 'private-dns-zones'
  params: {
    tags: tags
    zoneNames: map(items(dnsZones), z => z.value)
    vnetId: network.outputs.vnetId
  }
}

var privateDnsZoneIds = toObject(privateDns.outputs.zones, z => z.name, z => z.id)

/* Fabric workspace-level private link */

module fabricPrivateLink 'modules/fabric-private-link.bicep' = {
  name: 'fabric-private-link'
  params: {
    name: names.fabricPrivateLink
    tenantId: tenant().tenantId
    workspaceId: fabricWorkspaceId
  }
}

module fabricPrivateEndpoint 'modules/private-endpoint.bicep' = {
  name: 'pe-fabric-workspace'
  params: {
    location: location
    tags: tags
    name: 'pe-fabric-ws-${suffix}'
    subnetId: network.outputs.subnetIds.pe
    privateLinkServiceId: fabricPrivateLink.outputs.id
    groupIds: [
      'workspace'
    ]
    privateDnsZoneIds: [
      privateDnsZoneIds[dnsZones.fabric]
    ]
  }
}

/* Foundry (network-secured standard agent setup) */

module foundryDependencies 'modules/foundry-dependencies.bicep' = {
  name: 'foundry-dependencies'
  params: {
    location: location
    tags: tags
    cosmosName: names.cosmos
    searchName: names.search
    storageName: names.storage
  }
}

module foundryAccount 'modules/foundry-account.bicep' = {
  name: 'foundry-account'
  params: {
    location: location
    tags: tags
    name: names.foundry
    publicNetworkAccess: foundryPublicNetworkAccess
    agentSubnetId: network.outputs.subnetIds.agent
    modelName: foundryModelName
    modelVersion: foundryModelVersion
    modelSkuName: foundryModelSkuName
    modelCapacity: foundryModelCapacity
  }
}

module foundryAccountPrivateEndpoint 'modules/private-endpoint.bicep' = {
  name: 'pe-foundry-account'
  params: {
    location: location
    tags: tags
    name: 'pe-foundry-${suffix}'
    subnetId: network.outputs.subnetIds.pe
    privateLinkServiceId: foundryAccount.outputs.id
    groupIds: [
      'account'
    ]
    privateDnsZoneIds: [
      privateDnsZoneIds[dnsZones.aiServices]
      privateDnsZoneIds[dnsZones.openAi]
      privateDnsZoneIds[dnsZones.cognitiveServices]
    ]
  }
}

module cosmosPrivateEndpoint 'modules/private-endpoint.bicep' = {
  name: 'pe-cosmos'
  params: {
    location: location
    tags: tags
    name: 'pe-cosmos-${suffix}'
    subnetId: network.outputs.subnetIds.pe
    privateLinkServiceId: foundryDependencies.outputs.cosmosId
    groupIds: [
      'Sql'
    ]
    privateDnsZoneIds: [
      privateDnsZoneIds[dnsZones.cosmos]
    ]
  }
}

module searchPrivateEndpoint 'modules/private-endpoint.bicep' = {
  name: 'pe-search'
  params: {
    location: location
    tags: tags
    name: 'pe-search-${suffix}'
    subnetId: network.outputs.subnetIds.pe
    privateLinkServiceId: foundryDependencies.outputs.searchId
    groupIds: [
      'searchService'
    ]
    privateDnsZoneIds: [
      privateDnsZoneIds[dnsZones.search]
    ]
  }
}

module storagePrivateEndpoint 'modules/private-endpoint.bicep' = {
  name: 'pe-storage-blob'
  params: {
    location: location
    tags: tags
    name: 'pe-storage-${suffix}'
    subnetId: network.outputs.subnetIds.pe
    privateLinkServiceId: foundryDependencies.outputs.storageId
    groupIds: [
      'blob'
    ]
    privateDnsZoneIds: [
      privateDnsZoneIds[dnsZones.blob]
    ]
  }
}

module foundryProject 'modules/foundry-project.bicep' = {
  name: 'foundry-project'
  params: {
    location: location
    tags: tags
    accountName: foundryAccount.outputs.name
    projectName: names.foundryProject
    cosmosName: names.cosmos
    searchName: names.search
    storageName: names.storage
    gatewayConnectionName: names.gatewayConnection
    gatewayBaseUrl: apimGatewayBaseUrl
    gatewayAudience: gatewayAudience
  }
  dependsOn: [
    foundryDependencies
    foundryAccountPrivateEndpoint
    cosmosPrivateEndpoint
    searchPrivateEndpoint
    storagePrivateEndpoint
  ]
}

module foundryRoleAssignments 'modules/foundry-role-assignments.bicep' = {
  name: 'foundry-role-assignments'
  params: {
    projectPrincipalId: foundryProject.outputs.principalId
    runnerPrincipalId: runnerIdentity.properties.principalId
    apimPrincipalId: apimIdentity.properties.principalId
    accountName: foundryAccount.outputs.name
    cosmosName: names.cosmos
    searchName: names.search
    storageName: names.storage
  }
  dependsOn: [
    foundryDependencies
  ]
}

module foundryCapabilityHost 'modules/foundry-capability-host.bicep' = if (deployCapabilityHost) {
  name: 'foundry-capability-host'
  params: {
    accountName: foundryAccount.outputs.name
    projectName: foundryProject.outputs.name
    capabilityHostName: names.capabilityHost
    cosmosConnectionName: foundryProject.outputs.connectionNames.cosmos
    storageConnectionName: foundryProject.outputs.connectionNames.storage
    searchConnectionName: foundryProject.outputs.connectionNames.search
  }
  dependsOn: [
    foundryRoleAssignments
  ]
}

module foundryPostRoleAssignments 'modules/foundry-post-role-assignments.bicep' = {
  name: 'foundry-post-role-assignments'
  params: {
    projectPrincipalId: foundryProject.outputs.principalId
    projectInternalId: foundryProject.outputs.internalId
    storageName: names.storage
    cosmosName: names.cosmos
  }
  dependsOn: [
    foundryCapabilityHost
  ]
}

/* Private SQL API */

module sqlApi 'modules/sql-api.bicep' = {
  name: 'sql-api'
  params: {
    location: location
    tags: tags
    planName: names.appPlan
    siteName: names.sqlApi
    identityName: names.sqlApiIdentity
    integrationSubnetId: network.outputs.subnetIds.app
    fabricSqlServerHost: fabricSqlServerHost
    fabricSqlDatabase: fabricLakehouseName
    dnsProbeHosts: [
      fabricHosts.api
      fabricHosts.dfs
      fabricHosts.onelake
      fabricHosts.blob
      fabricHosts.sql
      'api.fabric.microsoft.com'
    ]
    sqlApiKey: sqlApiKey
  }
}

module sqlApiPrivateEndpoint 'modules/private-endpoint.bicep' = {
  name: 'pe-sql-api'
  params: {
    location: location
    tags: tags
    name: 'pe-sqlapi-${suffix}'
    subnetId: network.outputs.subnetIds.pe
    privateLinkServiceId: sqlApi.outputs.id
    groupIds: [
      'sites'
    ]
    privateDnsZoneIds: [
      privateDnsZoneIds[dnsZones.webApps]
    ]
  }
}

/* API Management gateway */

module apim 'modules/apim.bicep' = {
  name: 'apim'
  params: {
    location: location
    tags: tags
    name: names.apim
    publisherEmail: apimPublisherEmail
    publisherName: apimPublisherName
    identityName: names.apimIdentity
    gatewayAudience: gatewayAudience
    gatewayAppId: gatewayAppId
    allowedObjectIds: [
      foundryProject.outputs.principalId
      runnerIdentity.properties.principalId
    ]
    publicNetworkAccess: apimPublicNetworkAccess
    integrationSubnetId: network.outputs.subnetIds.apim
    fabricWorkspaceId: fabricWorkspaceId
    fabricLakehouseId: fabricLakehouseId
    fabricApiHost: fabricHosts.api
    fabricDfsHost: fabricHosts.dfs
    sqlApiHost: sqlApi.outputs.defaultHostName
    sqlApiKey: sqlApiKey
    foundryOpenAiHost: '${foundryAccount.outputs.name}.openai.azure.com'
    foundryModelDeploymentName: foundryAccount.outputs.modelDeploymentName
    foundryAllowedObjectIds: union(
      [
        runnerIdentity.properties.principalId
      ],
      fabricCallerObjectIds
    )
  }
  dependsOn: [
    fabricPrivateEndpoint
    sqlApiPrivateEndpoint
    foundryAccountPrivateEndpoint
  ]
}

module apimPrivateEndpoint 'modules/private-endpoint.bicep' = {
  name: 'pe-apim-gateway'
  params: {
    location: location
    tags: tags
    name: 'pe-apim-${suffix}'
    subnetId: network.outputs.subnetIds.pe
    privateLinkServiceId: apim.outputs.id
    groupIds: [
      'Gateway'
    ]
    privateDnsZoneIds: [
      privateDnsZoneIds[dnsZones.apim]
    ]
  }
}

/* Outputs */

@description('Resource names created by this deployment.')
output names object = names

@description('Network resource identifiers.')
output network object = {
  vnetId: network.outputs.vnetId
  vnetName: network.outputs.vnetName
  vnetAddressPrefix: vnetAddressPrefix
  subnetIds: network.outputs.subnetIds
  subnetPrefixes: network.outputs.subnetPrefixes
}

@description('Fabric workspace private link details.')
output fabric object = {
  privateLinkServiceId: fabricPrivateLink.outputs.id
  privateEndpointId: fabricPrivateEndpoint.outputs.id
  hosts: fabricHosts
}

@description('API Management gateway details.')
output apim object = {
  id: apim.outputs.id
  name: apim.outputs.name
  gatewayHost: apim.outputs.gatewayHost
  fabricGatewayBaseUrl: apim.outputs.fabricGatewayBaseUrl
  foundryGatewayBaseUrl: apim.outputs.foundryGatewayBaseUrl
  privateEndpointId: apimPrivateEndpoint.outputs.id
  identityPrincipalId: apimIdentity.properties.principalId
}

@description('Private SQL API details.')
output sqlApi object = {
  id: sqlApi.outputs.id
  name: sqlApi.outputs.name
  host: sqlApi.outputs.defaultHostName
  privateEndpointId: sqlApiPrivateEndpoint.outputs.id
}

@description('Foundry details used by the agent test.')
output foundry object = {
  accountId: foundryAccount.outputs.id
  accountName: foundryAccount.outputs.name
  modelDeploymentName: foundryAccount.outputs.modelDeploymentName
  projectName: foundryProject.outputs.name
  projectId: foundryProject.outputs.id
  projectPrincipalId: foundryProject.outputs.principalId
  projectEndpoint: foundryProject.outputs.endpoint
  gatewayConnectionId: foundryProject.outputs.gatewayConnectionId
  capabilityHostName: names.capabilityHost
  privateEndpointId: foundryAccountPrivateEndpoint.outputs.id
  hosts: [
    '${foundryAccount.outputs.name}.services.ai.azure.com'
    '${foundryAccount.outputs.name}.openai.azure.com'
    '${foundryAccount.outputs.name}.cognitiveservices.azure.com'
  ]
}

@description('Private endpoint resource IDs for the Foundry dependencies.')
output dependencyPrivateEndpoints object = {
  cosmos: cosmosPrivateEndpoint.outputs.id
  search: searchPrivateEndpoint.outputs.id
  storage: storagePrivateEndpoint.outputs.id
}
