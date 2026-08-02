targetScope = 'resourceGroup'

@description('Base workload name used to derive CAF-aligned resource names.')
param baseName string

@description('Azure region for all deployed resources.')
param location string = resourceGroup().location

@description('Display name of the Microsoft Entra database admin group. Typically supplied by the subscription-scope entrypoint after applying its fallback naming logic.')
param adminGroupDisplayName string

@description('Object ID of the Microsoft Entra database admin group. Typically supplied by the azd preprovision hook after ensuring the group exists.')
@minLength(1)
param adminGroupObjectId string

@description('Administrator login name for the PostgreSQL flexible server.')
@minLength(1)
@maxLength(63)
param postgresAdminLogin string

@secure()
@description('Administrator password for the PostgreSQL flexible server. The azd preprovision hook can generate and pass this automatically.')
param postgresAdminPassword string

@description('Default database name for Umami.')
@minLength(1)
@maxLength(63)
param postgresDatabaseName string

@secure()
@description('Random application secret used by Umami. The azd preprovision hook can generate and pass this automatically.')
param umamiAppSecret string

@description('Umami admin UI username.')
@minLength(1)
param umamiAdminUsername string = 'admin'

@secure()
@description('Umami admin UI password. Stored in Key Vault after provisioning for safe retrieval.')
param umamiAdminPassword string

@description('Container image for the Umami application.')
param containerImage string

@description('Container Apps CPU allocation expressed as a string so fractional values such as 0.5 can be used.')
param containerCpu string

@description('Container Apps memory allocation.')
param containerMemory string

@description('Maximum number of replicas for the Umami container app.')
@minValue(1)
@maxValue(10)
param maxReplicas int

@description('Stable suffix used to keep related resource names aligned.')
param nameSuffix string

@description('Common tags applied to Azure resources in this module.')
param tags object = {}

@description('Optional custom domain to bind to the container app. Leave empty to use the default Azure Container Apps domain. Both the CNAME and domain verification TXT record must be configured with your DNS provider before setting this parameter.')
param customDomain string = ''

var normalizedBaseName = toLower(replace(baseName, '_', '-'))
var shortBaseName = take(normalizedBaseName, 18)
var compactBaseName = replace(shortBaseName, '-', '')
var keyVaultName = 'kv${take(compactBaseName, 16)}${nameSuffix}'
var managedIdentityName = 'id-${shortBaseName}-${nameSuffix}'
var containerAppName = 'ca-${shortBaseName}-${nameSuffix}'
var managedCertName = 'mcert-${take(uniqueString(toLower(customDomain), nameSuffix), 8)}'
var keyVaultSecretsOfficerRoleDefinitionId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7')
var keyVaultSecretsUserRoleDefinitionId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4633458b-17de-408a-b874-0445c86b69e6')

resource logAnalyticsWorkspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-${shortBaseName}-${nameSuffix}'
  location: location
  tags: tags
  properties: {
    features: {
      disableLocalAuth: false
      enableLogAccessUsingOnlyResourcePermissions: true
    }
    publicNetworkAccessForIngestion: 'Enabled'
    publicNetworkAccessForQuery: 'Enabled'
    retentionInDays: 30
    sku: {
      name: 'PerGB2018'
    }
    workspaceCapping: {
      dailyQuotaGb: -1
    }
  }
}

resource containerAppIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: managedIdentityName
  location: location
  tags: tags
}

resource managedEnvironment 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: 'cae-${shortBaseName}-${nameSuffix}'
  location: location
  tags: tags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logAnalyticsWorkspace.properties.customerId
        sharedKey: logAnalyticsWorkspace.listKeys().primarySharedKey
      }
    }
  }
}

resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: keyVaultName
  location: location
  tags: tags
  properties: {
    accessPolicies: []
    createMode: 'default'
    enableRbacAuthorization: true
    enableSoftDelete: true
    enabledForDeployment: false
    enabledForDiskEncryption: false
    enabledForTemplateDeployment: false
    publicNetworkAccess: 'Enabled'
    sku: {
      family: 'A'
      name: 'standard'
    }
    softDeleteRetentionInDays: 7
    tenantId: tenant().tenantId
  }
}

resource keyVaultAdminGroupAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, adminGroupObjectId, keyVaultSecretsOfficerRoleDefinitionId)
  scope: keyVault
  properties: {
    principalId: adminGroupObjectId
    principalType: 'Group'
    roleDefinitionId: keyVaultSecretsOfficerRoleDefinitionId
  }
}

resource keyVaultContainerAppAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, containerAppIdentity.id, keyVaultSecretsUserRoleDefinitionId)
  scope: keyVault
  properties: {
    principalId: containerAppIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: keyVaultSecretsUserRoleDefinitionId
  }
}

resource postgresServer 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' = {
  name: 'psqlfs-${shortBaseName}-${nameSuffix}'
  location: location
  sku: {
    name: 'Standard_B1ms'
    tier: 'Burstable'
  }
  tags: tags
  properties: {
    administratorLogin: postgresAdminLogin
    administratorLoginPassword: postgresAdminPassword
    authConfig: {
      activeDirectoryAuth: 'Enabled'
      passwordAuth: 'Enabled'
      tenantId: tenant().tenantId
    }
    backup: {
      backupRetentionDays: 7
      geoRedundantBackup: 'Disabled'
    }
    highAvailability: {
      mode: 'Disabled'
    }
    network: {
      publicNetworkAccess: 'Enabled'
    }
    storage: {
      autoGrow: 'Enabled'
      storageSizeGB: 32
    }
    version: '16'
  }
}

resource postgresAdminPasswordSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'postgres-admin-password'
  properties: {
    value: postgresAdminPassword
  }
}

