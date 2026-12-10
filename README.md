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

The template provisions a Windows Consumption Function App with PowerShell 7.4, a storage account, and Application Insights. It assigns DNS Zone Contributor on the specified zones, Key Vault Certificates Officer on the specified vaults, and Storage Blob Data Contributor on the two private blob containers. For a vault using legacy access policies, grant the Function App identity certificate **Get** and **Import** permissions through that policy. The template's vault role assignment applies to Azure RBAC vaults.

Start with `LE_STAGE`. In staging the function imports under `staging-<certificate-name>` and writes to the `LE_STAGE/` blob prefix. Staging certificates are untrusted by browsers. After checking Application Insights, the blob manifest, and the staging certificate in the vaults, set `acmeServer` to `LE_PROD` and rerun the deployment. Production keeps its own ACME account and uses the configured Key Vault names exactly.

## What happens on a run

- The function restores its account and orders from a private `acme-state/<ACME server>/state.zip` blob. An empty installation creates a Let's Encrypt account automatically.
- A missing certificate starts a new ACME order. Renewal uses the order's renewal window. Posh-ACME writes DNS-01 challenge TXT records to the public Azure DNS zone and completes the challenge with Let's Encrypt.
- Updated ACME state is uploaded before the new certificate is distributed. Every run checks the current thumbprint in each configured vault and imports `fullchain.pfx` only when the vault is missing the certificate or has a different version. A destination failure is recorded while the run continues with the remaining destinations. Once the failure is resolved, a later run can deliver the saved certificate.
- When SMTP is configured, the function sends a notification email after each issuance or renewal with the domains, thumbprint, UTC expiry, blob path, and per-vault import status. Runs where no certificate changed do not send email.
- Adding a vault only requires updating the configuration and granting access. To change the DNS names in an existing order, give the replacement a new order name and keep the same `keyVaultCertName` if it should replace the deployed certificate.

Key Vault import creates a new certificate version. Configure each consuming service to follow the latest version if supported. Services pinned to a specific version need their reference updated separately.

## Email notifications (SMTP)

Email notifications are optional and disabled when `smtpHost` / `SMTP_HOST` is empty. To enable them, set the SMTP parameters in `infra/deployment.local.json` (or directly in the Function App settings):

| Parameter / App Setting | Description |
| --- | --- |
| `smtpHost` / `SMTP_HOST` | SMTP server hostname (e.g. `smtp.office365.com`) |
| `smtpPort` / `SMTP_PORT` | SMTP port (default `587`) |
| `smtpUseSsl` / `SMTP_USE_SSL` | Enable TLS/STARTTLS (default `true`) |
| `smtpUsername` / `SMTP_USERNAME` | Optional SMTP username (omit for unauthenticated relay) |
| `smtpPasswordSecretUri` / `SMTP_PASSWORD` | Key Vault secret URI for the SMTP password (wired as a Key Vault reference), or set `SMTP_PASSWORD` directly in App Settings |
| `notifyEmailFrom` / `NOTIFY_EMAIL_FROM` | Sender email address |
| `notifyEmailTo` / `NOTIFY_EMAIL_TO` | Comma- or semicolon-separated recipient email addresses |

If you use `smtpPasswordSecretUri`, grant the Function App's managed identity **Key Vault Secrets User** (or secret **Get** on a legacy access policy) on the vault holding that secret.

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

For nginx use `fullchain.cer` with `cert.key`. For IIS use `fullchain.pfx`. PFX files use Posh-ACME's default password, `poshacme`. Restrict access to both containers because the state archive contains the ACME account key and both containers contain TLS private keys. Blob versions and older thumbprint folders are retained. Set your storage retention policy around your rollback requirements.

Inspired by [AzFuncCertRenewal](https://github.com/RylandDeGregory/AzFuncCertRenewal).