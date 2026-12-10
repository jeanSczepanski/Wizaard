#Requires -Version 7.4
# Explicit post-install action. Does not assign a Veeam role or disable human MFA.
param([Parameter(Mandatory)][string]$ConfigPath, [switch]$PasswordNeverExpires)
. "$PSScriptRoot/Common.ps1"
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
Assert-AssessmentLoggingPolicy
Initialize-AssessmentModules (Split-Path $PSScriptRoot -Parent)
$data = $null
try {
    $data = Get-AssessmentCredential $config 'Password'
    if ($data.Secret.username -ne "$env:COMPUTERNAME\$($config.LocalAccountName)") {
        throw 'Seed the secret with the dedicated local username before account creation.'
    }
    if (Get-LocalUser -Name $config.LocalAccountName -ErrorAction SilentlyContinue) {
        throw 'Account already exists; no existing identity or password is overwritten.'
    }
    New-LocalUser -Name $config.LocalAccountName -Password $data.Credential.Password `
        -PasswordNeverExpires:$PasswordNeverExpires `
        -Description 'Dedicated Maester VBR assessment identity; configure Veeam role manually.' | Out-Null
    Write-Output 'LocalAccountCreated: assign an approved Veeam role and service-account mode manually.'
} catch {
    Write-Output 'LocalAccountSetupError: check the seeded secret and existing local account.'
    exit 1
} finally { if ($data) { $data.Credential.Password.Dispose() } }
