metadata name = 'Private DNS zones'
metadata description = 'Creates private DNS zones and links them to the VNet with fallback to internet resolution for names that have no private record.'

/* Common */

@description('Tags applied to every resource.')
param tags object

/* Networking */

@description('Private DNS zone names to create.')
param zoneNames string[]

@description('Resource ID of the VNet to link.')
param vnetId string

resource zones 'Microsoft.Network/privateDnsZones@2024-06-01' = [
  for zoneName in zoneNames: {
    name: zoneName
    location: 'global'
    tags: tags
  }
]

// NxDomainRedirect falls back to public DNS when a name in a privatelink zone has no record
// (for example other Fabric workspaces or storage accounts that aren't behind these private endpoints).
resource links 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = [
  for (zoneName, i) in zoneNames: {
    parent: zones[i]
    name: 'link-${last(split(vnetId, '/'))}'
    location: 'global'
    tags: tags
    properties: {
      registrationEnabled: false
      resolutionPolicy: 'NxDomainRedirect'
      virtualNetwork: {
        id: vnetId
      }
    }
  }
]

/* Outputs */

@description('Private DNS zones created by this module (name and resource ID).')
output zones array = [
  for (zoneName, i) in zoneNames: {
    name: zoneName
    id: zones[i].id
  }
]
