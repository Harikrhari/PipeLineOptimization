# =============================================================================
# File    : database/scripts/powershell/Detect-DbChanges.ps1
# Author  : TCS CoE/Harikrishnan Rajaram 
# Called by: db-ci.yml detect job
# Purpose : git diff gate. Writes db_changed=true|false to GITHUB_OUTPUT.
#           Safe default: true on any git error (never silently skips).
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]  [string]$BaseRef,
    [Parameter(Mandatory=$true)]  [string]$HeadRef,
    [Parameter(Mandatory=$false)] [string]$DbFolder = 'database'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Write-Host "Detect-DbChanges: BaseRef=$BaseRef HeadRef=$HeadRef DbFolder=$DbFolder"

try {
    $changedFiles = git diff --name-only $BaseRef $HeadRef 2>&1

    if ($LASTEXITCODE -ne 0) {
        Write-Warning "git diff exited $LASTEXITCODE -- defaulting db_changed=true (safe)"
        $dbChanged = 'true'
    } else {
        $norm    = $DbFolder -replace '\\','/'
        $dbFiles = $changedFiles | Where-Object { ($_ -replace '\\','/') -like "$norm/*" }
        $dbChanged = if ($dbFiles) { 'true' } else { 'false' }

        Write-Host "Changed DB files: $($dbFiles.Count)"
        $dbFiles | ForEach-Object { Write-Host " -> $_" }
    }
} catch {
    Write-Warning "Exception: $_ -- defaulting db_changed=true"
    $dbChanged = 'true'
}

Write-Host "Result: db_changed=$dbChanged"
"db_changed=$dbChanged" | Out-File -FilePath $env:GITHUB_OUTPUT -Encoding utf8 -Append
