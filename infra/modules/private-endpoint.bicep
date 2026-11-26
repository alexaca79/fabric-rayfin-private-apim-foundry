metadata name = 'Private endpoint'
metadata description = 'Creates a private endpoint and registers its addresses in one or more private DNS zones.'

/* Common */

@description('Azure region for the private endpoint (must match the VNet region).')
param location string

@description('Tags applied to every resource.')
param tags object

/* Networking */

@description('Private endpoint name.')
param name string

@description('Subnet resource ID that hosts the private endpoint NIC.')
param subnetId string

@description('Resource ID of the private link resource (target service).')
param privateLinkServiceId string

@description('Target sub-resource (group ID) of the private link resource.')
param groupIds string[]

@description('Private DNS zone resource IDs that receive the endpoint A records.')
param privateDnsZoneIds string[]

resource privateEndpoint 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: name
  location: location
  tags: tags
  properties: {
    customNetworkInterfaceName: '${name}-nic'
    subnet: {
      id: subnetId
    }
    privateLinkServiceConnections: [
      {
        name: '${name}-connection'
        properties: {
          privateLinkServiceId: privateLinkServiceId
          groupIds: groupIds
        }
      }
    ]
  }
}

resource dnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: privateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      for zoneId in privateDnsZoneIds: {
        name: replace(last(split(zoneId, '/')), '.', '-')
        properties: {
          privateDnsZoneId: zoneId
        }
      }
    ]
  }
}

/* Outputs */

@description('Private endpoint resource ID.')
output id string = privateEndpoint.id

@description('Private endpoint name.')
output name string = privateEndpoint.name
