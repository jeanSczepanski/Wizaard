# Shared by the dedicated assessment and rotation processes. Never enable transcription.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Protect-AssessmentDirectory {
    param([string]$Path)
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    $acl = [System.Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner([System.Security.Principal.SecurityIdentifier]::new('S-1-5-18'))
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
            [System.Security.Principal.SecurityIdentifier]::new($sid), 'FullControl',
            'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Get-AssessmentEndpoint {
    param([string]$Endpoint)
    $uri = [uri]$Endpoint
    if (-not $uri.IsAbsoluteUri -or $uri.Scheme -ne 'https' -or $uri.UserInfo -or
        $uri.AbsolutePath -ne '/' -or $uri.Query -or $uri.Fragment) {
        throw 'Only an HTTPS server origin without credentials or an API path is allowed.'
    }
    $loopback = $false
    $ip = $null
    if ([System.Net.IPAddress]::TryParse($uri.DnsSafeHost, [ref]$ip)) {
        $loopback = [System.Net.IPAddress]::IsLoopback($ip)
    } elseif ($uri.DnsSafeHost -eq 'localhost') {
        $addresses = @([System.Net.Dns]::GetHostAddresses('localhost'))
        $loopback = $addresses.Count -gt 0 -and @($addresses | Where-Object {
            -not [System.Net.IPAddress]::IsLoopback($_)
        }).Count -eq 0
        if (-not $loopback) { throw 'localhost must resolve exclusively to loopback.' }
        # Pin transport and certificate-name validation to a literal IP SAN.
        $builder = [System.UriBuilder]::new($uri)
        $builder.Host = $addresses[0].ToString()
        $uri = $builder.Uri
    }
    [pscustomobject]@{ Uri = $uri; Loopback = $loopback }
}

function Get-AssessmentAuthentication {
    param([version]$Version)
    if ($Version -ge [version]'13.2.0.193') { return 'Application' }
    if ($Version -ge [version]'13.1.2.57' -and $Version -lt [version]'13.2.0.0') { return 'Password' }
    throw 'Unsupported VBR build; requires 13.1.2.57+ within 13.1, or 13.2.0.193+.'
}

function Get-AssessmentFingerprint {
    param([string]$ConfigPath)
    # Includes bundle SHA, secret, target, mode, schedule and report destination.
    (Get-FileHash -LiteralPath $ConfigPath -Algorithm SHA256).Hash
}

function Test-AssessmentComplete {
    param([string]$Marker, [string]$Fingerprint)
    (Test-Path -LiteralPath $Marker) -and (Get-Content -LiteralPath $Marker -Raw).Trim() -eq $Fingerprint
}

function Initialize-AssessmentModules {
    param([string]$Root)
    $env:PSModulePath = "$(Join-Path $Root 'modules');$env:PSModulePath"
    $env:MAESTER_PACK_HOME = Join-Path $Root 'pack-home'
    $env:MAESTER_DISABLE_TELEMETRY = '1'
    Import-Module AWS.Tools.SecretsManager, AWS.Tools.S3 -ErrorAction Stop
    Import-Module Maester -RequiredVersion 3.0.0 -ErrorAction Stop
}

function Assert-AssessmentLoggingPolicy {
    # SDK cmdlet parameters can contain secret values. Fail closed rather than changing logging policy.
    foreach ($hive in 'HKLM:', 'HKCU:') {
        foreach ($product in 'WindowsPowerShell', 'PowerShellCore') {
            foreach ($setting in @(
                @('Transcription', 'EnableTranscripting'), @('ModuleLogging', 'EnableModuleLogging')
            )) {
                $path = "$hive\Software\Policies\Microsoft\$product\$($setting[0])"
                $policy = Get-ItemProperty -LiteralPath $path -ErrorAction SilentlyContinue
                if ($policy -and $policy.PSObject.Properties[$setting[1]] -and $policy.($setting[1]) -eq 1) {
                    throw 'Secret-bearing automation requires an approved execution context without transcription/module logging.'
                }
            }
        }
    }
}

function Get-AssessmentCredential {
    param($Config, [string]$Authentication)
    $response = Get-SECSecretValue -SecretId $Config.SecretArn -Region $Config.Region -Select '*'
    $secret = $response.SecretString | ConvertFrom-Json
    if ($secret.authentication -ne $Authentication -or -not $secret.username -or -not $secret.password) {
        throw 'Secret is unseeded or does not match the detected authentication method.'
    }
    [pscustomobject]@{
        Credential = [pscredential]::new($secret.username, (ConvertTo-SecureString $secret.password -AsPlainText -Force))
        Secret = $secret
        VersionId = $response.VersionId
    }
}

function Test-AssessmentTls {
    param($Endpoint, [bool]$AllowFallback)
    # A strict unauthenticated request first. No redirects, even for loopback.
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.UseProxy = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [timespan]::FromSeconds(15)
    $client.MaxResponseContentBufferSize = 65536
    $response = $null
    try {
        $response = $client.GetAsync("$($Endpoint.Uri.AbsoluteUri.TrimEnd('/'))/api/v1/serverTime").GetAwaiter().GetResult()
        if ([int]$response.StatusCode -ge 300 -and [int]$response.StatusCode -lt 400) {
            throw 'REST redirects are not allowed.'
        }
        return $false
    } catch {
        # Only TLS authentication failures qualify, not DNS, timeout or connection errors.
        $errorObject = $_.Exception
        $tlsFailure = $false
        while ($errorObject) {
            if ($errorObject -is [System.Security.Authentication.AuthenticationException]) { $tlsFailure = $true }
            $errorObject = $errorObject.InnerException
        }
        if ($tlsFailure -and $AllowFallback -and $Endpoint.Loopback) { return $true }
        throw 'REST transport validation failed.'
    } finally {
        if ($response) { $response.Dispose() }
        $client.Dispose()
        $handler.Dispose()
    }
}

function Assert-AssessmentArtifacts {
    param([string]$Folder, [string[]]$Secrets)
    $files = @(Get-ChildItem -LiteralPath $Folder -File | Where-Object Extension -In '.html', '.json')
    if (-not ($files.Extension -contains '.html') -or -not ($files.Extension -contains '.json')) {
        throw 'Native HTML and JSON reports were not both generated.'
    }
    foreach ($file in $files) {
        if ($file.Length -gt 64MB) { throw 'Report exceeds the bounded artifact scan size.' }
        $content = [System.IO.File]::ReadAllText($file.FullName)
        foreach ($value in $Secrets) {
            if (-not $value) { continue }
            $encoded = [System.Net.WebUtility]::HtmlEncode($value)
            $jsonEncoded = (ConvertTo-Json -InputObject $value -Compress).Trim('"')
            if ($content.Contains($value) -or $content.Contains($encoded) -or $content.Contains($jsonEncoded)) {
                throw 'Sensitive value detected; report upload blocked.'
            }
        }
    }
    $files
}

function Write-AssessmentJson {
    param([string]$Path, $Value)
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $Value | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $temp -Encoding utf8
        Move-Item -LiteralPath $temp -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }
    }
}
