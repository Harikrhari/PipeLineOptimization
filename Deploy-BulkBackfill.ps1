# =============================================================================
# File    : database/scripts/powershell/Deploy-BulkBackfill.ps1
# Author  : TCS CoE/Harikrishnan Rajaram 
# Called by: db-backfill.yml (MANUAL TRIGGER ONLY)
# Purpose : FK-safe batched load via LoadAccountBatch SP.
#           WHILE loop + throttle delay. DryRun support. Audit via BackfillLog.
# RULE    : NEVER called automatically. NEVER in db-ci.yml or db-cd.yml.
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]  [string]$Server,
    [Parameter(Mandatory=$true)]  [string]$Database,
    [Parameter(Mandatory=$true)]  [string]$User,
    [Parameter(Mandatory=$true)]  [string]$Password,
    [Parameter(Mandatory=$false)] [int]   $BatchSize    = 10000,
    [Parameter(Mandatory=$false)] [int]   $DelaySeconds = 3,
    [Parameter(Mandatory=$false)] [switch]$DryRun       = $false
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName 'System.Data'

$connStr = "Server=$Server;Database=$Database;User Id=$User;Password=$Password;" +
           "TrustServerCertificate=True;Application Name=GLUON-Backfill;"

Write-Host "Backfill: $Server/$Database | BatchSize=$BatchSize | DryRun=$DryRun"

if ($DryRun) {
    Write-Host '=== DRY RUN -- no data changes ==='
    $conn = New-Object System.Data.SqlClient.SqlConnection($connStr)
    $conn.Open()
    $cmd             = $conn.CreateCommand()
    $cmd.CommandText = 'SELECT COUNT(*) FROM dbo.Account_Stage WHERE IsProcessed = 0'
    Write-Host "Pending Account_Stage rows: $($cmd.ExecuteScalar())"
    $conn.Close()
    return
}

$totalLoaded = 0
$batchId     = 1
$keepGoing   = $true

while ($keepGoing) {
    $conn = New-Object System.Data.SqlClient.SqlConnection($connStr)
    $conn.Open()

    $cmd                = $conn.CreateCommand()
    $cmd.CommandType    = [System.Data.CommandType]::StoredProcedure
    $cmd.CommandText    = 'dbo.LoadAccountBatch'
    $cmd.CommandTimeout = 600

    $cmd.Parameters.AddWithValue('@BatchSize', $BatchSize) | Out-Null
    $cmd.Parameters.AddWithValue('@BatchId',   $batchId)   | Out-Null
    $cmd.Parameters.AddWithValue('@DryRun',    0)           | Out-Null

    $rp           = $cmd.Parameters.Add('@RowsLoaded', [System.Data.SqlDbType]::Int)
    $rp.Direction = [System.Data.ParameterDirection]::Output

    $cmd.ExecuteNonQuery() | Out-Null
    $rows = $rp.Value
    $conn.Close()

    $totalLoaded += $rows
    Write-Host "Batch $batchId : $rows rows (total: $totalLoaded)"

    if ($rows -eq 0) {
        $keepGoing = $false
        Write-Host 'Backfill complete.'
    } else {
        $batchId++
        Start-Sleep -Seconds $DelaySeconds
    }
}

Write-Host "Total rows loaded: $totalLoaded"
