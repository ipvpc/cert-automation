function Read-CertificateConfiguration {
    param([string]$Path)

    $orders = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate
    if ($orders -isnot [array] -or $orders.Count -eq 0) {
        throw 'certificates.json must contain a nonempty array of certificate orders.'
    }

    $names = @{}
    $destinations = @{}
    foreach ($order in $orders) {
        if ($order -isnot [System.Collections.IDictionary] -or $order.name -isnot [string] -or
            $order.name -cnotmatch '^[a-z0-9][a-z0-9-]{0,99}$' -or $names.ContainsKey($order.name)) {
            throw 'Every order needs a unique lowercase name of up to 100 letters, digits or hyphens.'
        }
        $names[$order.name] = $true

        if ($order.domains -isnot [array] -or $order.domains.Count -eq 0 -or
            @($order.domains | Where-Object { $_ -isnot [string] -or $_ -notmatch '^(\*\.)?([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$' }).Count) {
            throw "Order '$($order.name)' needs a list of DNS names. Use ASCII or Punycode for domain labels."
        }
        if ($order.dnsSubscriptionId -isnot [string] -or
            $order.dnsSubscriptionId -notmatch '^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$') {
            throw "Order '$($order.name)' needs a DNS subscription ID."
        }
        if ($order.keyVaults -isnot [array] -or $order.keyVaults.Count -eq 0 -or
            @($order.keyVaults | Where-Object { $_ -isnot [string] -or $_ -notmatch '^[a-z][a-z0-9-]{1,22}[a-z0-9]$' }).Count) {
            throw "Order '$($order.name)' needs a list of Key Vault names."
        }
        if (-not $order.Contains('keyVaultCertName')) {
            $order.keyVaultCertName = $order.name
        }
        if ($order.keyVaultCertName -isnot [string] -or $order.keyVaultCertName -notmatch '^[a-z0-9-]{1,119}$') {
            throw "Order '$($order.name)' has an invalid Key Vault certificate name."
        }
        foreach ($vault in $order.keyVaults) {
            $destination = "$vault/$($order.keyVaultCertName)"
            if ($destinations.ContainsKey($destination)) {
                throw "Key Vault destination '$destination' is configured more than once."
            }
            $destinations[$destination] = $true
        }
    }

    return $orders
}

function Save-AcmeState {
    param($Storage, [string]$StateBlob, [string]$StatePath, [string]$ArchivePath)

    # Each ACME request gets a fresh managed identity token. Posh-ACME stores plugin arguments on disk.
    Get-ChildItem -LiteralPath $StatePath -Recurse -Force -File -Filter 'pluginargs.json' |
        Remove-Item -Force
    Remove-Item -LiteralPath $ArchivePath -Force -ErrorAction Ignore
    [IO.Compression.ZipFile]::CreateFromDirectory($StatePath, $ArchivePath)
    Set-AzStorageBlobContent -Context $Storage -Container 'acme-state' -Blob $StateBlob -File $ArchivePath -Force |
        Out-Null
}

