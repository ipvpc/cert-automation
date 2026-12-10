<#
.SYNOPSIS
    Syncs TLS certificates from Azure Key Vault to IIS (Direct HTTPS bindings and/or Centralized Certificate Store).
.DESCRIPTION
    Supports Windows PowerShell 5.1 and PowerShell 7+ without requiring the Az PowerShell module.
    Authenticates via Azure VM Managed Identity, Azure Arc Managed Identity, or an Entra App Registration.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'iis-sync.json')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

function ConvertFrom-Base64UrlToHex {
    param([Parameter(Mandatory)][string]$Value)

    $base64 = $Value.Replace('-', '+').Replace('_', '/')
    switch ($base64.Length % 4) {
        2 { $base64 += '==' }
        3 { $base64 += '=' }
    }
    $bytes = [System.Convert]::FromBase64String($base64)
    return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToUpperInvariant()
}

function Read-ProtectedSecretValue {
    param([string]$EnvVarName, [string]$DpapiPath)

    if (-not [string]::IsNullOrWhiteSpace($EnvVarName)) {
        $val = [Environment]::GetEnvironmentVariable($EnvVarName)
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            return $val
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($DpapiPath)) {
        $encrypted = (Get-Content -LiteralPath $DpapiPath -Raw).Trim()
        $secure = ConvertTo-SecureString -String $encrypted
        return [System.Net.NetworkCredential]::new('', $secure).Password
    }
    return $null
}

function Get-KeyVaultAccessToken {
    param([Parameter(Mandatory)]$AuthConfig)

    switch ($AuthConfig.mode) {
        'AzureVM' {
            $uri = 'http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://vault.azure.net'
            $response = Invoke-RestMethod -Uri $uri -Headers @{ Metadata = 'true' } -Method Get -UseBasicParsing
            return $response.access_token
        }
        'AzureArc' {
            if ([string]::IsNullOrWhiteSpace($env:IDENTITY_ENDPOINT)) {
                throw 'IDENTITY_ENDPOINT is not set. Ensure the Azure Connected Machine Agent (Azure Arc) is installed.'
            }
            $uri = "$($env:IDENTITY_ENDPOINT)?api-version=2020-06-01&resource=https://vault.azure.net"
            $challengeHeader = $null
            try {
                Invoke-WebRequest -Uri $uri -Headers @{ Metadata = 'true' } -Method Get -UseBasicParsing | Out-Null
            } catch {
                if ($_.Exception.Response) {
                    $challengeHeader = $_.Exception.Response.Headers['WWW-Authenticate']
                    if (-not $challengeHeader -and $_.Exception.Response.Headers.TryGetValues) {
                        $vals = $null
                        if ($_.Exception.Response.Headers.TryGetValues('WWW-Authenticate', [ref]$vals)) {
                            $challengeHeader = ($vals | Select-Object -First 1)
                        }
                    }
                }
            }
            if (-not $challengeHeader -or $challengeHeader -notmatch 'Basics+realm=(.+)$') {
                throw 'Failed to retrieve Azure Arc challenge secret path from IDENTITY_ENDPOINT.'
            }
            $secretFile = $Matches[1].Trim()
            $secret = (Get-Content -LiteralPath $secretFile -Raw).Trim()
            $response = Invoke-RestMethod -Uri $uri -Headers @{ Metadata = 'true'; Authorization = "Basic $secret" } -Method Get -UseBasicParsing
            return $response.access_token
        }
        'ServicePrincipal' {
            if ([string]::IsNullOrWhiteSpace($AuthConfig.tenantId) -or [string]::IsNullOrWhiteSpace($AuthConfig.clientId)) {
                throw 'ServicePrincipal auth requires tenantId and clientId.'
            }
            $clientSecret = Read-ProtectedSecretValue -EnvVarName $AuthConfig.clientSecretEnvVar -DpapiPath $AuthConfig.clientSecretDpapiPath
            if ([string]::IsNullOrWhiteSpace($clientSecret)) {
                throw 'ServicePrincipal auth requires clientSecretEnvVar or clientSecretDpapiPath.'
            }
            $uri = "https://login.microsoftonline.com/$($AuthConfig.tenantId)/oauth2/v2.0/token"
            $body = @{
                grant_type    = 'client_credentials'
                client_id     = $AuthConfig.clientId
                client_secret = $clientSecret
                scope         = 'https://vault.azure.net/.default'
            }
            $response = Invoke-RestMethod -Uri $uri -Method Post -Body $body -ContentType 'application/x-www-form-urlencoded' -UseBasicParsing
            return $response.access_token
        }
        default {
            throw "Unsupported auth.mode '$($AuthConfig.mode)'. Use AzureVM, AzureArc, or ServicePrincipal."
        }
    }
}

