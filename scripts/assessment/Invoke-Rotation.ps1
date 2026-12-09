#Requires -Version 7.4
param([Parameter(Mandatory)][string]$ConfigPath)
. "$PSScriptRoot/Common.ps1"
$root = Split-Path $PSScriptRoot -Parent
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$state = $config.StatePath
Protect-AssessmentDirectory $state
$mutex = [System.Threading.Mutex]::new($false, 'Global\WizaardVbrAssessment')
$owned = $false
$client = $null
$handler = $null
$credentialData = $null
$exitCode = 0

function Save-RotationJournal {
    param($Journal, [string]$Path)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($Journal | ConvertTo-Json -Depth 10 -Compress))
    try {
        $encrypted = [System.Security.Cryptography.ProtectedData]::Protect($bytes, $null, 'LocalMachine')
        $temp = "$Path.tmp"
        [System.IO.File]::WriteAllBytes($temp, $encrypted)
        Move-Item -LiteralPath $temp -Destination $Path -Force
    } finally { [Array]::Clear($bytes, 0, $bytes.Length) }
}

function Read-RotationJournal {
    param([string]$Path)
    $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect(
        [System.IO.File]::ReadAllBytes($Path), $null, 'LocalMachine')
    try { [System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json }
    finally { [Array]::Clear($bytes, 0, $bytes.Length) }
}

function Invoke-RotationPost {
    param([string]$Path, [string]$Body, [string]$ContentType, [string]$Token, [string]$Basic)
    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post,
        "$($endpoint.Uri.AbsoluteUri.TrimEnd('/'))$Path")
    $response = $null
    try {
        $request.Headers.Add('x-api-version', $(if ($authentication -eq 'Application') { '1.3-rev3' } else { '1.3-rev2' }))
        if ($Token) { $request.Headers.Add('Authorization', "Bearer $Token") }
        if ($Basic) { $request.Headers.Add('Authorization', "Basic $Basic") }
        $request.Content = [System.Net.Http.StringContent]::new($Body, [System.Text.Encoding]::UTF8, $ContentType)
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        if (-not $response.IsSuccessStatusCode) { throw 'Rotation REST request failed.' }
        $rawResponse = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if ($Path -eq '/api/v1/security/applications/self/secrets') {
            # Save the only returned value BEFORE parsing; schema-changed replies remain recoverable.
            $journal.RawResponse = $rawResponse
            $journal.Phase = 'ResponseCaptured'
            Save-RotationJournal $journal $journalPath
        }
        $rawResponse | ConvertFrom-Json
    } finally {
        if ($response) { $response.Dispose() }
        $request.Dispose()
    }
}

function Get-RotationToken {
    param($Secret)
    if ($authentication -eq 'Application') {
        $raw = "$([uri]::EscapeDataString($Secret.username)):$([uri]::EscapeDataString($Secret.password))"
        $basic = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($raw))
        return Invoke-RotationPost '/api/oauth2/token' 'grant_type=client_credentials' 'application/x-www-form-urlencoded' '' $basic
    }
    $body = "grant_type=password&username=$([uri]::EscapeDataString($Secret.username))&password=$([uri]::EscapeDataString($Secret.password))"
    Invoke-RotationPost '/api/oauth2/token' $body 'application/x-www-form-urlencoded' '' ''
}