resource postgresDatabase 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2024-08-01' = {
  parent: postgresServer
  name: postgresDatabaseName
  properties: {
    charset: 'UTF8'
    collation: 'en_US.utf8'
  }
}

resource databaseUrlSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'database-url'
  properties: {
    value: 'postgresql://${uriComponent(postgresAdminLogin)}:${uriComponent(postgresAdminPassword)}@${postgresServer.name}.postgres.database.azure.com:5432/${uriComponent(postgresDatabaseName)}?sslmode=require'
  }
  dependsOn: [
    postgresAdminPasswordSecret
  ]
}

resource appSecretSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'app-secret'
  properties: {
    value: umamiAppSecret
  }
}

resource umamiAdminUsernameSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'umami-admin-username'
  properties: {
    value: umamiAdminUsername
  }
}

resource umamiAdminPasswordSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'umami-admin-password'
  properties: {
    value: umamiAdminPassword
  }
}

resource postgresExtensions 'Microsoft.DBforPostgreSQL/flexibleServers/configurations@2024-08-01' = {
  parent: postgresServer
  name: 'azure.extensions'
  properties: {
    value: 'pgcrypto'
    source: 'user-override'
  }
}

resource postgresAllowAzureServices 'Microsoft.DBforPostgreSQL/flexibleServers/firewallRules@2024-08-01' = {
  parent: postgresServer
  name: 'allow-azure-services'
  properties: {
    startIpAddress: '0.0.0.0'
    endIpAddress: '0.0.0.0'
  }
}

resource postgresEntraAdministrator 'Microsoft.DBforPostgreSQL/flexibleServers/administrators@2025-08-01' = {
  parent: postgresServer
  name: adminGroupObjectId
  properties: {
    principalName: adminGroupDisplayName
    principalType: 'Group'
    tenantId: tenant().tenantId
  }
  dependsOn: [
    postgresDatabase
    postgresAllowAzureServices
    postgresExtensions
  ]
}

resource customDomainManagedCert 'Microsoft.App/managedEnvironments/managedCertificates@2024-03-01' = if (!empty(customDomain)) {
  parent: managedEnvironment
  name: managedCertName
  location: location
  tags: tags
  properties: {
    subjectName: customDomain
    domainControlValidation: 'CNAME'
  }
  dependsOn: [
    umamiContainerAppDomainPrepare
  ]
}

module umamiContainerAppNoDomain './umami-container-app.bicep' = if (empty(customDomain)) {
  name: 'umami-container-app-${nameSuffix}-no-domain'
  params: {
    containerAppName: containerAppName
    location: location
    tags: tags
    containerAppIdentityId: containerAppIdentity.id
    managedEnvironmentId: managedEnvironment.id
    containerImage: containerImage
    containerCpu: containerCpu
    containerMemory: containerMemory
    maxReplicas: maxReplicas
    databaseUrlSecretUri: databaseUrlSecret.properties.secretUriWithVersion
    appSecretSecretUri: appSecretSecret.properties.secretUriWithVersion
    customDomains: []
  }
  dependsOn: [
    keyVaultContainerAppAccess
    postgresDatabase
    postgresAllowAzureServices
    postgresExtensions
    postgresEntraAdministrator
  ]
}

module umamiContainerAppDomainPrepare './umami-container-app.bicep' = if (!empty(customDomain)) {
  name: 'umami-container-app-${nameSuffix}-domain-prepare'
  params: {
    containerAppName: containerAppName
    location: location
    tags: tags
    containerAppIdentityId: containerAppIdentity.id
    managedEnvironmentId: managedEnvironment.id
    containerImage: containerImage
    containerCpu: containerCpu
    containerMemory: containerMemory
    maxReplicas: maxReplicas
    databaseUrlSecretUri: databaseUrlSecret.properties.secretUriWithVersion
    appSecretSecretUri: appSecretSecret.properties.secretUriWithVersion
    customDomains: [
      {
        name: customDomain
        bindingType: 'Disabled'
      }
    ]
  }
  dependsOn: [
    keyVaultContainerAppAccess
    postgresDatabase
    postgresAllowAzureServices
    postgresExtensions
    postgresEntraAdministrator
  ]
}

module umamiContainerAppDomainBind './umami-container-app.bicep' = if (!empty(customDomain)) {
  name: 'umami-container-app-${nameSuffix}-domain-bind'
  params: {
    containerAppName: containerAppName
    location: location
    tags: tags
    containerAppIdentityId: containerAppIdentity.id
    managedEnvironmentId: managedEnvironment.id
    containerImage: containerImage
    containerCpu: containerCpu
    containerMemory: containerMemory
    maxReplicas: maxReplicas
    databaseUrlSecretUri: databaseUrlSecret.properties.secretUriWithVersion
    appSecretSecretUri: appSecretSecret.properties.secretUriWithVersion
    customDomains: [
      {
        name: customDomain
        bindingType: 'SniEnabled'
        certificateId: customDomainManagedCert.id
      }
    ]
  }
}

output containerAppName string = empty(customDomain) ? umamiContainerAppNoDomain!.outputs.containerAppName : umamiContainerAppDomainBind!.outputs.containerAppName
output containerAppUrl string = empty(customDomain) ? umamiContainerAppNoDomain!.outputs.containerAppUrl : umamiContainerAppDomainBind!.outputs.containerAppUrl
output containerAppFqdn string = empty(customDomain) ? umamiContainerAppNoDomain!.outputs.containerAppFqdn : umamiContainerAppDomainBind!.outputs.containerAppFqdn
output customDomainVerificationId string = managedEnvironment.properties.customDomainConfiguration.customDomainVerificationId
output postgresServerName string = postgresServer.name
output adminGroupDisplayName string = adminGroupDisplayName
output keyVaultName string = keyVault.name
