#Requires -Version 7.4
# Dependency-free synthetic tests. No AWS credentials, network or installed Veeam needed.
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. "$repo/scripts/assessment/Common.ps1"
$script:count = 0
function Assert-True($Condition, [string]$Name) {
    if (-not $Condition) { throw "FAIL: $Name" }
    $script:count++
    Write-Output "PASS: $Name"
}
function Assert-Throws([scriptblock]$Action, [string]$Name) {
    $threw = $false
    try { & $Action | Out-Null } catch { $threw = $true }
    Assert-True $threw $Name
}
$fixture = Join-Path $repo ".git/synthetic-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path "$fixture/scripts", "$fixture/project", "$fixture/state" -Force | Out-Null
try {
    foreach ($file in Get-ChildItem "$repo/scripts" -Filter '*.ps1' -Recurse) {
        $tokens = $null; $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
        Assert-True (@($errors).Count -eq 0) "syntax $($file.Name)"
    }
    Assert-True ((Get-AssessmentEndpoint 'https://127.0.0.1:9419').Loopback) 'IPv4 loopback'
    Assert-True ((Get-AssessmentEndpoint 'https://[::1]:443').Loopback) 'IPv6 loopback'
    Assert-True ((Get-AssessmentEndpoint 'https://localhost').Loopback) 'localhost literal pinning'
    Assert-True (-not (Get-AssessmentEndpoint 'https://vbr.example.net').Loopback) 'remote is not loopback'
    foreach ($invalid in 'http://localhost', 'https://user:pass@localhost', 'https://localhost/api', 'https://localhost/?x=1', 'https://localhost/#x') {
        Assert-Throws { Get-AssessmentEndpoint $invalid } "reject $invalid"
    }
    Assert-True ((Get-AssessmentAuthentication ([version]'13.1.2.57')) -eq 'Password') '13.1 password'
    Assert-True ((Get-AssessmentAuthentication ([version]'13.2.0.193')) -eq 'Application') '13.2 application'
    foreach ($build in '13.0.0.1', '13.1.2.56', '13.2.0.192') {
        Assert-Throws { Get-AssessmentAuthentication ([version]$build) } "unsupported $build"
    }
    Write-AssessmentJson "$fixture/config.json" @{ Mode = 'Once' }
    $fingerprint = Get-AssessmentFingerprint "$fixture/config.json"
    Assert-True (-not (Test-AssessmentComplete "$fixture/marker" $fingerprint)) 'missing marker'
    $fingerprint | Set-Content "$fixture/marker"
    Assert-True (Test-AssessmentComplete "$fixture/marker" $fingerprint) 'matching marker'
    Assert-True (-not (Test-AssessmentComplete "$fixture/marker" 'changed')) 'changed config re-arms'
    New-Item -ItemType Directory "$fixture/reports" | Out-Null
    Assert-Throws { Assert-AssessmentArtifacts "$fixture/reports" @() } 'empty assessment blocked'
    '<html>synthetic</html>' | Set-Content "$fixture/reports/result.html"
    Assert-Throws { Assert-AssessmentArtifacts "$fixture/reports" @() } 'missing JSON blocked'
    '{}' | Set-Content "$fixture/reports/result.json"
    Assert-True (@(Assert-AssessmentArtifacts "$fixture/reports" @('canary-secret')).Count -eq 2) 'both native formats'
    foreach ($secret in 'canary-secret', '<canary&secret>') {
        ([System.Net.WebUtility]::HtmlEncode($secret)) | Set-Content "$fixture/reports/result.html"
        Assert-Throws { Assert-AssessmentArtifacts "$fixture/reports" @($secret) } 'canary secret upload blocked'
    }

    # Run the actual entry script in fresh processes, replacing only environmental boundaries.
    Copy-Item "$repo/scripts/assessment/Invoke-Assessment.ps1" "$fixture/scripts/Invoke-Assessment.ps1"
    Copy-Item "$repo/scripts/assessment/Common.ps1" "$fixture/scripts/Common.ps1"
    @'
function Protect-AssessmentDirectory { param($Path) New-Item -ItemType Directory -Path $Path -Force | Out-Null }
function Assert-AssessmentLoggingPolicy { }
function Initialize-AssessmentModules { param($Root) }
function Get-Service { param($Name, $ErrorAction) if ($env:SCENARIO -ne 'not-ready') { [pscustomobject]@{ Status = 'Running' } } }
function Test-Path { param($LiteralPath) if ($LiteralPath -like '*Veeam.Backup.Service.exe') { return $true }; Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath }
function Get-Item { param($Path) [pscustomobject]@{ VersionInfo = @{ FileVersion = '13.2.0.193' } } }
function Test-AssessmentTls { param($Endpoint, $AllowFallback) if ($env:SCENARIO -eq 'tls-error') { throw 'synthetic TLS error' }; return ($env:SCENARIO -eq 'fallback') }
function Get-AssessmentCredential { param($Config, $Authentication) if ($env:SCENARIO -eq 'auth-error') { throw 'canary-secret' }; [pscustomobject]@{ Credential = [pscredential]::new('synthetic', (ConvertTo-SecureString 'canary-secret' -AsPlainText -Force)); Secret = @{ password = 'canary-secret' } } }
function Connect-Maester { param($Service, $ServiceSetting) }
function Disconnect-Maester { 'Disconnected' | Add-Content "$env:TRACE" }
function Invoke-Maester {
    param($Pack, [switch]$SkipBuiltIn, [switch]$NonInteractive, [switch]$DisableTelemetry, [switch]$SkipVersionCheck, $OutputFolder, [switch]$PassThru)
    'Assessed' | Add-Content "$env:TRACE"
    if ($env:SCENARIO -eq 'empty') { return $null }
    $html = if ($env:SCENARIO -eq 'leak') { '<html>canary-secret</html>' } else { '<html>synthetic failed control</html>' }
    $html | Set-Content "$OutputFolder/result.html"
    '{}' | Set-Content "$OutputFolder/result.json"
    [pscustomobject]@{ Tests = @(1,2); ErrorCount = $(if ($env:SCENARIO -eq 'engine-error') { 1 } else { 0 }); FailedCount = 1 }
}
function Write-S3Object { param($BucketName, $Key, $File, $Region, $ServerSideEncryption) if ($env:SCENARIO -eq 'upload-error') { throw 'synthetic S3 error' }; $Key | Add-Content "$env:TRACE" }
'@ | Add-Content "$fixture/scripts/Common.ps1"
    foreach ($scenario in 'not-ready', 'tls-error', 'auth-error', 'empty', 'engine-error', 'leak', 'upload-error', 'pending-rotation', 'fallback', 'success', 'recurring', 'config-change') {
        $state = "$fixture/state/$scenario"
        New-Item -ItemType Directory $state | Out-Null
        $config = @{ Mode = 'Once'; StatePath = $state; Endpoint = 'https://localhost'; AllowLoopbackFallback = 'true'; ReportPrefix = 'reports'; InstanceId = 'i-synthetic'; ReportBucket = 'synthetic'; Region = 'us-east-2' }
        if ($scenario -eq 'recurring') { $config.Mode = 'Recurring' }
        if ($scenario -eq 'pending-rotation') { 'synthetic pending journal' | Set-Content "$state/rotation.dpapi" }
        Write-AssessmentJson "$fixture/config.json" $config
        $env:SCENARIO = $scenario; $env:TRACE = "$state/trace"
        $output = & pwsh -NoProfile -NonInteractive -File "$fixture/scripts/Invoke-Assessment.ps1" -ConfigPath "$fixture/config.json" 2>&1 | Out-String
        $code = $LASTEXITCODE
        Assert-True (-not $output.Contains('canary-secret')) "$scenario output redacted"
        if ($scenario -in 'fallback', 'success', 'recurring', 'config-change') {
            Assert-True ($code -eq 0 -and (Test-Path -LiteralPath "$state/complete.txt")) "$scenario upload completion"
            Assert-True ((Test-Path -LiteralPath "$state/validated.json") -eq ($scenario -ne 'fallback')) "$scenario rotation TLS gate"
            if ($scenario -eq 'config-change') { $config.ReArm = 'changed'; Write-AssessmentJson "$fixture/config.json" $config }
            $null = & pwsh -NoProfile -NonInteractive -File "$fixture/scripts/Invoke-Assessment.ps1" -ConfigPath "$fixture/config.json"
            $expected = if ($scenario -in 'recurring', 'config-change') { 2 } else { 1 }
            Assert-True (@(Get-Content "$state/trace" | Where-Object { $_ -eq 'Assessed' }).Count -eq $expected) "$scenario repeat/re-arm behavior"
        } else {
            Assert-True (-not (Test-Path -LiteralPath "$state/complete.txt")) "$scenario no completion marker"
            Assert-True ($code -eq $(if ($scenario -eq 'not-ready') { 0 } else { 1 })) "$scenario exit status"
        }
        if ($scenario -in 'empty', 'engine-error', 'leak', 'upload-error', 'fallback', 'success', 'recurring', 'config-change') {
            Assert-True ((Get-Content "$state/trace") -contains 'Disconnected') "$scenario disconnect cleanup"
        }
    }
    $testMutex = [System.Threading.Mutex]::new($false, 'Global\WizaardVbrAssessment')
    $testOwned = $false
    try {
        $testOwned = $testMutex.WaitOne(0)
        Assert-True $testOwned 'synthetic concurrency lock acquired'
        $output = & pwsh -NoProfile -NonInteractive -File "$fixture/scripts/Invoke-Assessment.ps1" -ConfigPath "$fixture/config.json" | Out-String
        Assert-True ($output.Trim() -eq 'Busy' -and $LASTEXITCODE -eq 0) 'overlapping runner does not assess'
    } finally { if ($testOwned) { $testMutex.ReleaseMutex() }; $testMutex.Dispose() }
    # Exercise the rotation authentication serializer with a fake REST boundary.
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile("$repo/scripts/assessment/Invoke-Rotation.ps1", [ref]$tokens, [ref]$errors)
    $definition = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-RotationToken' }, $true)[0]
    . ([scriptblock]::Create($definition.Extent.Text))
    function Invoke-RotationPost { param($Path, $Body, $ContentType, $Token, $Basic) @{ Path = $Path; Body = $Body; Basic = $Basic } }
    $authentication = 'Application'
    $tokenRequest = Get-RotationToken @{ username = 'urn:test'; password = 'a& b' }
    Assert-True ($tokenRequest.Body -eq 'grant_type=client_credentials') 'application grant'
    Assert-True ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($tokenRequest.Basic)) -eq 'urn%3Atest:a%26%20b') 'application Basic encoding'
    $authentication = 'Password'
    $tokenRequest = Get-RotationToken @{ username = 'HOST\maester'; password = 'a& b' }
    Assert-True ($tokenRequest.Body -eq 'grant_type=password&username=HOST%5Cmaester&password=a%26%20b') 'password form encoding'
    # Capture an actual HttpResponseMessage behind a fake client; journal snapshot precedes JSON parsing.
    $definition = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-RotationPost' }, $true)[0]
    . ([scriptblock]::Create($definition.Extent.Text))
    $endpoint = Get-AssessmentEndpoint 'https://127.0.0.1'
    $authentication = 'Application'
    $journalPath = "$fixture/unused-journal"
    function Save-RotationJournal { param($Journal, $Path) $script:captured = $Journal | ConvertTo-Json -Depth 10 | ConvertFrom-Json }
    $client = [pscustomobject]@{}
    $client | Add-Member -MemberType ScriptMethod -Name SendAsync -Value {
        param($Request)
        [System.Threading.Tasks.Task]::FromResult($script:fakeResponse)
    }
    foreach ($body in '{"secret":"returned-once"}', 'malformed') {
        $journal = [pscustomobject]@{ Phase = 'RequestingApplicationSecret'; RawResponse = '' }
        $script:fakeResponse = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::OK)
        $script:fakeResponse.Content = [System.Net.Http.StringContent]::new($body)
        if ($body -eq 'malformed') {
            Assert-Throws { Invoke-RotationPost '/api/v1/security/applications/self/secrets' '{}' 'application/json' 'synthetic-token' '' } 'malformed rotation response fails'
        } else {
            $reply = Invoke-RotationPost '/api/v1/security/applications/self/secrets' '{}' 'application/json' 'synthetic-token' ''
            Assert-True ($reply.secret -eq 'returned-once') 'application secret response read'
        }
        Assert-True ($script:captured.Phase -eq 'ResponseCaptured' -and $script:captured.RawResponse -eq $body) 'raw rotation response journaled before parse'
    }
    # Package a synthetic offline project, including hidden files, without fetching dependencies.
    $prepared = "$fixture/prepared"
    $packStore = "$fixture/pack-home"
    $modules = "$fixture/modules"
    New-Item -ItemType Directory $prepared, "$packStore/store", "$modules/Maester/3.0.0", `
        "$modules/AWS.Tools.Common", "$modules/AWS.Tools.SecretsManager", "$modules/AWS.Tools.S3" | Out-Null
    '{}' | Set-Content "$prepared/maester-config.json"
    '{"Packs":[{"Id":"soulemike.veeam-backup-replication","Modules":[]}]}' | Set-Content "$prepared/maester-packs.lock.json"
    'approved' | Set-Content "$prepared/.approved"
    '@{}' | Set-Content "$modules/Maester/3.0.0/Maester.psd1"
    'synthetic MSI' | Set-Content "$fixture/PowerShell.msi"
    $msiHash = (Get-FileHash "$fixture/PowerShell.msi").Hash
    $arguments = @{ PreparedProject = $prepared; PackHome = $packStore; ModulesPath = $modules; PowerShellMsi = "$fixture/PowerShell.msi"; PowerShellMsiSha256 = $msiHash; Destination = "$fixture/bundle.zip"; ReviewedAndApproved = $true }
    $bundleHash = & "$repo/scripts/New-AssessmentBundle.ps1" @arguments
    Assert-True ($bundleHash.Hash -eq (Get-FileHash "$fixture/bundle.zip").Hash) 'bundle trusted ZIP hash'
    $zip = [System.IO.Compression.ZipFile]::OpenRead("$fixture/bundle.zip")
    try {
        Assert-True ($null -ne $zip.GetEntry('project/.approved')) 'hidden project files preserved'
        Assert-True ($null -ne $zip.GetEntry('manifest.json')) 'bundle file manifest'
        Assert-True ($null -ne $zip.GetEntry('scripts/Invoke-Rotation.ps1')) 'rotation included in approved bundle'
    } finally { $zip.Dispose() }
    Assert-Throws { & "$repo/scripts/New-AssessmentBundle.ps1" @arguments } 'bundle does not overwrite destination'
    $arguments.Destination = "$fixture/invalid.zip"
    $arguments.PowerShellMsiSha256 = ('0' * 64)
    Assert-Throws { & "$repo/scripts/New-AssessmentBundle.ps1" @arguments } 'bundle MSI checksum rejects tampering'
    Write-Output "Synthetic tests passed: $script:count. No live AWS/Veeam validation."
} finally {
    Remove-Item Env:SCENARIO, Env:TRACE -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
