param([Parameter(Mandatory)][string]$Path)
$tokens = $null
$parseErrors = $null
$null = [System.Management.Automation.Language.Parser]::ParseFile(
    [System.IO.Path]::GetFullPath($Path), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors) { $parseErrors | Format-List; exit 1 }
Write-Output 'PowerShell syntax PASS'
