metadata name = 'Rayfin private link test identities'
metadata description = 'Creates the user-assigned managed identities that must exist before Fabric workspace role assignments and the deny-public-access policy are applied.'

targetScope = 'resourceGroup'

/* Common */

@description('Azure region for the identities.')
param location string = resourceGroup().location

@description('Short lowercase prefix used in resource names.')
@maxLength(10)
param namePrefix string

@description('Tags applied to every resource.')
param tags object = {}

/* Identities */

resource apimIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${namePrefix}-apim'
  location: location
  tags: tags
}

resource sqlApiIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${namePrefix}-sqlapi'
  location: location
  tags: tags
}

resource runnerIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${namePrefix}-runner'
  location: location
  tags: tags
}

/* Outputs */

@description('APIM gateway identity used to call Fabric REST and OneLake through the workspace private endpoint.')
output apimIdentity object = {
  name: apimIdentity.name
  id: apimIdentity.id
  principalId: apimIdentity.properties.principalId
  clientId: apimIdentity.properties.clientId
}

@description('SQL API identity used to query the Fabric SQL analytics endpoint.')
output sqlApiIdentity object = {
  name: sqlApiIdentity.name
  id: sqlApiIdentity.id
  principalId: sqlApiIdentity.properties.principalId
  clientId: sqlApiIdentity.properties.clientId
}

@description('In-VNet test runner identity.')
output runnerIdentity object = {
  name: runnerIdentity.name
  id: runnerIdentity.id
  principalId: runnerIdentity.properties.principalId
  clientId: runnerIdentity.properties.clientId
}
