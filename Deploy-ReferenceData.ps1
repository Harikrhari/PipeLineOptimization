# =============================================================================
# File    : database/scripts/powershell/Deploy-ReferenceData.ps1
# Author  : TCS CoE/Harikrishnan Rajaram
# Called by: db-cd.yml after Deploy-SchemaArtifact step
# Purpose : Execute all MERGE scripts in database/reference-data/ in order.
#           Uses Invoke-Sql.ps1. Runs on EVERY CD deploy -- idempotent.
#
# OPTIMIZATIONS vs prior version:
#   [OPT-1] Single SqlConnection opened ONCE, shared across all reference-data files
#           (eliminated N open/close cycles -- one per file in original)
#   [OPT-2] Invoke-Sql called with -Connection to reuse the shared connection
#   [OPT-3] Connection string includes Application Name tag for server-side tracing
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)] [string]$ReferenceDataPath,
    [Parameter(Mandatory=$true)] [string]$Server,
    [Parameter(Mandatory=$true)] [string]$Database,
    [Parameter(Mandatory=$true)] [string]$User,
    [Parameter(Mandatory=$true)] [string]$Password,
    [Parameter(Mandatory=$false)] [int]  $CommandTimeoutSec = 300
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$invokeSql = Join-Path $PSScriptRoot 'Invoke-Sql.ps1'
if (-not (Test-Path $invokeSql)) { throw "Invoke-Sql.ps1 not found at $invokeSql" }

$sqlFiles = Get-ChildItem -Path $ReferenceDataPath -Filter '*.sql' | Sort-Object Name
if (-not $sqlFiles) { Write-Warning "No .sql files in $ReferenceDataPath"; return }

Write-Host "Deploying $($sqlFiles.Count) reference data file(s) to $Server/$Database"

Add-Type -AssemblyName 'System.Data'

# [OPT-1] Open ONE connection, share it across all files
$connStr = "Server=$Server;Database=$Database;User Id=$User;Password=$Password;" +
           "TrustServerCertificate=True;Application Name=GLUON-RefData;"
$sharedConn = New-Object System.Data.SqlClient.SqlConnection($connStr)

try {
    $sharedConn.Open()
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    foreach ($file in $sqlFiles) {
        Write-Host " -> $($file.Name)"
        # [OPT-2] Pass shared connection -- Invoke-Sql will NOT close it
        & $invokeSql -SqlFile $file.FullName -Connection $sharedConn `
                     -CommandTimeoutSec $CommandTimeoutSec
    }

    $stopwatch.Stop()
    Write-Host "Reference data deployed in $($stopwatch.Elapsed.TotalSeconds)s"
} finally {
    if ($sharedConn.State -eq 'Open') { $sharedConn.Close() }
}

Write-Host 'Deploy-ReferenceData complete.'
