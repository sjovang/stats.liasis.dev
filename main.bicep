targetScope = 'subscription'

@description('Base workload name used to derive CAF-aligned resource names.')
@minLength(2)
@maxLength(24)
param name string = 'umami-analytics'

@description('Azure region for all deployed resources.')
param region string = 'swedencentral'

@description('Display name of the Microsoft Entra database admin group. This is typically supplied by the azd preprovision hook after ensuring the group exists.')
param adminGroupDisplayName string = ''

@description('Object ID of the Microsoft Entra database admin group. This is typically supplied by the azd preprovision hook after ensuring the group exists.')
@minLength(1)
param adminGroupObjectId string

@description('Administrator login name for the PostgreSQL flexible server.')
@minLength(1)
@maxLength(63)
param postgresAdminLogin string = 'umamiadmin'

@secure()
@description('Administrator password for the PostgreSQL flexible server. The azd preprovision hook can generate and pass this automatically.')
param postgresAdminPassword string

@secure()
@description('Random application secret used by Umami. The azd preprovision hook can generate and pass this automatically.')
param umamiAppSecret string

@description('Umami admin UI username. The azd preprovision hook sets this before the postprovision credential-rotation step.')
@minLength(1)
param umamiAdminUsername string = 'admin'

@secure()
@description('Umami admin UI password. The azd preprovision hook generates this automatically and stores it in Key Vault.')
param umamiAdminPassword string

@description('Container image for the Umami application.')
param containerImage string = 'ghcr.io/umami-software/umami:latest'

@description('Default database name for Umami.')
@minLength(1)
@maxLength(63)
param postgresDatabaseName string = 'umami'

@description('Container Apps CPU allocation expressed as a string so fractional values such as 0.5 can be used.')
param containerCpu string = '0.5'

@description('Container Apps memory allocation.')
param containerMemory string = '1Gi'

@description('Maximum number of replicas for the Umami container app.')
@minValue(1)
@maxValue(10)
param maxReplicas int = 3

var normalizedName = toLower(replace(name, '_', '-'))
var shortName = take(normalizedName, 18)
var nameSuffix = take(uniqueString(subscription().subscriptionId, normalizedName, region), 6)
var effectiveAdminGroupDisplayName = empty(adminGroupDisplayName) ? 'grp-${shortName}-${nameSuffix}-db-admins' : adminGroupDisplayName
var resourceGroupName = 'rg-${shortName}-${nameSuffix}'
var tags = {
  application: 'umami'
  environment: 'shared'
  workload: normalizedName
  managedBy: 'bicep'
}

resource umamiResourceGroup 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: resourceGroupName
  location: region
  tags: tags
}

module umamiPlatform './modules/umami-platform.bicep' = {
  name: 'umami-platform-${nameSuffix}'
  scope: resourceGroup(umamiResourceGroup.name)
  params: {
    baseName: name
    location: region
    adminGroupDisplayName: effectiveAdminGroupDisplayName
    adminGroupObjectId: adminGroupObjectId
    postgresAdminLogin: postgresAdminLogin
    postgresAdminPassword: postgresAdminPassword
    postgresDatabaseName: postgresDatabaseName
    umamiAppSecret: umamiAppSecret
    umamiAdminUsername: umamiAdminUsername
    umamiAdminPassword: umamiAdminPassword
    containerImage: containerImage
    containerCpu: containerCpu
    containerMemory: containerMemory
    maxReplicas: maxReplicas
    nameSuffix: nameSuffix
    tags: tags
  }
}

output resourceGroupName string = umamiResourceGroup.name
output containerAppName string = umamiPlatform.outputs.containerAppName
output containerAppUrl string = umamiPlatform.outputs.containerAppUrl
output postgresServerName string = umamiPlatform.outputs.postgresServerName
output adminGroupDisplayName string = umamiPlatform.outputs.adminGroupDisplayName
output keyVaultName string = umamiPlatform.outputs.keyVaultName
