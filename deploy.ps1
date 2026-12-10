#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$ResourceGroup,
    [Parameter(Mandatory)] [string]$ParametersFile,
    [string]$CertificatesFile = (Join-Path $PSScriptRoot 'certificates.json')
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. (Join-Path $PSScriptRoot 'RenewCertificates/CertificateAutomation.ps1')
$parametersPath = (Resolve-Path -LiteralPath $ParametersFile).Path
$configPath = (Resolve-Path -LiteralPath $CertificatesFile).Path
$null = Read-CertificateConfiguration -Path $configPath
$null = Get-Command az

$work = [IO.Directory]::CreateTempSubdirectory('cert-automation-deploy-').FullName
try {
    $package = Join-Path $work 'package'
    New-Item -Path $package -ItemType Directory | Out-Null
    foreach ($item in @('host.json', 'requirements.psd1', 'profile.ps1', 'RenewCertificates')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $item) -Destination $package -Recurse
    }
    Copy-Item -LiteralPath $configPath -Destination (Join-Path $package 'certificates.json')
    $zipPath = Join-Path $work 'function.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($package, $zipPath)

    $appName = az deployment group create --resource-group $ResourceGroup `
        --template-file (Join-Path $PSScriptRoot 'infra/main.bicep') --parameters "@$parametersPath" `
        --query properties.outputs.deployedFunctionAppName.value --output tsv
    if (-not $appName) { throw 'The deployment did not return a Function App name.' }

    az functionapp deployment source config-zip --resource-group $ResourceGroup --name $appName --src $zipPath
} finally {
    Remove-Item -LiteralPath $work -Force -Recurse
}
