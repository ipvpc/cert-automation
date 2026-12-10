# Certificate automation

This Azure Function issues and renews Let’s Encrypt certificates using Posh-ACME and Azure DNS. Each certificate can be imported into several existing Azure Key Vaults. The Function App authenticates with a system-assigned managed identity.

## Configure and deploy

You need PowerShell 7.4, a current Azure CLI with Bicep support, a resource group for the Function App, and existing public Azure DNS zones and Key Vaults. The deployment identity needs permission to create resources and assign Azure roles at the relevant scopes. The DNS zones and vaults can be in other resource groups or subscriptions in the same Microsoft Entra tenant. The Function App must be able to reach each vault's data endpoint.

1. Copy `certificates.example.json` to `certificates.json`. Add one order per certificate. Set a stable `name`, the full set of DNS names (including apex and wildcard separately when needed), the subscription containing the zones for that order, and the list of Key Vault names. Set `keyVaultCertName` to the certificate name the existing service uses. It defaults to the order name. All DNS zones for a single order must be in one subscription.
2. Copy `infra/deployment.example.json` to `infra/deployment.local.json`. Set your ACME contact email and enter the full Azure resource IDs of the DNS zones and vaults used by the orders. Issuance accepts the Let's Encrypt subscriber agreement for the ACME account. The default runs daily at 03:00 UTC. Set `renewalSchedule` in the parameter file to use a different six-field Azure Functions timer expression.
3. Deploy using your Azure operator login.

```powershell
az login
az account set --subscription '<function-app-subscription>'
./deploy.ps1 -ResourceGroup '<resource-group>' -ParametersFile ./infra/deployment.local.json
```

The template provisions a Windows Consumption Function App with PowerShell 7.4, an Azure App Configuration store, a storage account, and Application Insights. Non-secret settings are stored in App Configuration under `CertAutomation:*` and referenced by the Function App via `@Microsoft.AppConfiguration(...)`. Passwords (`SMTP_PASSWORD` and optional `PFX_PASSWORD`) are stored as secrets in an existing Key Vault (`configKeyVaultResourceId`) and referenced via `@Microsoft.KeyVault(...)`.

The template assigns **App Configuration Data Reader** on the App Configuration store, **DNS Zone Contributor** on the specified zones, **Key Vault Certificates Officer** on the target certificate vaults, **Key Vault Secrets User** on `configKeyVaultResourceId` (when set), and **Storage Blob Data Contributor** on the two private blob containers. For a vault using legacy access policies, grant the Function App identity certificate **Get** and **Import** permissions (and secret **Get** on the secrets vault) through that policy. The template's vault role assignments apply to Azure RBAC vaults.

Start with `LE_STAGE`. In staging the function imports under `staging-<certificate-name>` and writes to the `LE_STAGE/` blob prefix. Staging certificates are untrusted by browsers. After checking Application Insights, the blob manifest, and the staging certificate in the vaults, set `acmeServer` to `LE_PROD` and rerun the deployment. Production keeps its own ACME account and uses the configured Key Vault names exactly.

## What happens on a run

- The function restores its account and orders from a private `acme-state/<ACME server>/state.zip` blob. An empty installation creates a Let's Encrypt account automatically.
- A missing certificate starts a new ACME order. Renewal uses the order's renewal window. Posh-ACME writes DNS-01 challenge TXT records to the public Azure DNS zone and completes the challenge with Let's Encrypt.
- Updated ACME state is uploaded before the new certificate is distributed. Every run checks the current thumbprint in each configured vault and imports `fullchain.pfx` only when the vault is missing the certificate or has a different version. A destination failure is recorded while the run continues with the remaining destinations. Once the failure is resolved, a later run can deliver the saved certificate.
- When SMTP is configured, the function sends a notification email after each issuance or renewal with the domains, thumbprint, UTC expiry, blob path, and per-vault import status, and sends a failure alert email if any step fails during a run. Successful runs where no certificate changed do not send email.
- Adding a vault only requires updating the configuration and granting access. To change the DNS names in an existing order, give the replacement a new order name and keep the same `keyVaultCertName` if it should replace the deployed certificate.

Key Vault import creates a new certificate version. Configure each consuming service to follow the latest version if supported. Services pinned to a specific version need their reference updated separately.

## App Configuration and Key Vault secrets

Non-secret settings live in Azure App Configuration and can be updated there without redeploying:

