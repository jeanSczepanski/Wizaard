# Run with Windows PowerShell as SYSTEM before manual Veeam setup.
param([Parameter(Mandatory)][string]$StatePath)
. "$PSScriptRoot/Common.ps1"
Protect-AssessmentDirectory $StatePath
$record = Join-Path $StatePath 'certificate.json'
if (Test-Path -LiteralPath $record) {
    $saved = Get-Content -LiteralPath $record -Raw | ConvertFrom-Json
    $cert = Get-Item "Cert:\LocalMachine\My\$($saved.Thumbprint)" -ErrorAction SilentlyContinue
    if (-not $cert -or $cert.NotAfter -le (Get-Date)) { throw 'Generated certificate missing or expired; operator renewal required.' }
    exit 0
}
$cert = New-SelfSignedCertificate -Type Custom -Subject 'CN=localhost' `
    -FriendlyName 'Wizaard assessment REST certificate' -CertStoreLocation 'Cert:\LocalMachine\My' `
    -KeyAlgorithm RSA -KeyLength 3072 -HashAlgorithm SHA256 -KeyExportPolicy NonExportable `
    -KeyUsage DigitalSignature,KeyEncipherment -NotAfter (Get-Date).AddYears(1) `
    -TextExtension @('2.5.29.17={text}DNS=localhost&IPAddress=127.0.0.1&IPAddress=::1',
                    '2.5.29.37={text}1.3.6.1.5.5.7.3.1')
# Only trust the certificate just generated locally; never fetch-and-trust a remote certificate.
$public = Join-Path $StatePath 'localhost.cer'
Export-Certificate -Cert $cert -FilePath $public | Out-Null
Import-Certificate -FilePath $public -CertStoreLocation 'Cert:\LocalMachine\Root' | Out-Null
Write-AssessmentJson $record @{
    Thumbprint = $cert.Thumbprint; NotAfter = $cert.NotAfter.ToUniversalTime().ToString('o')
    Binding = 'Operator must configure this certificate for the VBR REST listener after manual installation.'
}
# Do not change HTTP.sys bindings or replace an existing Veeam certificate here.
