using './main.bicep'

param name = readEnvironmentVariable('UMAMI_NAME', 'umami-analytics')
param region = readEnvironmentVariable('AZURE_LOCATION', 'swedencentral')

// Supplied by azd preprovision hooks or by your deployment command.
param adminGroupDisplayName = readEnvironmentVariable('ADMIN_GROUP_DISPLAY_NAME', '')
param adminGroupObjectId = readEnvironmentVariable('ADMIN_GROUP_OBJECT_ID')

param postgresAdminLogin = readEnvironmentVariable('UMAMI_POSTGRES_ADMIN_LOGIN', 'umamiadmin')
param postgresAdminPassword = readEnvironmentVariable('POSTGRES_ADMIN_PASSWORD')
param postgresDatabaseName = readEnvironmentVariable('UMAMI_POSTGRES_DATABASE_NAME', 'umami')
param umamiAppSecret = readEnvironmentVariable('UMAMI_APP_SECRET')
param umamiAdminUsername = readEnvironmentVariable('UMAMI_ADMIN_USERNAME', 'admin')
param umamiAdminPassword = readEnvironmentVariable('UMAMI_ADMIN_PASSWORD')
param containerImage = readEnvironmentVariable('UMAMI_CONTAINER_IMAGE', 'ghcr.io/umami-software/umami:latest')
param containerCpu = readEnvironmentVariable('UMAMI_CONTAINER_CPU', '0.5')
param containerMemory = readEnvironmentVariable('UMAMI_CONTAINER_MEMORY', '1Gi')
param maxReplicas = int(readEnvironmentVariable('UMAMI_MAX_REPLICAS', '3'))
param customDomain = readEnvironmentVariable('UMAMI_CUSTOM_DOMAIN', '')
