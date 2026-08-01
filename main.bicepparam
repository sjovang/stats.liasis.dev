using './main.bicep'

param name = 'umami-analytics'
param region = 'swedencentral'
param adminUsers = []

// Supplied by scripts/deploy-stack.sh or by your deployment command.
param adminGroupDisplayName = ''
param adminGroupObjectId = ''

param postgresAdminLogin = 'umamiadmin'
param postgresAdminPassword = ''
param postgresDatabaseName = 'umami'
param umamiAppSecret = ''
param containerImage = 'ghcr.io/umami-software/umami:latest'
param containerCpu = '0.5'
param containerMemory = '1Gi'
param maxReplicas = 3
