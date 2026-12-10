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

function Read-SmtpConfiguration {
    if ([string]::IsNullOrWhiteSpace($env:SMTP_HOST)) {
        return $null
    }

    $port = 587
    if (-not [string]::IsNullOrWhiteSpace($env:SMTP_PORT)) {
        if (-not [int]::TryParse($env:SMTP_PORT, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
            throw 'SMTP_PORT must be a port number between 1 and 65535.'
        }
    }

    $useSsl = $true
    if (-not [string]::IsNullOrWhiteSpace($env:SMTP_USE_SSL)) {
        $useSsl = $env:SMTP_USE_SSL -notin @('false', '0', 'no')
    }

    if ([string]::IsNullOrWhiteSpace($env:NOTIFY_EMAIL_FROM) -or
        [string]::IsNullOrWhiteSpace($env:NOTIFY_EMAIL_TO)) {
        throw 'Set NOTIFY_EMAIL_FROM and NOTIFY_EMAIL_TO when SMTP_HOST is configured.'
    }

    return @{
        Host     = $env:SMTP_HOST.Trim()
        Port     = $port
        UseSsl   = $useSsl
        Username = $env:SMTP_USERNAME
        Password = $env:SMTP_PASSWORD
        From     = $env:NOTIFY_EMAIL_FROM.Trim()
        To       = $env:NOTIFY_EMAIL_TO.Trim()
    }
}

function Send-SmtpMessage {
    param([hashtable]$SmtpConfig, [string]$Subject, [string]$Body)

    $recipients = @($SmtpConfig.To -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($recipients.Count -eq 0) {
        throw 'NOTIFY_EMAIL_TO must contain at least one email address.'
    }

    $message = [System.Net.Mail.MailMessage]::new()
    $client = [System.Net.Mail.SmtpClient]::new($SmtpConfig.Host, [int]$SmtpConfig.Port)
    try {
        $message.From = [System.Net.Mail.MailAddress]::new($SmtpConfig.From)
        foreach ($recipient in $recipients) {
            $message.To.Add($recipient)
        }
        $message.Subject = $Subject
        $message.Body = $Body

        $client.EnableSsl = [bool]$SmtpConfig.UseSsl
        if (-not [string]::IsNullOrWhiteSpace($SmtpConfig.Username)) {
            $client.Credentials = [System.Net.NetworkCredential]::new($SmtpConfig.Username, $SmtpConfig.Password)
        }
        $client.Send($message)
    } finally {
        $client.Dispose()
        $message.Dispose()
    }
}

function Send-RenewalNotification {
    param(
        [hashtable]$SmtpConfig,
        [string]$Server,
        [hashtable]$Order,
        [string]$Action,
        $Certificate,
        [string[]]$VaultResults
    )

    if (-not $SmtpConfig -or [string]::IsNullOrWhiteSpace($SmtpConfig.Host)) {
        return
    }

    $subject = "[$Server] Certificate $($Action): $($Order.name)"
    $vaultSummary = if ($VaultResults -and $VaultResults.Count -gt 0) {
        ($VaultResults | ForEach-Object { "- $_" }) -join [Environment]::NewLine
    } else {
        '- none'
    }
    $body = @(
        "Action: $Action"
        "ACME Server: $Server"
        "Order: $($Order.name)"
        "Domains: $($Order.domains -join ', ')"
        "Thumbprint: $($Certificate.Thumbprint)"
        "Expires (UTC): $($Certificate.NotAfter.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss UTC'))"
        "Blob Path: certificates/$Server/$($Order.name)/$($Certificate.Thumbprint)/"
        ''
        'Key Vault Results:'
        $vaultSummary
    ) -join [Environment]::NewLine

    Send-SmtpMessage -SmtpConfig $SmtpConfig -Subject $subject -Body $body
    Write-Information "Sent $Action notification for $($Order.name) to $($SmtpConfig.To)."
}

function Send-FailureNotification {
    param(
        [hashtable]$SmtpConfig,
        [string]$Server,
        [string[]]$Failures
    )

    if (-not $SmtpConfig -or [string]::IsNullOrWhiteSpace($SmtpConfig.Host) -or -not $Failures -or $Failures.Count -eq 0) {
        return
    }

    $subject = "[$Server] Certificate Automation FAILED ($($Failures.Count) error(s))"
    $failureLines = ($Failures | ForEach-Object { "- $_" }) -join [Environment]::NewLine
    $body = @(
        "ACME Server: $Server"
        "Timestamp (UTC): $([DateTimeOffset]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss UTC'))"
        ''
        'Failures:'
        $failureLines
    ) -join [Environment]::NewLine

    Send-SmtpMessage -SmtpConfig $SmtpConfig -Subject $subject -Body $body
    Write-Information "Sent failure notification ($($Failures.Count) error(s)) to $($SmtpConfig.To)."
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
    param(
        [array]$Orders,
        [string]$Server,
        [string]$Contact,
        [string]$StorageAccount,
        [hashtable]$SmtpConfig = $null,
        [Security.SecureString]$PfxPassSecure = $null
    )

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
            $action = $null
            try {
                $acmeOrder = Get-PAOrder -Name $order.name
                if ($acmeOrder) {
                    $existingDomains = @($acmeOrder.MainDomain) + @($acmeOrder.SANs | Where-Object { $_ })
                    if (Compare-Object ($existingDomains | Sort-Object -Unique) ($order.domains | Sort-Object -Unique)) {
                        throw 'The DNS names differ from the saved ACME order. Use a new order name to issue a replacement.'
                    }
                }
                $cert = Get-PACertificate -Name $order.name
                $previousThumbprint = if ($cert) { $cert.Thumbprint } else { $null }
                if (-not $cert -or -not $acmeOrder.RenewAfter -or [DateTimeOffset]::Parse($acmeOrder.RenewAfter) -le [DateTimeOffset]::UtcNow) {
                    $pluginArgs = @{
                        AZSubscriptionId = $order.dnsSubscriptionId
                        AZAccessTokenSecure = (Get-AzAccessToken -ResourceTypeName Arm).Token
                    }
                    $hadExistingCert = [bool]$cert
                    try {
                        if ($hadExistingCert) {
                            Submit-Renewal -Name $order.name -PluginArgs $pluginArgs | Out-Null
                        } else {
                            $newCertParams = @{
                                Name       = $order.name
                                Domain     = $order.domains
                                Plugin     = 'Azure'
                                PluginArgs = $pluginArgs
                                AcceptTOS  = $true
                            }
                            if ($PfxPassSecure) {
                                $newCertParams.PfxPassSecure = $PfxPassSecure
                            }
                            New-PACertificate @newCertParams | Out-Null
                        }
                    } finally {
                        # Persist the account and order before distributing the cert so delivery can be retried.
                        Save-AcmeState -Storage $storage -StateBlob $stateBlob -StatePath $statePath -ArchivePath $archivePath
                    }
                    $cert = Get-PACertificate -Name $order.name
                    if ($cert -and $cert.Thumbprint -ne $previousThumbprint) {
                        $action = if ($hadExistingCert) { 'Renewed' } else { 'Issued' }
                    }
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
            $vaultResults = [System.Collections.Generic.List[string]]::new()
            foreach ($vault in $order.keyVaults) {
                try {
                    $current = Get-AzKeyVaultCertificate -VaultName $vault -Name $vaultCertName
                    if ($current.Thumbprint -ne $cert.Thumbprint) {
                        Import-AzKeyVaultCertificate -VaultName $vault -Name $vaultCertName `
                            -FilePath $cert.PfxFullChain -Password $cert.PfxPass | Out-Null
                        Write-Information "Imported $($cert.Thumbprint) into $vault/$vaultCertName."
                        $vaultResults.Add("$vault/$($vaultCertName): imported")
                    } else {
                        $vaultResults.Add("$vault/$($vaultCertName): unchanged")
                    }
                } catch {
                    $failures.Add("Key Vault '$vault/$vaultCertName': $($_.Exception.Message)")
                    $vaultResults.Add("$vault/$($vaultCertName): failed ($($_.Exception.Message))")
                }
            }

            if ($action -and $SmtpConfig -and -not [string]::IsNullOrWhiteSpace($SmtpConfig.Host)) {
                try {
                    Send-RenewalNotification -SmtpConfig $SmtpConfig -Server $Server -Order $order `
                        -Action $action -Certificate $cert -VaultResults $vaultResults.ToArray()
                } catch {
                    $failures.Add("Email notification for '$($order.name)': $($_.Exception.Message)")
                }
            }
        }
    } catch {
        $failures.Add("Run failure: $($_.Exception.Message)")
    } finally {
        $env:POSHACME_HOME = $previousAcmeHome
        Remove-Item -LiteralPath $workPath -Recurse -Force -ErrorAction Ignore
    }

    if ($failures.Count) {
        $nonEmailFailures = @($failures | Where-Object { $_ -notlike 'Email notification for *' })
        if ($nonEmailFailures.Count -gt 0 -and $SmtpConfig -and -not [string]::IsNullOrWhiteSpace($SmtpConfig.Host)) {
            try {
                Send-FailureNotification -SmtpConfig $SmtpConfig -Server $Server -Failures $failures.ToArray()
            } catch {
                Write-Warning "Failed to send failure notification email: $($_.Exception.Message)"
            }
        }
        throw ($failures -join [Environment]::NewLine)
    }
}