try {
    if ($config.RotationEnabled -ne 'true') { Write-Output 'RotationDisabled'; exit 0 }
    try { $owned = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { Write-Output 'Busy'; exit 0 }
    Assert-AssessmentLoggingPolicy
    Add-Type -AssemblyName System.Security.Cryptography.ProtectedData
    $preflight = [System.Text.Encoding]::UTF8.GetBytes('rotation-preflight')
    $protected = [System.Security.Cryptography.ProtectedData]::Protect($preflight, $null, 'LocalMachine')
    $restored = [System.Security.Cryptography.ProtectedData]::Unprotect($protected, $null, 'LocalMachine')
    if ([System.Text.Encoding]::UTF8.GetString($restored) -ne 'rotation-preflight') { throw 'DPAPI preflight failed.' }
    $journalPath = Join-Path $state 'rotation.dpapi'
    $recovering = Test-Path -LiteralPath $journalPath
    $validation = Join-Path $state 'validated.json'
    if (-not $recovering) {
        if (-not (Test-Path -LiteralPath $validation)) { Write-Output 'RotationAwaitingValidation'; exit 0 }
        $receipt = Get-Content -LiteralPath $validation -Raw | ConvertFrom-Json
        if ($receipt.Fingerprint -ne (Get-AssessmentFingerprint $ConfigPath)) {
            Write-Output 'RotationAwaitingStrictTlsAssessment'; exit 0
        }
        $approval = Join-Path $state 'rotation-approved.txt'
        if (-not (Test-AssessmentComplete $approval $receipt.Fingerprint)) {
            Write-Output 'RotationAwaitingOperatorRecoveryValidation'; exit 0
        }
    }
    Initialize-AssessmentModules $root
    $endpoint = Get-AssessmentEndpoint $config.Endpoint
    if (-not $endpoint.Loopback) { throw 'Rotation is limited to this instance.' }
    $null = Test-AssessmentTls $endpoint $false
    $binary = 'C:\Program Files\Veeam\Backup and Replication\Backup\Veeam.Backup.Service.exe'
    $authentication = Get-AssessmentAuthentication ([version](Get-Item $binary).VersionInfo.FileVersion)
    $credentialData = Get-AssessmentCredential $config $authentication
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.UseProxy = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [timespan]::FromSeconds(30)
    $client.MaxResponseContentBufferSize = 65536
    if ($recovering) {
        $journal = Read-RotationJournal $journalPath
        if ($journal.SecretArn -ne $config.SecretArn -or $journal.Authentication -ne $authentication -or
            $journal.Username -ne $credentialData.Secret.username -or $journal.Endpoint -ne $endpoint.Uri.AbsoluteUri -or
            $journal.LocalAccountName -ne $config.LocalAccountName) {
            throw 'Pending rotation belongs to another identity. Operator recovery required.'
        }
        if ($journal.Phase -eq 'RequestingApplicationSecret') {
            # Prove the old credential is still valid with a NEW token; never repeat an uncertain POST.
            $null = Get-RotationToken $journal.Secret
            Remove-Item -LiteralPath $journalPath -Force
            Write-Output 'RotationRequestNotApplied: old credential verified; retry at the next check.'
            exit 0
        }
        if ($journal.Phase -eq 'ResponseCaptured') {
            $response = $journal.RawResponse | ConvertFrom-Json
            if (-not $response.secret) { throw 'Captured response requires administrator interpretation.' }
            $journal.Secret.password = $response.secret
            $journal.RawResponse = ''
            $journal.Phase = 'Captured'
            Save-RotationJournal $journal $journalPath
        }
    } else {
        $rotatedPath = Join-Path $state 'rotated.json'
        $last = if (Test-Path -LiteralPath $rotatedPath) {
            [datetime](Get-Content -LiteralPath $rotatedPath -Raw | ConvertFrom-Json).RotatedAt
        } else { [datetime]$receipt.ValidatedAt }
        if ($last -gt [datetime]::UtcNow.AddDays(-[int]$config.RotationDays)) { Write-Output 'RotationNotDue'; exit 0 }
        $journal = [pscustomobject]@{
            SecretArn = $config.SecretArn; Authentication = $authentication
            RequestId = [guid]::NewGuid().ToString(); OldVersion = $credentialData.VersionId
            Phase = 'Prepared'; Secret = $credentialData.Secret; RawResponse = ''
            Username = $credentialData.Secret.username; Endpoint = $endpoint.Uri.AbsoluteUri
            LocalAccountName = $config.LocalAccountName
        }
        if ($authentication -eq 'Application') {
            $token = Get-RotationToken $credentialData.Secret
            $journal.Phase = 'RequestingApplicationSecret'
            Save-RotationJournal $journal $journalPath
            # Veeam generates the replacement; old secret stops working immediately.
            $response = Invoke-RotationPost '/api/v1/security/applications/self/secrets' `
                (@{ expirationTime = [datetime]::UtcNow.AddDays([int]$config.RotationDays + 7).ToString('o') } | ConvertTo-Json -Compress) `
                'application/json' $token.access_token ''
            if (-not $response.secret) { throw 'No replacement secret returned.' }
            $journal.Secret.password = $response.secret
            $journal.RawResponse = ''
            $journal.Phase = 'Captured'
            Save-RotationJournal $journal $journalPath
        } else {
            if ($credentialData.Secret.username -ne "$env:COMPUTERNAME\$($config.LocalAccountName)") {
                throw 'Password rotation requires the dedicated local Windows identity.'
            }
            # Caller chooses a value: journal it BEFORE changing Windows or Secrets Manager.
            $journal.Secret.password = Get-SECRandomPassword -PasswordLength 40 -RequireEachIncludedType `
                -Region $config.Region -Select RandomPassword
            Save-RotationJournal $journal $journalPath
        }
    }
    # Idempotent write using the same token/value after a captured-response failure.
    Write-SECSecretValue -SecretId $config.SecretArn -ClientRequestToken $journal.RequestId `
        -SecretString ($journal.Secret | ConvertTo-Json -Compress) -VersionStage AWSPENDING -Region $config.Region | Out-Null
    if ($authentication -eq 'Password') {
        $secure = ConvertTo-SecureString $journal.Secret.password -AsPlainText -Force
        try { Set-LocalUser -Name $config.LocalAccountName -Password $secure }
        finally { $secure.Dispose() }
    }
    $null = Get-RotationToken $journal.Secret
    # If a previous promote succeeded but its response was lost, avoid removing AWSCURRENT twice.
    $current = Get-SECSecretValue -SecretId $config.SecretArn -Region $config.Region -Select '*'
    if ($current.VersionId -ne $journal.RequestId) {
        if ($current.VersionId -ne $journal.OldVersion) { throw 'Concurrent external rotation detected; operator recovery required.' }
        Update-SECSecretVersionStage -SecretId $config.SecretArn -VersionStage AWSCURRENT `
            -MoveToVersionId $journal.RequestId -RemoveFromVersionId $journal.OldVersion -Region $config.Region | Out-Null
    }
    $description = Get-SECSecret -SecretId $config.SecretArn -Region $config.Region -Select '*'
    if ($description.VersionIdsToStages.ContainsKey($journal.RequestId) -and
        $description.VersionIdsToStages[$journal.RequestId] -contains 'AWSPENDING') {
        Update-SECSecretVersionStage -SecretId $config.SecretArn -VersionStage AWSPENDING `
            -RemoveFromVersionId $journal.RequestId -Region $config.Region | Out-Null
    }
    Write-AssessmentJson (Join-Path $state 'rotated.json') @{ RotatedAt = [datetime]::UtcNow.ToString('o') }
    Remove-Item -LiteralPath $journalPath -Force
    Write-Output 'RotationComplete'
} catch {
    Write-Output 'RotationError: preserve the protected journal; operator recovery may be required.'
    $exitCode = 1
} finally {
    if ($client) { $client.Dispose() }
    if ($handler) { $handler.Dispose() }
    if ($credentialData) { $credentialData.Credential.Password.Dispose(); $credentialData = $null }
    if ($owned) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
exit $exitCode
