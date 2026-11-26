metadata name = 'Fabric workspace private link service'
metadata description = 'Creates the Microsoft.Fabric/privateLinkServicesForFabric resource that maps one Fabric workspace to Azure Private Link.'

/* Fabric */

@description('Name of the Fabric private link service resource.')
param name string

@description('Microsoft Entra tenant ID that owns the Fabric workspace.')
param tenantId string

@description('Fabric workspace ID (GUID).')
param workspaceId string

#disable-next-line BCP081
resource fabricPrivateLinkService 'Microsoft.Fabric/privateLinkServicesForFabric@2024-06-01' = {
  name: name
  location: 'global'
  properties: {
    tenantId: tenantId
    workspaceId: workspaceId
  }
}

/* Outputs */

@description('Resource ID of the Fabric private link service (private endpoint target).')
output id string = fabricPrivateLinkService.id

@description('Name of the Fabric private link service.')
output name string = fabricPrivateLinkService.name
