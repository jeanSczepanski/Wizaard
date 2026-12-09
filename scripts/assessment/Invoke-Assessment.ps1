#Requires -Version 7.4
param([Parameter(Mandatory)][string]$ConfigPath)
. "$PSScriptRoot/Common.ps1"
$root = Split-Path $PSScriptRoot -Parent
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$state = $config.StatePath
Protect-AssessmentDirectory $state
$mutex = [System.Threading.Mutex]::new($false, 'Global\WizaardVbrAssessment')
$owned = $false
$connected = $false
$credentialData = $null
$exitCode = 0
try {
    try { $owned = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { Write-Output 'Busy'; exit 0 }
    Assert-AssessmentLoggingPolicy
    if (Test-Path -LiteralPath (Join-Path $state 'rotation.dpapi')) {
        throw 'Pending credential rotation must be recovered before assessment.'
    }
    $fingerprint = Get-AssessmentFingerprint $ConfigPath
    $marker = Join-Path $state 'complete.txt'
    if ($config.Mode -eq 'Once' -and (Test-AssessmentComplete $marker $fingerprint)) {
        Write-Output 'AlreadyComplete'; exit 0
    }
    $service = Get-Service -Name VeeamBackupRESTSvc -ErrorAction SilentlyContinue
    $binary = 'C:\Program Files\Veeam\Backup and Replication\Backup\Veeam.Backup.Service.exe'
    if (-not $service -or $service.Status -ne 'Running' -or -not (Test-Path -LiteralPath $binary)) {
        Write-Output 'NotReady: complete manual Veeam installation first.'; exit 0
    }
    $authentication = Get-AssessmentAuthentication ([version](Get-Item $binary).VersionInfo.FileVersion)
    Initialize-AssessmentModules $root
    $endpoint = Get-AssessmentEndpoint $config.Endpoint
    $fallback = Test-AssessmentTls $endpoint ($config.AllowLoopbackFallback -eq 'true')
    $credentialData = Get-AssessmentCredential $config $authentication
    $runId = "$([datetime]::UtcNow.ToString('yyyyMMddTHHmmssZ'))-$([guid]::NewGuid().ToString('N'))"
    $reports = Join-Path $state $runId
    New-Item -ItemType Directory -Path $reports | Out-Null
    Push-Location (Join-Path $root 'project')
    try {
        $setting = @{
            Server = $endpoint.Uri.AbsoluteUri.TrimEnd('/')
            AuthenticationMethod = $authentication
            Credential = $credentialData.Credential
        }
        if ($fallback) { $setting.SkipCertificateCheck = $true }
        # The pack uses a nonredirecting HTTP client; verify that in the pinned bundle before approving it.
        Connect-Maester -Service VBR.RestApi -ServiceSetting $setting *>$null
        $connected = $true
        $result = Invoke-Maester -Pack VBR -SkipBuiltIn -NonInteractive -DisableTelemetry `
            -SkipVersionCheck -OutputFolder $reports -PassThru 2>$null 3>$null 4>$null 5>$null 6>$null
        if (-not $result -or @($result.Tests).Count -eq 0 -or $result.ErrorCount -gt 0) {
            throw 'Assessment returned no tests or execution errors.'
        }
    } finally { Pop-Location }
    Write-AssessmentJson (Join-Path $reports 'execution.json') @{
        RunId = $runId; InstanceId = $config.InstanceId; Authentication = $authentication
        CertificateValidation = $(if ($fallback) { 'UNVERIFIED LOOPBACK: certificate validation bypassed' } else { 'Verified' })
        ValidationLimitation = 'Integration supported by synthetic/offline tests only; no live AWS/Veeam E2E validation.'
    }
    $files = Assert-AssessmentArtifacts $reports @($credentialData.Secret.password)
    foreach ($file in $files) {
        $key = "$($config.ReportPrefix)/$($config.InstanceId)/$runId/$($file.Name)"
        Write-S3Object -BucketName $config.ReportBucket -Key $key -File $file.FullName `
            -Region $config.Region -ServerSideEncryption AES256 | Out-Null
    }
    # Written only after all reports upload. A failed control is not an execution failure.
    $fingerprint | Set-Content -LiteralPath $marker -Encoding ascii
    if (-not $fallback) {
        Write-AssessmentJson (Join-Path $state 'validated.json') @{
            Fingerprint = $fingerprint; ValidatedAt = [datetime]::UtcNow.ToString('o')
        }
        $rotated = Join-Path $state 'rotated.json'
        if (-not (Test-Path -LiteralPath $rotated)) {
            Write-AssessmentJson $rotated @{ RotatedAt = [datetime]::UtcNow.ToString('o') }
        }
    }
    Write-Output "ReportsUploaded: $runId"
} catch {
    # Do not print exception objects: SDK/REST errors can contain secret payloads.
    Write-Output 'ExecutionError: inspect readiness, approved secret, certificate, bundle and S3 permissions.'
    $exitCode = 1
} finally {
    if ($connected) { try { Disconnect-Maester *>$null } catch { } }
    if ($credentialData) { $credentialData.Credential.Password.Dispose(); $credentialData = $null }
    if ($owned) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
exit $exitCode
