targetScope = 'resourceGroup'

@description('Base workload name used to derive CAF-aligned resource names.')
param baseName string

@description('Azure region for all deployed resources.')
param location string = resourceGroup().location

@description('Display name of the Microsoft Entra database admin group.')
param adminGroupDisplayName string

@description('Object ID of the Microsoft Entra database admin group.')
param adminGroupObjectId string

@description('Administrator login name for the PostgreSQL flexible server.')
param postgresAdminLogin string

@secure()
@description('Administrator password for the PostgreSQL flexible server.')
param postgresAdminPassword string

@description('Default database name for Umami.')
param postgresDatabaseName string

@secure()
@description('Random application secret used by Umami.')
param umamiAppSecret string

@description('Container image for the Umami application.')
param containerImage string

@description('Container Apps CPU allocation expressed as a string so fractional values such as 0.5 can be used.')
param containerCpu string

@description('Container Apps memory allocation.')
param containerMemory string

@description('Maximum number of replicas for the Umami container app.')
param maxReplicas int

@description('Stable suffix used to keep related resource names aligned.')
param nameSuffix string

@description('Common tags applied to Azure resources in this module.')
param tags object = {}

var normalizedBaseName = toLower(replace(baseName, '_', '-'))
var shortBaseName = take(normalizedBaseName, 18)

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

resource postgresDatabase 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2024-08-01' = {
  parent: postgresServer
  name: postgresDatabaseName
  properties: {
    charset: 'UTF8'
    collation: 'en_US.utf8'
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
}

resource umamiContainerApp 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ca-${shortBaseName}-${nameSuffix}'
  location: location
  tags: tags
  properties: {
    managedEnvironmentId: managedEnvironment.id
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        allowInsecure: false
        targetPort: 3000
        transport: 'Auto'
      }
      secrets: [
        {
          name: 'database-url'
          #disable-next-line use-secure-value-for-secure-inputs
          value: 'postgresql://${uriComponent(postgresAdminLogin)}:${uriComponent(postgresAdminPassword)}@${postgresServer.name}.postgres.database.azure.com:5432/${uriComponent(postgresDatabaseName)}?sslmode=require'
        }
        {
          name: 'app-secret'
          value: umamiAppSecret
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
  dependsOn: [
    postgresDatabase
    postgresAllowAzureServices
  ]
}

output containerAppName string = umamiContainerApp.name
output containerAppUrl string = 'https://${umamiContainerApp.properties.configuration.ingress.fqdn}'
output postgresServerName string = postgresServer.name
output adminGroupDisplayName string = adminGroupDisplayName
