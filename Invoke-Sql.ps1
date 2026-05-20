# =============================================================================
# File    : database/scripts/powershell/Invoke-Sql.ps1
# Author  : TCS CoE/Harikrishnan Rajaram
# Purpose : Shared SQL file executor. .NET SqlClient with connection pooling.
# Called by: Deploy-ReferenceData.ps1
#
# OPTIMIZATIONS vs prior version:
#   [OPT-1] Accept an OPEN SqlConnection as optional parameter -- callers that
#           run many files can share one connection (zero open/close overhead)
#   [OPT-2] When $Connection is passed, script does NOT close it (caller owns lifetime)
#   [OPT-3] When no $Connection passed, creates own (backward-compatible)
#   [OPT-4] SqlCommand reused per batch (single object, CommandText swapped)
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]  [string]$SqlFile,
    [Parameter(Mandatory=$false)] [string]$Server,
    [Parameter(Mandatory=$false)] [string]$Database,
    [Parameter(Mandatory=$false)] [string]$User,
    [Parameter(Mandatory=$false)] [string]$Password,
    [Parameter(Mandatory=$false)] [int]   $CommandTimeoutSec = 300,
    # [OPT-1] Caller-supplied open connection (skips open/close entirely)
    [Parameter(Mandatory=$false)] [System.Data.SqlClient.SqlConnection]$Connection = $null
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$sql     = Get-Content -Path $SqlFile -Raw -Encoding UTF8
$batches = $sql -split '(?im)^\s*GO\s*$' | Where-Object { $_.Trim() -ne '' }

Add-Type -AssemblyName 'System.Data'

# [OPT-3] Only create a new connection if caller did not provide one
$ownsConnection = $false
if (-not $Connection) {
    if (-not $Server -or -not $Database -or -not $User -or -not $Password) {
        throw 'Invoke-Sql: either -Connection or (-Server, -Database, -User, -Password) is required.'
    }
    $connStr   = "Server=$Server;Database=$Database;User Id=$User;Password=$Password;" +
                 "TrustServerCertificate=True;Application Name=GLUON-Pipeline;"
    $Connection = New-Object System.Data.SqlClient.SqlConnection($connStr)
    $ownsConnection = $true
}

try {
    if ($Connection.State -ne 'Open') { $Connection.Open() }

    # [OPT-4] Reuse one SqlCommand -- swap CommandText per batch
    $cmd             = $Connection.CreateCommand()
    $cmd.CommandTimeout = $CommandTimeoutSec

    foreach ($batch in $batches) {
        $cmd.CommandText = $batch
        $cmd.ExecuteNonQuery() | Out-Null
    }
    Write-Host " [OK] $([System.IO.Path]::GetFileName($SqlFile))"
} catch {
    Write-Error "Invoke-Sql FAILED on $SqlFile : $_"
    throw
} finally {
    # [OPT-2] Only close if we opened it
    if ($ownsConnection -and $Connection.State -eq 'Open') {
        $Connection.Close()
    }
}