function Publish-CertificateArtifact {
    param($Storage, [string]$Prefix, $Certificate, [string]$WorkPath)

    $manifestBlob = "$Prefix/latest.json"
    $manifestPath = Join-Path $WorkPath 'latest.json'
    if (Get-AzStorageBlob -Context $Storage -Container 'certificates' -Prefix $manifestBlob |
        Where-Object Name -EQ $manifestBlob) {
        Get-AzStorageBlobContent -Context $Storage -Container 'certificates' -Blob $manifestBlob `
            -Destination $manifestPath -Force | Out-Null
        $current = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        if ($current.thumbprint -eq $Certificate.Thumbprint) { return }
    }

    $version = "$Prefix/$($Certificate.Thumbprint)"
    $files = @{
        'cert.cer' = $Certificate.CertFile
        'cert.key' = $Certificate.KeyFile
        'chain.cer' = $Certificate.ChainFile
        'fullchain.cer' = $Certificate.FullChainFile
        'cert.pfx' = $Certificate.PfxFile
        'fullchain.pfx' = $Certificate.PfxFullChain
    }
    foreach ($name in $files.Keys) {
        Set-AzStorageBlobContent -Context $Storage -Container 'certificates' -Blob "$version/$name" `
            -File $files[$name] -Force | Out-Null
    }
    @{
        thumbprint = $Certificate.Thumbprint
        expiresUtc = $Certificate.NotAfter.ToUniversalTime().ToString('o')
        path = "$version/"
    } | ConvertTo-Json | Set-Content -LiteralPath $manifestPath -Encoding utf8
    Set-AzStorageBlobContent -Context $Storage -Container 'certificates' -Blob $manifestBlob `
        -File $manifestPath -Force | Out-Null
}

function Invoke-CertificateCheck {
    param([array]$Orders, [string]$Server, [string]$Contact, [string]$StorageAccount)

    $storage = New-AzStorageContext -StorageAccountName $StorageAccount -UseConnectedAccount
    $workPath = [IO.Directory]::CreateTempSubdirectory('cert-renewal-').FullName
    $statePath = Join-Path $workPath 'state'
    $archivePath = Join-Path $workPath 'state.zip'
    $stateBlob = "$Server/state.zip"
    $previousAcmeHome = $env:POSHACME_HOME
    $failures = [System.Collections.Generic.List[string]]::new()

    try {
        New-Item -ItemType Directory -Path $statePath | Out-Null
        if (Get-AzStorageBlob -Context $storage -Container 'acme-state' -Prefix $stateBlob |
            Where-Object Name -EQ $stateBlob) {
            Get-AzStorageBlobContent -Context $storage -Container 'acme-state' -Blob $stateBlob `
                -Destination $archivePath -Force | Out-Null
            Expand-Archive -LiteralPath $archivePath -DestinationPath $statePath
        }

        $env:POSHACME_HOME = $statePath
        Import-Module Posh-ACME -Force
        Set-PAServer -DirectoryUrl $Server | Out-Null
        if (-not (Get-PAAccount)) {
            New-PAAccount -Contact $Contact -AcceptTOS | Out-Null
            Save-AcmeState -Storage $storage -StateBlob $stateBlob -StatePath $statePath -ArchivePath $archivePath
        }

        foreach ($order in $Orders) {
            try {
                $acmeOrder = Get-PAOrder -Name $order.name
                if ($acmeOrder) {
                    $existingDomains = @($acmeOrder.MainDomain) + @($acmeOrder.SANs | Where-Object { $_ })
                    if (Compare-Object ($existingDomains | Sort-Object -Unique) ($order.domains | Sort-Object -Unique)) {
                        throw 'The DNS names differ from the saved ACME order. Use a new order name to issue a replacement.'
                    }
                }
                $cert = Get-PACertificate -Name $order.name
                if (-not $cert -or -not $acmeOrder.RenewAfter -or [DateTimeOffset]::Parse($acmeOrder.RenewAfter) -le [DateTimeOffset]::UtcNow) {
                    $pluginArgs = @{
                        AZSubscriptionId = $order.dnsSubscriptionId
                        AZAccessTokenSecure = (Get-AzAccessToken -ResourceTypeName Arm).Token
                    }
                    try {
                        if ($cert) {
                            Submit-Renewal -Name $order.name -PluginArgs $pluginArgs | Out-Null
                        } else {
                            New-PACertificate -Name $order.name -Domain $order.domains -Plugin Azure `
                                -PluginArgs $pluginArgs -AcceptTOS | Out-Null
                        }
                    } finally {
                        # Persist the account and order before distributing the cert so delivery can be retried.
                        Save-AcmeState -Storage $storage -StateBlob $stateBlob -StatePath $statePath -ArchivePath $archivePath
                    }
                    $cert = Get-PACertificate -Name $order.name
                }
                if (-not $cert -or $cert.NotAfter -le (Get-Date)) {
                    throw 'There is no current certificate to distribute.'
                }
            } catch {
                $failures.Add("ACME order '$($order.name)': $($_.Exception.Message)")
                continue
            }

            try {
                Publish-CertificateArtifact -Storage $storage -Prefix "$Server/$($order.name)" -Certificate $cert -WorkPath $workPath
            } catch {
                $failures.Add("Blob output for '$($order.name)': $($_.Exception.Message)")
            }

            $vaultCertName = $order.keyVaultCertName
            if ($Server -eq 'LE_STAGE') { $vaultCertName = "staging-$vaultCertName" }
            foreach ($vault in $order.keyVaults) {
                try {
                    $current = Get-AzKeyVaultCertificate -VaultName $vault -Name $vaultCertName
                    if ($current.Thumbprint -ne $cert.Thumbprint) {
                        Import-AzKeyVaultCertificate -VaultName $vault -Name $vaultCertName `
                            -FilePath $cert.PfxFullChain -Password $cert.PfxPass | Out-Null
                        Write-Information "Imported $($cert.Thumbprint) into $vault/$vaultCertName."
                    }
                } catch {
                    $failures.Add("Key Vault '$vault/$vaultCertName': $($_.Exception.Message)")
                }
            }
        }
        if ($failures.Count) { throw ($failures -join [Environment]::NewLine) }
    } finally {
        $env:POSHACME_HOME = $previousAcmeHome
        Remove-Item -LiteralPath $workPath -Recurse -Force
    }
}
