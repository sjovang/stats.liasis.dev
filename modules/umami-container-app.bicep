targetScope = 'resourceGroup'

@description('Container app name.')
param containerAppName string

@description('Azure region for the container app.')
param location string

@description('Tags applied to the container app.')
param tags object = {}

@description('User-assigned managed identity resource ID attached to the app.')
param containerAppIdentityId string

@description('Managed environment resource ID for the app.')
param managedEnvironmentId string

@description('Container image for Umami.')
param containerImage string

@description('Container CPU allocation as a string so fractional values are supported.')
param containerCpu string

@description('Container memory allocation.')
param containerMemory string

@description('Maximum number of app replicas.')
@minValue(1)
@maxValue(10)
param maxReplicas int

@description('Key Vault secret URI (with version) for the database URL secret.')
param databaseUrlSecretUri string

@description('Key Vault secret URI (with version) for the app secret.')
param appSecretSecretUri string

@description('Custom domain bindings to apply on ingress.')
param customDomains array = []

resource umamiContainerApp 'Microsoft.App/containerApps@2024-03-01' = {
  name: containerAppName
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${containerAppIdentityId}': {}
    }
  }
  properties: {
    managedEnvironmentId: managedEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        allowInsecure: false
        targetPort: 3000
        transport: 'Auto'
        customDomains: customDomains
      }
      secrets: [
        {
          name: 'database-url'
          identity: containerAppIdentityId
          keyVaultUrl: databaseUrlSecretUri
        }
        {
          name: 'app-secret'
          identity: containerAppIdentityId
          keyVaultUrl: appSecretSecretUri
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'umami'
          image: containerImage
          env: [
            {
              name: 'DATABASE_URL'
              secretRef: 'database-url'
            }
            {
              name: 'APP_SECRET'
              secretRef: 'app-secret'
            }
          ]
          resources: {
            cpu: json(containerCpu)
            memory: containerMemory
          }
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: maxReplicas
      }
    }
  }
}

output containerAppName string = umamiContainerApp.name
output containerAppUrl string = 'https://${umamiContainerApp.properties.configuration.ingress.fqdn}'
output containerAppFqdn string = umamiContainerApp.properties.configuration.ingress.fqdn
