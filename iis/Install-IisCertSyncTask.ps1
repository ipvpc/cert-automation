<#
.SYNOPSIS
    Installs a daily Windows Scheduled Task to run Sync-IisCertificates.ps1.
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'Sync-IIS-Certificates',
    [string]$ScriptPath = (Join-Path $PSScriptRoot 'Sync-IisCertificates.ps1'),
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'iis-sync.json'),
    [string]$DailyAt = '03:30',
    [string]$RunAsAccount = 'NT AUTHORITY\SYSTEM'
)

$ErrorActionPreference = 'Stop'

$resolvedScript = (Resolve-Path -LiteralPath $ScriptPath).Path
$resolvedConfig = (Resolve-Path -LiteralPath $ConfigPath).Path

$psExe = if (Get-Command 'pwsh.exe' -ErrorAction SilentlyContinue) { 'pwsh.exe' } else { 'powershell.exe' }
$arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$resolvedScript`" -ConfigPath `"$resolvedConfig`""

$action = New-ScheduledTaskAction -Execute $psExe -Argument $arguments
$trigger = New-ScheduledTaskTrigger -Daily -At $DailyAt
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

if ($RunAsAccount -eq 'NT AUTHORITY\SYSTEM') {
    $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
} else {
    $principal = New-ScheduledTaskPrincipal -UserId $RunAsAccount -LogonType Password -RunLevel Highest
}

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
Write-Information "Registered scheduled task '$TaskName' running daily at $DailyAt as $RunAsAccount."
