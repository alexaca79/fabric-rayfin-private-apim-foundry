metadata name = 'In-VNet test runner'
metadata description = 'Short-lived Azure Container Instances container group in the runner subnet that executes the private-path tests with the runner managed identity.'

/* Common */

@description('Azure region for the container group (must match the VNet region).')
param location string = resourceGroup().location

@description('Tags applied to the container group.')
param tags object = {}

@description('Container group name.')
param name string

@description('Container image that runs the tests.')
param image string = 'mcr.microsoft.com/azure-cli:latest'

/* Identity */

@description('Resource ID of the runner user-assigned managed identity.')
param identityId string

/* Networking */

@description('Subnet resource ID delegated to Microsoft.ContainerInstance/containerGroups.')
param subnetId string

/* Test payload */

@secure()
@description('Files mounted at /mnt/runner, as an object of file name to base64-encoded content.')
param files object

@description('Environment variables for the test run, as an object of name to value.')
param environment object

resource runner 'Microsoft.ContainerInstance/containerGroups@2023-05-01' = {
  name: name
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identityId}': {}
    }
  }
  properties: {
    osType: 'Linux'
    restartPolicy: 'Never'
    subnetIds: [
      {
        id: subnetId
      }
    ]
    containers: [
      {
        name: 'runner'
        properties: {
          image: image
          command: [
            '/bin/bash'
            '/mnt/runner/run.sh'
          ]
          environmentVariables: [
            for item in items(environment): {
              name: item.key
              value: string(item.value)
            }
          ]
          resources: {
            requests: {
              cpu: 2
              memoryInGB: 4
            }
          }
          volumeMounts: [
            {
              name: 'runner'
              mountPath: '/mnt/runner'
              readOnly: true
            }
          ]
        }
      }
    ]
    volumes: [
      {
        name: 'runner'
        secret: files
      }
    ]
  }
}

/* Outputs */

@description('Container group resource ID.')
output id string = runner.id