function Get-KeyVaultCertificateInfo {
    param([string]$VaultName, [string]$CertName, [string]$AccessToken)

    $uri = "https://$VaultName.vault.azure.net/certificates/$CertName/?api-version=7.4"
    $response = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Bearer $AccessToken" } -Method Get -UseBasicParsing
    return [pscustomobject]@{
        Thumbprint = ConvertFrom-Base64UrlToHex -Value $response.x5t
        Id         = $response.id
    }
}

function Get-KeyVaultPfxByteArray {
    param([string]$VaultName, [string]$CertName, [string]$AccessToken)

    $uri = "https://$VaultName.vault.azure.net/secrets/$CertName/?api-version=7.4"
    $response = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Bearer $AccessToken" } -Method Get -UseBasicParsing
    return [System.Convert]::FromBase64String($response.value)
}

function ConvertTo-CcsFileName {
    param([Parameter(Mandatory)][string]$Domain)

    $clean = $Domain.Trim().ToLowerInvariant()
    if ($clean.StartsWith('*.')) {
        $clean = '_' + $clean.Substring(1)
    }
    if (-not $clean.EndsWith('.pfx')) {
        $clean = "$clean.pfx"
    }
    return $clean
}

function Export-ReencryptedPfx {
    param([byte[]]$SourcePfxBytes, [string]$ExportSecret)

    $collection = [System.Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
    $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable -bor
        [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
    $collection.Import($SourcePfxBytes, $null, $flags)
    try {
        return $collection.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pkcs12, $ExportSecret)
    } finally {
        foreach ($item in $collection) {
            $item.Dispose()
        }
    }
}

function Get-PfxFileThumbprint {
    param([string]$FilePath, [string]$ReadSecret)

    if (-not (Test-Path -LiteralPath $FilePath)) {
        return $null
    }
    $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
        $FilePath,
        $ReadSecret,
        [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
    )
    try {
        return $cert.Thumbprint.ToUpperInvariant()
    } finally {
        $cert.Dispose()
    }
}

function Sync-CcsCertificate {
    param($Entry, [string]$Thumbprint, [string]$AccessToken)

    if ([string]::IsNullOrWhiteSpace($Entry.ccsPath)) {
        throw "CCS entry '$($Entry.keyVaultCertName)' requires ccsPath."
    }
    $ccsSecret = Read-ProtectedSecretValue -EnvVarName $Entry.ccsPasswordEnvVar -DpapiPath $Entry.ccsPasswordDpapiPath
    if ($null -eq $ccsSecret) {
        $ccsSecret = ''
    }

    $targets = @()
    if ($Entry.fileNames -and $Entry.fileNames.Count -gt 0) {
        $targets = @($Entry.fileNames | ForEach-Object { ConvertTo-CcsFileName -Domain $_ })
    } elseif ($Entry.domains -and $Entry.domains.Count -gt 0) {
        $targets = @($Entry.domains | ForEach-Object { ConvertTo-CcsFileName -Domain $_ })
    } else {
        throw "CCS entry '$($Entry.keyVaultCertName)' requires domains or fileNames."
    }

    $pendingFiles = @()
    foreach ($fileName in $targets) {
        $destPath = Join-Path $Entry.ccsPath $fileName
        $existingThumb = Get-PfxFileThumbprint -FilePath $destPath -ReadSecret $ccsSecret
        if ($existingThumb -ne $Thumbprint) {
            $pendingFiles += $destPath
        }
    }

    if ($pendingFiles.Count -eq 0) {
        Write-Information "CCS files for $($Entry.keyVaultCertName) already match $Thumbprint."
        return
    }

    $pfxBytes = Get-KeyVaultPfxByteArray -VaultName $Entry.keyVaultName -CertName $Entry.keyVaultCertName -AccessToken $AccessToken
    $outBytes = if ([string]::IsNullOrEmpty($ccsSecret)) {
        $pfxBytes
    } else {
        Export-ReencryptedPfx -SourcePfxBytes $pfxBytes -ExportSecret $ccsSecret
    }

    if (-not (Test-Path -LiteralPath $Entry.ccsPath)) {
        New-Item -ItemType Directory -Path $Entry.ccsPath -Force | Out-Null
    }

    foreach ($destPath in $pendingFiles) {
        $tempPath = "$destPath.tmp.$([guid]::NewGuid().ToString('N'))"
        try {
            [System.IO.File]::WriteAllBytes($tempPath, $outBytes)
            Move-Item -LiteralPath $tempPath -Destination $destPath -Force
            Write-Information "Updated CCS certificate $destPath ($Thumbprint)."
        } finally {
            if (Test-Path -LiteralPath $tempPath) {
                Remove-Item -LiteralPath $tempPath -Force -ErrorAction Ignore
            }
        }
    }
}

function Sync-DirectIisBinding {
    param($Entry, [string]$Thumbprint, [string]$AccessToken)

    Import-Module WebAdministration -ErrorAction Stop
    $storeName = if ([string]::IsNullOrWhiteSpace($Entry.storeName)) { 'WebHosting' } else { $Entry.storeName }
    $storePath = "Cert:\LocalMachine\$storeName"

    $existingCert = Get-ChildItem -Path $storePath | Where-Object { $_.Thumbprint -eq $Thumbprint } | Select-Object -First 1
    if (-not $existingCert) {
        $pfxBytes = Get-KeyVaultPfxByteArray -VaultName $Entry.keyVaultName -CertName $Entry.keyVaultCertName -AccessToken $AccessToken
        $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::MachineKeySet -bor
            [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::PersistKeySet
        if ($Entry.exportable) {
            $flags = $flags -bor [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable
        }

        $collection = [System.Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
        $collection.Import($pfxBytes, $null, $flags)

        $store = [System.Security.Cryptography.X509Certificates.X509Store]::new($storeName, [System.Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine)
        $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
        try {
            foreach ($cert in $collection) {
                if ($cert.HasPrivateKey) {
                    $store.Add($cert)
                }
            }
        } finally {
            $store.Close()
            foreach ($cert in $collection) {
                $cert.Dispose()
            }
        }
        Write-Information "Imported $($Entry.keyVaultCertName) ($Thumbprint) into $storePath."
    }

    $sites = if ($Entry.sites -and $Entry.sites.Count -gt 0) { @($Entry.sites) } else { @('*') }
    $hostHeaders = if ($Entry.hostHeaders -and $Entry.hostHeaders.Count -gt 0) { @($Entry.hostHeaders) } else { @() }

    $bindings = @()
    foreach ($site in $sites) {
        $bindings += @(Get-WebBinding -Name $site -Protocol 'https')
    }

    $matched = 0
    $updated = 0
    foreach ($binding in $bindings) {
        $parts = $binding.bindingInformation -split ':'
        $bindingHost = if ($parts.Count -ge 3) { $parts[2] } else { '' }

        if ($hostHeaders.Count -gt 0) {
            $isMatch = $false
            foreach ($pattern in $hostHeaders) {
                if ($bindingHost -ieq $pattern -or $bindingHost -ilike $pattern) {
                    $isMatch = $true
                    break
                }
            }
            if (-not $isMatch) {
                continue
            }
        }

        $matched++
        if ($binding.certificateHash -ine $Thumbprint -or $binding.certificateStoreName -ine $storeName) {
            $binding.AddSslCertificate($Thumbprint, $storeName)
            $updated++
            Write-Information "Bound $Thumbprint ($storeName) to IIS binding $($binding.bindingInformation)."
        }
    }

    if ($matched -eq 0) {
        Write-Warning "No IIS HTTPS bindings matched for $($Entry.keyVaultCertName)."
    } elseif ($updated -eq 0) {
        Write-Information "All $matched IIS HTTPS binding(s) for $($Entry.keyVaultCertName) already use $Thumbprint."
    }

    if ($Entry.pruneOldCertificates) {
        $newCert = Get-ChildItem -Path $storePath | Where-Object { $_.Thumbprint -eq $Thumbprint } | Select-Object -First 1
        if ($newCert) {
            $oldCerts = Get-ChildItem -Path $storePath | Where-Object {
                $_.Thumbprint -ne $Thumbprint -and
                $_.Subject -eq $newCert.Subject -and
                $_.NotAfter -lt (Get-Date)
            }
            foreach ($old in $oldCerts) {
                Remove-Item -LiteralPath $old.PSPath -Force
                Write-Information "Removed expired certificate $($old.Thumbprint) from $storePath."
            }
        }
    }
}

function Invoke-IisCertificateSync {
    param([Parameter(Mandatory)][string]$ConfigPath)

    $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    if (-not $config.auth -or -not $config.certificates -or $config.certificates.Count -eq 0) {
        throw 'Config must contain auth and a nonempty certificates array.'
    }

    $token = Get-KeyVaultAccessToken -AuthConfig $config.auth
    $failures = [System.Collections.Generic.List[string]]::new()

    foreach ($entry in $config.certificates) {
        try {
            $meta = Get-KeyVaultCertificateInfo -VaultName $entry.keyVaultName -CertName $entry.keyVaultCertName -AccessToken $token
            switch ($entry.mode) {
                'DirectBinding' {
                    Sync-DirectIisBinding -Entry $entry -Thumbprint $meta.Thumbprint -AccessToken $token
                }
                'CCS' {
                    Sync-CcsCertificate -Entry $entry -Thumbprint $meta.Thumbprint -AccessToken $token
                }
                default {
                    throw "Unsupported mode '$($entry.mode)'. Use DirectBinding or CCS."
                }
            }
        } catch {
            $failures.Add("$($entry.keyVaultName)/$($entry.keyVaultCertName) ($($entry.mode)): $($_.Exception.Message)")
        }
    }

    if ($failures.Count -gt 0) {
        throw ($failures -join [Environment]::NewLine)
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-IisCertificateSync -ConfigPath $ConfigPath
}