| App Configuration Key | Function App Setting | Description |
| --- | --- | --- |
| `CertAutomation:CertStorageAccount` | `CERT_STORAGE_ACCOUNT` | Storage account for ACME state and published certs |
| `CertAutomation:AcmeServer` | `ACME_SERVER` | `LE_STAGE` or `LE_PROD` |
| `CertAutomation:AcmeContactEmail` | `ACME_CONTACT_EMAIL` | Let's Encrypt account contact email |
| `CertAutomation:RenewalSchedule` | `RENEWAL_SCHEDULE` | Six-field timer CRON expression |
| `CertAutomation:SmtpHost` | `SMTP_HOST` | Optional SMTP server hostname (leave empty to disable email) |
| `CertAutomation:SmtpPort` | `SMTP_PORT` | SMTP port (default `587`) |
| `CertAutomation:SmtpUseSsl` | `SMTP_USE_SSL` | Enable TLS/STARTTLS (default `true`) |
| `CertAutomation:SmtpUsername` | `SMTP_USERNAME` | Optional SMTP username (omit for unauthenticated relay) |
| `CertAutomation:NotifyEmailFrom` | `NOTIFY_EMAIL_FROM` | Sender email address |
| `CertAutomation:NotifyEmailTo` | `NOTIFY_EMAIL_TO` | Comma- or semicolon-separated recipient email addresses |

Passwords are never stored in App Configuration or Bicep parameter files. Create the secrets in your Key Vault first, then set `configKeyVaultResourceId` and the secret names in `infra/deployment.local.json`:

| Parameter | Function App Setting | Description |
| --- | --- | --- |
| `configKeyVaultResourceId` | — | Resource ID of the Key Vault holding password secrets (can be one of your existing vaults) |
| `smtpPasswordSecretName` | `SMTP_PASSWORD` | Key Vault secret name for the SMTP password |
| `pfxPasswordSecretName` | `PFX_PASSWORD` | Optional Key Vault secret name for the PFX export password (defaults to `poshacme` when omitted) |

## Certificate files in Blob Storage

Read `<ACME server>/<order name>/latest.json` in the private `certificates` container to get the blob prefix for the latest complete set. The version is published after all six files are uploaded.

| File | Contents |
| --- | --- |
| `cert.cer` | PEM leaf certificate |
| `cert.key` | PEM private key |
| `chain.cer` | PEM intermediate chain |
| `fullchain.cer` | PEM leaf certificate and chain |
| `cert.pfx` | PKCS#12 leaf certificate and private key |
| `fullchain.pfx` | PKCS#12 leaf certificate, chain and private key |

For nginx use `fullchain.cer` with `cert.key`. For IIS use `fullchain.pfx`. PFX files use the Key Vault `PFX_PASSWORD` secret when configured, or Posh-ACME's default password (`poshacme`) otherwise. Restrict access to both containers because the state archive contains the ACME account key and both containers contain TLS private keys. Blob versions and older thumbprint folders are retained. Set your storage retention policy around your rollback requirements.

## Automating remote IIS servers (on-prem and Azure)

The `iis/` folder contains a lightweight pull script (`Sync-IisCertificates.ps1`) that works on Windows PowerShell 5.1 and PowerShell 7+ without installing the `Az` module. It pulls the latest certificate directly from Azure Key Vault over HTTPS (outbound 443 only) and supports both activation modes:

- **`DirectBinding`**: Imports the PFX into `Cert:\LocalMachine\WebHosting` (or `My`), rebinds matching IIS HTTPS bindings only when the thumbprint changes, and optionally prunes expired certificates.
- **`CCS` (Centralized Certificate Store)**: Re-encrypts the PFX with your IIS CCS private-key password and atomically writes `<domain>.pfx` (wildcards like `*.example.com` map to `_.example.com.pfx`) to your SMB/Azure Files share.

### Setup on an IIS server

1. Grant the server's identity **Key Vault Certificates User** and **Key Vault Secrets User** on the target Key Vault (or certificate **Get** + secret **Get** on legacy access policies).
2. Copy `iis/iis-sync.example.json` to `iis/iis-sync.json` and set `auth.mode`:
   - `AzureVM` — Azure VMs with a Managed Identity.
   - `AzureArc` — On-prem Windows servers onboarded to Azure Arc.
   - `ServicePrincipal` — Standalone on-prem servers using an Entra App Registration (`tenantId`, `clientId`, and `clientSecretDpapiPath` or `clientSecretEnvVar`).
3. If using DPAPI files for `clientSecretDpapiPath` or `ccsPasswordDpapiPath`, create them under the same account that runs the Scheduled Task:

```powershell
Read-Host -AsSecureString | ConvertFrom-SecureString | Set-Content C:\CertSync\ccs-password.dpapi
```

4. Test once and register the daily Scheduled Task:

```powershell
.\iis\Sync-IisCertificates.ps1 -ConfigPath .\iis\iis-sync.json
.\iis\Install-IisCertSyncTask.ps1 -ConfigPath C:\CertSync\iis-sync.json -DailyAt '03:30'
```

For CCS on a domain SMB share, pass `-RunAsAccount 'DOMAIN\gmsa-certsync$'` (or a domain service account with write access to the share).

Inspired by [AzFuncCertRenewal](https://github.com/RylandDeGregory/AzFuncCertRenewal).