param location string = resourceGroup().location
param functionAppName string = 'func-cert-${uniqueString(resourceGroup().id)}'
param storageAccountName string = 'stcert${uniqueString(resourceGroup().id)}'

@description('Resource IDs of existing public Azure DNS zones.')
@minLength(1)
param dnsZoneResourceIds array

@description('Resource IDs of existing Azure RBAC Key Vaults in the same tenant.')
@minLength(1)
param keyVaultResourceIds array

param acmeContactEmail string
@allowed([
  'LE_STAGE'
  'LE_PROD'
])
param acmeServer string = 'LE_STAGE'
param renewalSchedule string = '0 0 3 * * *'

@description('Optional SMTP server hostname for renewal email notifications. Leave empty to disable.')
param smtpHost string = ''
param smtpPort int = 587
param smtpUseSsl bool = true
param smtpUsername string = ''
@description('Optional Key Vault secret URI for the SMTP password (e.g. https://<vault>.vault.azure.net/secrets/<name>).')
param smtpPasswordSecretUri string = ''
param notifyEmailFrom string = ''
@description('Comma- or semicolon-separated recipient email addresses for renewal notifications.')
param notifyEmailTo string = ''

resource storage 'Microsoft.Storage/storageAccounts@2024-01-01' = {
  name: storageAccountName
  location: location
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    allowBlobPublicAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2024-01-01' = {
  parent: storage
  name: 'default'
  properties: {
    isVersioningEnabled: true
  }
}

resource containers 'Microsoft.Storage/storageAccounts/blobServices/containers@2024-01-01' = [for containerName in ['acme-state', 'certificates']: {
  parent: blobService
  name: containerName
  properties: { publicAccess: 'None' }
}]

resource fileService 'Microsoft.Storage/storageAccounts/fileServices@2024-01-01' existing = {
  parent: storage
  name: 'default'
}

resource contentShare 'Microsoft.Storage/storageAccounts/fileServices/shares@2024-01-01' = {
  parent: fileService
  name: toLower('${functionAppName}-content')
}

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: '${functionAppName}-logs'
  location: location
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

resource telemetry 'Microsoft.Insights/components@2020-02-02' = {
  name: functionAppName
  location: location
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: workspace.id
  }
}

resource plan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: '${functionAppName}-plan'
  location: location
  sku: { name: 'Y1', tier: 'Dynamic' }
}

var storageConnection = 'DefaultEndpointsProtocol=https;AccountName=${storage.name};AccountKey=${storage.listKeys().keys[0].value};EndpointSuffix=${environment().suffixes.storage}'

var smtpAppSettings = empty(smtpHost) ? [] : concat(
  [
    { name: 'SMTP_HOST', value: smtpHost }
    { name: 'SMTP_PORT', value: string(smtpPort) }
    { name: 'SMTP_USE_SSL', value: string(smtpUseSsl) }
    { name: 'NOTIFY_EMAIL_FROM', value: notifyEmailFrom }
    { name: 'NOTIFY_EMAIL_TO', value: notifyEmailTo }
  ],
  empty(smtpUsername) ? [] : [
    { name: 'SMTP_USERNAME', value: smtpUsername }
  ],
  empty(smtpPasswordSecretUri) ? [] : [
    { name: 'SMTP_PASSWORD', value: '@Microsoft.KeyVault(SecretUri=${smtpPasswordSecretUri})' }
  ]
)

resource app 'Microsoft.Web/sites@2024-04-01' = {
  name: functionAppName
  location: location
  kind: 'functionapp'
  identity: { type: 'SystemAssigned' }
  properties: {
    httpsOnly: true
    keyVaultReferenceIdentity: 'SystemAssigned'
    serverFarmId: plan.id
    siteConfig: {
      powerShellVersion: '7.4'
      ftpsState: 'Disabled'
      minTlsVersion: '1.2'
      scmMinTlsVersion: '1.2'
      appSettings: concat([
        { name: 'FUNCTIONS_EXTENSION_VERSION', value: '~4' }
        { name: 'FUNCTIONS_WORKER_RUNTIME', value: 'powershell' }
        { name: 'AzureWebJobsStorage', value: storageConnection }
        { name: 'WEBSITE_CONTENTAZUREFILECONNECTIONSTRING', value: storageConnection }
        { name: 'WEBSITE_CONTENTSHARE', value: contentShare.name }
        { name: 'WEBSITE_RUN_FROM_PACKAGE', value: '1' }
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: telemetry.properties.ConnectionString }
        { name: 'CERT_STORAGE_ACCOUNT', value: storage.name }
        { name: 'ACME_SERVER', value: acmeServer }
        { name: 'ACME_CONTACT_EMAIL', value: acmeContactEmail }
        { name: 'RENEWAL_SCHEDULE', value: renewalSchedule }
      ], smtpAppSettings)
    }
  }
}

resource ftpPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-04-01' = {
  parent: app
  name: 'ftp'
  properties: { allow: false }
}

resource scmPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-04-01' = {
  parent: app
  name: 'scm'
  properties: { allow: false }
}

var blobContributorRole = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')
resource blobPermissions 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for (_, index) in ['acme-state', 'certificates']: {
  scope: containers[index]
  name: guid(containers[index].id, app.id, blobContributorRole)
  properties: {
    principalId: app.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: blobContributorRole
  }
}]

module dnsPermissions 'dns-role.bicep' = [for zoneId in dnsZoneResourceIds: {
  scope: resourceGroup(split(zoneId, '/')[2], split(zoneId, '/')[4])
  name: 'cert-dns-${uniqueString(app.id, zoneId)}'
  params: {
    zoneName: last(split(zoneId, '/'))
    principalId: app.identity.principalId
  }
}]

module vaultPermissions 'vault-role.bicep' = [for vaultId in keyVaultResourceIds: {
  scope: resourceGroup(split(vaultId, '/')[2], split(vaultId, '/')[4])
  name: 'cert-vault-${uniqueString(app.id, vaultId)}'
  params: {
    vaultName: last(split(vaultId, '/'))
    principalId: app.identity.principalId
  }
}]

output deployedFunctionAppName string = app.name
output deployedStorageAccountName string = storage.name
