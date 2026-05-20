# =============================================================================
# File    : database/scripts/powershell/Build-DbArtifact.ps1
# Author  : TCS CoE/Harikrishnan Rajaram
# Called by: db-ci.yml build_artifact job
# Purpose : THE ONLY PLACE Invoke-DatabaseBuild appears.
#           Phase 1: Create shadow DB + run baseline/ scripts
#           Phase 2: Invoke-DatabaseBuild (migrations only -- NOT full project)
#           Phase 3: Export validated .nupkg
#           Phase 4: Drop shadow DB (always -- even on failure)
# FORBIDDEN in CD: Invoke-DatabaseBuild must never appear in Deploy-SchemaArtifact.ps1
#
# V3.1 FIX:
#   [R6] InputFolder changed from $ProjectPath (full database/ folder) to
#        $MigrationsFolder -- passing the full project folder caused SCA to
#        see object definitions in both migrations/ and baseline/, reporting
#        "object in repo summary but not applied to shadow DB" error.
#        Invoke-DatabaseBuild must receive ONLY the migrations/ folder;
#        the baseline/ folder is applied separately as DDL in Phase 1.
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]  [string]$ProjectPath,
    [Parameter(Mandatory=$true)]  [string]$BaselineFolder,
    [Parameter(Mandatory=$true)]  [string]$MigrationsFolder,
    [Parameter(Mandatory=$true)]  [string]$PackageOut,
    [Parameter(Mandatory=$true)]  [string]$Version,
    [Parameter(Mandatory=$false)] [string]$FilterFile         = 'database/filters/gluon-main.scpf',
    [Parameter(Mandatory=$false)] [int]   $BaselineTimeoutSec = 300,
    [Parameter(Mandatory=$false)] [int]   $BuildTimeoutSec    = 900,
    [Parameter(Mandatory=$false)] [string]$DataPath           = 'C:\SQLData',
    [Parameter(Mandatory=$false)] [string]$LogPath            = 'C:\SQLLogs'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# [OPT-6] Guard
if (-not (Get-Module SqlChangeAutomation)) {
    Import-Module SqlChangeAutomation -ErrorAction Stop
}
Write-Host "SqlChangeAutomation ready: v$((Get-Module SqlChangeAutomation).Version)"

# [V3-2] Invoke-SqlCmd check
$invokeSqlCmd = Get-Command Invoke-SqlCmd -ErrorAction SilentlyContinue
if ($invokeSqlCmd) {
    Write-Host "Invoke-SqlCmd available: v$($invokeSqlCmd.Version)"
} else {
    Write-Warning "Invoke-SqlCmd NOT available -- SQLCMD mode scripts (:r, :setvar) will fail."
}

$runId    = if ($env:GITHUB_RUN_ID) { $env:GITHUB_RUN_ID } else { [guid]::NewGuid().ToString('N').Substring(0,8) }
$tempDb   = "$env:SCA_BUILD_DB-$runId"
$server   = $env:SCA_BUILD_SERVER
$user     = $env:SCA_BUILD_USER
$pass     = $env:SCA_BUILD_PASS

$masterConn = "Server=$server;Database=master;User Id=$user;Password=$pass;" +
              "TrustServerCertificate=True;Application Name=GLUON-CI-Build;" +
              "Min Pool Size=1;Max Pool Size=10;"
$shadowConn = "Server=$server;Database=$tempDb;User Id=$user;Password=$pass;" +
              "TrustServerCertificate=True;Application Name=GLUON-CI-Build;" +
              "Min Pool Size=1;Max Pool Size=10;"

Write-Host "Shadow DB : $server / $tempDb"
Write-Host "Migrations: $MigrationsFolder"   # [R6] log which folder is used

Add-Type -AssemblyName 'System.Data'

# ── PHASE 1: Create shadow DB + Baseline ──────────────────────────────────────
Write-Host '=== PHASE 1: Create Shadow DB + Baseline ==='

# [V3-1] Resolve file paths
$resolvedDataPath = $DataPath
$resolvedLogPath  = $LogPath
if (-not (Test-Path $DataPath) -or -not (Test-Path $LogPath)) {
    Write-Warning "Custom paths not found -- querying SQL Server default directory"
    $pathConn = New-Object System.Data.SqlClient.SqlConnection($masterConn)
    $pathConn.Open()
    $pathCmd = $pathConn.CreateCommand()
    $pathCmd.CommandText = "SELECT SERVERPROPERTY('InstanceDefaultDataPath') AS DataPath,
                                   SERVERPROPERTY('InstanceDefaultLogPath')  AS LogPath"
    $reader = $pathCmd.ExecuteReader()
    if ($reader.Read()) {
        if (-not (Test-Path $DataPath)) { $resolvedDataPath = $reader['DataPath'].ToString().TrimEnd('') }
        if (-not (Test-Path $LogPath))  { $resolvedLogPath  = $reader['LogPath'].ToString().TrimEnd('') }
    }
    $reader.Close(); $pathConn.Close()
    Write-Host " DataPath: $resolvedDataPath  LogPath: $resolvedLogPath"
}

