param location string = resourceGroup().location
param functionAppName string = 'func-cert-${uniqueString(resourceGroup().id)}'
param storageAccountName string = 'stcert${uniqueString(resourceGroup().id)}'
param appConfigName string = 'appcs-cert-${uniqueString(resourceGroup().id)}'
@allowed([
  'free'
  'standard'
])
param appConfigSku string = 'free'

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

@description('Optional resource ID of an existing Azure RBAC Key Vault holding password secrets (e.g. SMTP and PFX passwords).')
param configKeyVaultResourceId string = ''
@description('Optional Key Vault secret name for the PFX export password. Leave empty to use the Posh-ACME default.')
param pfxPasswordSecretName string = ''

@description('Optional SMTP server hostname for renewal email notifications. Leave empty to disable.')
param smtpHost string = ''
param smtpPort int = 587
param smtpUseSsl bool = true
param smtpUsername string = ''
@description('Optional Key Vault secret name for the SMTP password in configKeyVaultResourceId.')
param smtpPasswordSecretName string = ''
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

resource appConfig 'Microsoft.AppConfiguration/configurationStores@2024-05-01' = {
  name: appConfigName
  location: location
  sku: { name: appConfigSku }
  properties: {
    disableLocalAuth: true
  }
}

var appConfigEntries = concat(
  [
    { key: 'CertAutomation:CertStorageAccount', value: storage.name }
    { key: 'CertAutomation:AcmeServer', value: acmeServer }
    { key: 'CertAutomation:AcmeContactEmail', value: acmeContactEmail }
    { key: 'CertAutomation:RenewalSchedule', value: renewalSchedule }
  ],
  empty(smtpHost) ? [] : [
    { key: 'CertAutomation:SmtpHost', value: smtpHost }
    { key: 'CertAutomation:SmtpPort', value: string(smtpPort) }
    { key: 'CertAutomation:SmtpUseSsl', value: string(smtpUseSsl) }
    { key: 'CertAutomation:NotifyEmailFrom', value: notifyEmailFrom }
    { key: 'CertAutomation:NotifyEmailTo', value: notifyEmailTo }
  ],
  empty(smtpHost) || empty(smtpUsername) ? [] : [
    { key: 'CertAutomation:SmtpUsername', value: smtpUsername }
  ]
)

resource appConfigValues 'Microsoft.AppConfiguration/configurationStores/keyValues@2024-05-01' = [for entry in appConfigEntries: {
  parent: appConfig
  name: entry.key
  properties: {
    value: entry.value
  }
}]

var storageConnection = 'DefaultEndpointsProtocol=https;AccountName=${storage.name};AccountKey=${storage.listKeys().keys[0].value};EndpointSuffix=${environment().suffixes.storage}'
var secretsVaultName = empty(configKeyVaultResourceId) ? '' : last(split(configKeyVaultResourceId, '/'))
var appConfigEndpoint = appConfig.properties.endpoint

var smtpAppSettings = empty(smtpHost) ? [] : concat(
  [
    { name: 'SMTP_HOST', value: '@Microsoft.AppConfiguration(Endpoint=${appConfigEndpoint}; Key=CertAutomation:SmtpHost)' }
    { name: 'SMTP_PORT', value: '@Microsoft.AppConfiguration(Endpoint=${appConfigEndpoint}; Key=CertAutomation:SmtpPort)' }
    { name: 'SMTP_USE_SSL', value: '@Microsoft.AppConfiguration(Endpoint=${appConfigEndpoint}; Key=CertAutomation:SmtpUseSsl)' }
    { name: 'NOTIFY_EMAIL_FROM', value: '@Microsoft.AppConfiguration(Endpoint=${appConfigEndpoint}; Key=CertAutomation:NotifyEmailFrom)' }
    { name: 'NOTIFY_EMAIL_TO', value: '@Microsoft.AppConfiguration(Endpoint=${appConfigEndpoint}; Key=CertAutomation:NotifyEmailTo)' }
  ],
  empty(smtpUsername) ? [] : [
    { name: 'SMTP_USERNAME', value: '@Microsoft.AppConfiguration(Endpoint=${appConfigEndpoint}; Key=CertAutomation:SmtpUsername)' }
  ],
  empty(secretsVaultName) || empty(smtpPasswordSecretName) ? [] : [
    { name: 'SMTP_PASSWORD', value: '@Microsoft.KeyVault(VaultName=${secretsVaultName};SecretName=${smtpPasswordSecretName})' }
  ]
)

var pfxPasswordSettings = empty(secretsVaultName) || empty(pfxPasswordSecretName) ? [] : [
  { name: 'PFX_PASSWORD', value: '@Microsoft.KeyVault(VaultName=${secretsVaultName};SecretName=${pfxPasswordSecretName})' }
]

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
        { name: 'CERT_STORAGE_ACCOUNT', value: '@Microsoft.AppConfiguration(Endpoint=${appConfigEndpoint}; Key=CertAutomation:CertStorageAccount)' }
        { name: 'ACME_SERVER', value: '@Microsoft.AppConfiguration(Endpoint=${appConfigEndpoint}; Key=CertAutomation:AcmeServer)' }
        { name: 'ACME_CONTACT_EMAIL', value: '@Microsoft.AppConfiguration(Endpoint=${appConfigEndpoint}; Key=CertAutomation:AcmeContactEmail)' }
        { name: 'RENEWAL_SCHEDULE', value: '@Microsoft.AppConfiguration(Endpoint=${appConfigEndpoint}; Key=CertAutomation:RenewalSchedule)' }
      ], pfxPasswordSettings, smtpAppSettings)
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

var appConfigReaderRole = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '516239f1-63e1-4d78-a4de-a74fb236a071')
resource appConfigPermissions 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: appConfig
  name: guid(appConfig.id, app.id, appConfigReaderRole)
  properties: {
    principalId: app.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: appConfigReaderRole
  }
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

module secretsVaultPermissions 'vault-secrets-role.bicep' = [for vaultId in (empty(configKeyVaultResourceId) ? [] : [configKeyVaultResourceId]): {
  scope: resourceGroup(split(vaultId, '/')[2], split(vaultId, '/')[4])
  name: 'cert-secrets-${uniqueString(app.id, vaultId)}'
  params: {
    vaultName: last(split(vaultId, '/'))
    principalId: app.identity.principalId
  }
}]

output deployedFunctionAppName string = app.name
output deployedStorageAccountName string = storage.name
output deployedAppConfigName string = appConfig.name
