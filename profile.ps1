if ($env:IDENTITY_ENDPOINT -or $env:MSI_ENDPOINT) {
    Disable-AzContextAutosave -Scope Process | Out-Null
    Connect-AzAccount -Identity -ErrorAction Stop | Out-Null
}