# [OPT-5] Pre-sized shadow DB + BULK_LOGGED
$createSql = @"
IF DB_ID('$tempDb') IS NULL
BEGIN
    CREATE DATABASE [$tempDb]
    ON  PRIMARY (NAME='${tempDb}_Data', FILENAME='$resolvedDataPath\${tempDb}.mdf',
                 SIZE=512MB, MAXSIZE=8192MB, FILEGROWTH=256MB)
    LOG ON      (NAME='${tempDb}_Log',  FILENAME='$resolvedLogPath\${tempDb}.ldf',
                 SIZE=128MB, MAXSIZE=2048MB, FILEGROWTH=64MB);
    ALTER DATABASE [$tempDb] SET RECOVERY BULK_LOGGED;
END
"@

$mc = New-Object System.Data.SqlClient.SqlConnection($masterConn)
$mc.Open()
$cmd = $mc.CreateCommand(); $cmd.CommandText = $createSql; $cmd.CommandTimeout = 120
$cmd.ExecuteNonQuery() | Out-Null; $mc.Close()
Write-Host " Shadow DB '$tempDb' created (pre-sized, BULK_LOGGED)."

# [OPT-1/2] Single connection + command reuse for baseline
$scripts = Get-ChildItem -Path $BaselineFolder -Filter '*.sql' | Sort-Object Name
if ($scripts.Count -gt 0) {
    $sc = New-Object System.Data.SqlClient.SqlConnection($shadowConn)
    $sc.Open()
    $bc = $sc.CreateCommand(); $bc.CommandTimeout = $BaselineTimeoutSec
    foreach ($script in $scripts) {
        Write-Host " Baseline: $($script.Name)"
        $batches = (Get-Content $script.FullName -Raw) -split '(?im)^\s*GO\s*$' |
                   Where-Object { $_.Trim() }
        foreach ($b in $batches) { $bc.CommandText = $b; $bc.ExecuteNonQuery() | Out-Null }
    }
    $sc.Close()
    Write-Host ' Baseline DDL complete.'
} else {
    Write-Host ' No baseline scripts -- skipping.'
}

# ── PHASE 2+3: Invoke-DatabaseBuild + package ─────────────────────────────────
try {
    Write-Host '=== PHASE 2: Invoke-DatabaseBuild ==='

    $params = @{
        # [R6] InputFolder = $MigrationsFolder NOT $ProjectPath
        # Passing the full project folder causes SCA to see objects defined in
        # both baseline/ and migrations/, resulting in "object in repo but not
        # deployed to shadow DB" error. Invoke-DatabaseBuild must see ONLY
        # the migrations/ folder; baseline objects are already in the shadow DB.
        InputFolder               = $MigrationsFolder
        TemporaryDatabaseServer   = $server
        TemporaryDatabaseName     = $tempDb
        TemporaryDatabaseUserName = $user
        TemporaryDatabasePassword = $pass
        IncludeEqualScripts       = $true          # ensures all objects in artifact
        TransactionIsolationLevel = 'ReadUncommitted'   # [OPT-3]
        SqlCommandTimeout         = $BuildTimeoutSec    # [OPT-4]
    }

    if ($FilterFile -and (Test-Path $FilterFile)) {
        $params['Filter'] = $FilterFile
        Write-Host " Filter: $FilterFile"
    }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $build = Invoke-DatabaseBuild @params
    $stopwatch.Stop()
    Write-Host " Invoke-DatabaseBuild completed in $($stopwatch.Elapsed.TotalSeconds)s"

    if (-not $build) { throw 'Invoke-DatabaseBuild returned null. Check SCA_BUILD_SERVER TCP 1433.' }

    Write-Host '=== PHASE 3: Export .nupkg ==='
    if (-not (Test-Path $PackageOut)) { New-Item -ItemType Directory -Path $PackageOut | Out-Null }
    $pkgPath = Join-Path $PackageOut "GLUON.$Version.nupkg"
    $build | Export-DatabaseBuildArtifact -Path $pkgPath
    Write-Host " Artifact: $pkgPath"
    Write-Host " Artifact size: $([math]::Round((Get-Item $pkgPath).Length/1KB,1)) KB"

} finally {
    Write-Host '=== PHASE 4: Drop Shadow DB ==='
    try {
        $dc = New-Object System.Data.SqlClient.SqlConnection($masterConn)
        $dc.Open()
        $dd = $dc.CreateCommand()
        $dd.CommandText = @"
IF DB_ID('$tempDb') IS NOT NULL
BEGIN
    ALTER DATABASE [$tempDb] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [$tempDb];
END
"@
        $dd.CommandTimeout = 60; $dd.ExecuteNonQuery() | Out-Null; $dc.Close()
        Write-Host " Shadow DB '$tempDb' dropped."
    } catch { Write-Warning "Drop shadow DB failed: $_" }
}
Write-Host 'Build-DbArtifact complete.'
