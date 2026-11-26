metadata name = 'Network'
metadata description = 'VNet with dedicated subnets for private endpoints, APIM outbound integration, the SQL API, the Foundry agent data proxy, and the in-VNet test runner.'

/* Common */

@description('Azure region for the network resources.')
param location string

@description('Tags applied to every resource.')
param tags object

/* Networking */

@description('Name of the virtual network.')
param vnetName string

@description('Address space of the virtual network. Five /24 subnets are carved from it.')
param vnetAddressPrefix string

var subnetPrefixes = {
  pe: cidrSubnet(vnetAddressPrefix, 24, 1)
  apim: cidrSubnet(vnetAddressPrefix, 24, 2)
  app: cidrSubnet(vnetAddressPrefix, 24, 3)
  agent: cidrSubnet(vnetAddressPrefix, 24, 4)
  runner: cidrSubnet(vnetAddressPrefix, 24, 5)
}

/* Network security groups (one per subnet so governance policies don't attach their own) */

resource nsgPe 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-${vnetName}-pe'
  location: location
  tags: tags
  properties: {
    securityRules: []
  }
}

resource nsgApim 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-${vnetName}-apim'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'AllowAzureKeyVaultOutbound'
        properties: {
          description: 'APIM Standard v2 VNet integration dependency on Azure Key Vault.'
          direction: 'Outbound'
          access: 'Allow'
          priority: 100
          protocol: 'Tcp'
          sourceAddressPrefix: 'VirtualNetwork'
          sourcePortRange: '*'
          destinationAddressPrefix: 'AzureKeyVault'
          destinationPortRange: '443'
        }
      }
    ]
  }
}

resource nsgApp 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-${vnetName}-app'
  location: location
  tags: tags
  properties: {
    securityRules: []
  }
}

resource nsgAgent 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-${vnetName}-agent'
  location: location
  tags: tags
  properties: {
    securityRules: []
  }
}

resource nsgRunner 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-${vnetName}-runner'
  location: location
  tags: tags
  properties: {
    securityRules: []
  }
}

/* Virtual network */

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: vnetName
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        vnetAddressPrefix
      ]
    }
    subnets: [
      {
        name: 'snet-pe'
        properties: {
          addressPrefix: subnetPrefixes.pe
          networkSecurityGroup: {
            id: nsgPe.id
          }
          privateEndpointNetworkPolicies: 'Disabled'
          defaultOutboundAccess: false
        }
      }
      {
        name: 'snet-apim'
        properties: {
          addressPrefix: subnetPrefixes.apim
          networkSecurityGroup: {
            id: nsgApim.id
          }
          delegations: [
            {
              name: 'apim-standardv2-vnet-integration'
              properties: {
                serviceName: 'Microsoft.Web/serverFarms'
              }
            }
          ]
          // APIM keeps platform dependencies (Key Vault, Entra ID) reachable from the integrated subnet.
          defaultOutboundAccess: true
        }
      }
      {
        name: 'snet-app'
        properties: {
          addressPrefix: subnetPrefixes.app
          networkSecurityGroup: {
            id: nsgApp.id
          }
          delegations: [
            {
              name: 'appservice-vnet-integration'
              properties: {
                serviceName: 'Microsoft.Web/serverFarms'
              }
            }
          ]
          defaultOutboundAccess: false
        }
      }
      {
        name: 'snet-agent'
        properties: {
          addressPrefix: subnetPrefixes.agent
          networkSecurityGroup: {
            id: nsgAgent.id
          }
          delegations: [
            {
              name: 'foundry-agent-network-injection'
              properties: {
                serviceName: 'Microsoft.App/environments'
              }
            }
          ]
          // The agent data proxy must reach Microsoft Entra ID to obtain managed identity tokens.
          defaultOutboundAccess: true
        }
      }
      {
        name: 'snet-runner'
        properties: {
          addressPrefix: subnetPrefixes.runner
          networkSecurityGroup: {
            id: nsgRunner.id
          }
          delegations: [
            {
              name: 'aci-test-runner'
              properties: {
                serviceName: 'Microsoft.ContainerInstance/containerGroups'
              }
            }
          ]
          // The runner installs test tooling (pip packages, go-sqlcmd) from the internet.
          defaultOutboundAccess: true
        }
      }
    ]
  }
}

/* Outputs */

@description('Virtual network resource ID.')
output vnetId string = vnet.id

@description('Virtual network name.')
output vnetName string = vnet.name

@description('Subnet resource IDs keyed by role.')
output subnetIds object = {
  pe: '${vnet.id}/subnets/snet-pe'
  apim: '${vnet.id}/subnets/snet-apim'
  app: '${vnet.id}/subnets/snet-app'
  agent: '${vnet.id}/subnets/snet-agent'
  runner: '${vnet.id}/subnets/snet-runner'
}

@description('Subnet address prefixes keyed by role.')
output subnetPrefixes object = subnetPrefixes
