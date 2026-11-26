metadata name = 'Private SQL API'
metadata description = 'Linux App Service (Node.js) with outbound VNet integration that queries the Fabric SQL analytics endpoint over TDS through the workspace private endpoint. Public access to the site is denied; APIM reaches it through a private endpoint.'

/* Common */

@description('Azure region for the App Service resources.')
param location string

@description('Tags applied to every resource.')
param tags object

@description('App Service plan name.')
param planName string

@description('Web app name.')
param siteName string

/* Identity */

@description('Name of the existing user-assigned identity the SQL API uses for Fabric SQL tokens.')
param identityName string

/* Networking */

@description('Subnet resource ID (delegated to Microsoft.Web/serverFarms) for outbound VNet integration.')
param integrationSubnetId string

/* Fabric */

@description('Fabric SQL analytics endpoint host name for the workspace private link (z{xy} format).')
param fabricSqlServerHost string

@description('Lakehouse (database) name.')
param fabricSqlDatabase string

@description('Host names the diagnostics endpoint resolves to prove private DNS from inside the app.')
param dnsProbeHosts string[]

/* Security */

@secure()
@description('Shared secret required on every SQL API request (sent by APIM).')
param sqlApiKey string

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: identityName
}

resource plan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: planName
  location: location
  tags: tags
  kind: 'linux'
  sku: {
    name: 'B1'
    tier: 'Basic'
  }
  properties: {
    reserved: true
  }
}

resource site 'Microsoft.Web/sites@2024-04-01' = {
  name: siteName
  location: location
  tags: tags
  kind: 'app,linux'
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identity.id}': {}
    }
  }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    clientAffinityEnabled: false
    // Public network stays enabled only so the SCM (deployment) site is reachable; the main site denies all public traffic.
    publicNetworkAccess: 'Enabled'
    virtualNetworkSubnetId: integrationSubnetId
    vnetRouteAllEnabled: true
    siteConfig: {
      // No custom startup command: the platform's generated startup script extracts the compressed
      // node_modules that zip deploy produces and then runs `npm start`.
      linuxFxVersion: 'NODE|22-lts'
      alwaysOn: true
      ftpsState: 'Disabled'
      minTlsVersion: '1.2'
      http20Enabled: true
      vnetRouteAllEnabled: true
      ipSecurityRestrictionsDefaultAction: 'Deny'
      scmIpSecurityRestrictionsDefaultAction: 'Allow'
      scmIpSecurityRestrictionsUseMain: false
      appSettings: [
        {
          name: 'AZURE_CLIENT_ID'
          value: identity.properties.clientId
        }
        {
          name: 'FABRIC_SQL_SERVER'
          value: fabricSqlServerHost
        }
        {
          name: 'FABRIC_SQL_DATABASE'
          value: fabricSqlDatabase
        }
        {
          name: 'FABRIC_DNS_PROBE_HOSTS'
          value: join(dnsProbeHosts, ',')
        }
        {
          name: 'SQLAPI_KEY'
          value: sqlApiKey
        }
        {
          name: 'SCM_DO_BUILD_DURING_DEPLOYMENT'
          value: 'false'
        }
      ]
    }
  }
}

/* Outputs */

@description('Web app resource ID.')
output id string = site.id

@description('Web app name.')
output name string = site.name

@description('Default host name of the web app (resolves to the private endpoint inside the VNet).')
output defaultHostName string = site.properties.defaultHostName
