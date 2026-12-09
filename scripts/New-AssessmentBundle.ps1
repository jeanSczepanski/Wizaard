#Requires -Version 7.4
<#
Packages an already reviewed, offline Maester project. No download or pack approval is performed here.
Prepare with Maester 3.0.0, MAESTER_PACK_HOME pointing at a dedicated directory and
Install-MtPack -Scope Project. Copy the whole pack home, not only the lock file.
#>
param(
    [Parameter(Mandatory)][string]$PreparedProject,
    [Parameter(Mandatory)][string]$PackHome,
    [Parameter(Mandatory)][string]$ModulesPath,
    [Parameter(Mandatory)][string]$PowerShellMsi,
    [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$PowerShellMsiSha256,
    [Parameter(Mandatory)][string]$Destination,
    [Parameter(Mandatory)][switch]$ReviewedAndApproved
)
$ErrorActionPreference = 'Stop'
if (-not $ReviewedAndApproved) { throw 'Explicit approval of the prepared project and its code is required.' }
if (Test-Path -LiteralPath $Destination) { throw 'Destination already exists; choose a new ZIP path.' }
if ((Get-FileHash -LiteralPath $PowerShellMsi -Algorithm SHA256).Hash -ne $PowerShellMsiSha256) {
    throw 'PowerShell MSI checksum mismatch.'
}
foreach ($name in 'maester-config.json', 'maester-packs.lock.json') {
    if (-not (Test-Path -LiteralPath (Join-Path $PreparedProject $name))) { throw "Missing prepared $name" }
}
$lock = Get-Content (Join-Path $PreparedProject 'maester-packs.lock.json') -Raw | ConvertFrom-Json
if (@($lock.Packs).Count -ne 1 -or $lock.Packs[0].Id -ne 'soulemike.veeam-backup-replication') {
    throw 'Prepare a VBR-only project; unrelated packs are not accepted.'
}
foreach ($module in @($lock.Packs[0].Modules)) {
    if ($module.Source -eq 'External') { throw 'External pack module paths are not portable; prepare a store-backed lock.' }
}
if (-not (Test-Path (Join-Path $ModulesPath 'Maester/3.0.0/Maester.psd1'))) {
    throw 'Stage Maester 3.0.0 and its full dependency closure.'
}
foreach ($module in 'AWS.Tools.Common', 'AWS.Tools.SecretsManager', 'AWS.Tools.S3') {
    if (-not (Test-Path (Join-Path $ModulesPath $module))) { throw "Missing $module" }
}
$staging = Join-Path (Split-Path ([System.IO.Path]::GetFullPath($Destination)) -Parent) "bundle-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $staging | Out-Null
try {
    foreach ($item in @(@($PreparedProject, 'project'), @($PackHome, 'pack-home'), @($ModulesPath, 'modules'))) {
        Copy-Item -LiteralPath $item[0] -Destination (Join-Path $staging $item[1]) -Recurse
    }
    Copy-Item -LiteralPath $PowerShellMsi -Destination (Join-Path $staging 'PowerShell.msi')
    New-Item -ItemType Directory -Path (Join-Path $staging 'scripts') | Out-Null
    Copy-Item -Path "$PSScriptRoot/assessment/*.ps1" -Destination (Join-Path $staging 'scripts')
    # Reject obvious credential/artifact files. The operator must additionally inspect all bundle content.
    $forbidden = @(Get-ChildItem -LiteralPath $staging -Recurse -Force -File | Where-Object {
        $_.Extension -in '.pfx', '.pem', '.key', '.dpapi' -or $_.Name -match '^(config|execution|validated|rotated)\.json$'
    })
    if ($forbidden) { throw 'Prepared project includes private-key, runtime or credential artifacts.' }
    $manifest = @(Get-ChildItem -LiteralPath $staging -Recurse -Force -File | ForEach-Object {
        @{ Path = [System.IO.Path]::GetRelativePath($staging, $_.FullName); Sha256 = (Get-FileHash $_.FullName).Hash }
    })
    $manifest | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $staging 'manifest.json') -Encoding utf8
    # ZipFile includes hidden project files, unlike Compress-Archive.
    [System.IO.Compression.ZipFile]::CreateFromDirectory($staging, [System.IO.Path]::GetFullPath($Destination))
    Get-FileHash -LiteralPath $Destination -Algorithm SHA256
} finally {
    # Only the uniquely named staging directory owned by this invocation.
    Remove-Item -LiteralPath $staging -Recurse -Force
}
