param($Timer)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot 'CertificateAutomation.ps1')
$configFile = Join-Path $PSScriptRoot '../certificates.json'
$orders = Read-CertificateConfiguration -Path $configFile
$smtpConfig = Read-SmtpConfiguration

if ($env:ACME_SERVER -notin @('LE_STAGE', 'LE_PROD') -or
    [string]::IsNullOrWhiteSpace($env:ACME_CONTACT_EMAIL) -or
    [string]::IsNullOrWhiteSpace($env:CERT_STORAGE_ACCOUNT)) {
    throw 'Set ACME_SERVER (LE_STAGE or LE_PROD), ACME_CONTACT_EMAIL and CERT_STORAGE_ACCOUNT.'
}

if ($Timer.IsPastDue) {
    Write-Information 'Running a missed certificate check.'
}

Invoke-CertificateCheck -Orders $orders -Server $env:ACME_SERVER -Contact $env:ACME_CONTACT_EMAIL `
    -StorageAccount $env:CERT_STORAGE_ACCOUNT -SmtpConfig $smtpConfig
