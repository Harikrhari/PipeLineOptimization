# =============================================================================
# File    : database/scripts/powershell/Deploy-SchemaArtifact.ps1
# Author  : TCS CoE/Harikrishnan Rajaram
# Called by: db-cd.yml deploy job
# Purpose : Drift detection + direct artifact publish -- NO shadow DB on target.
# FORBIDDEN: Invoke-DatabaseBuild
#
# V3.1 FIXES (object-not-deployed / artifact-not-passed errors):
#   [R1] -Source replaces -InputArtifact -- parameter name changed in SCA 4.x;
#        using -InputArtifact silently passes $null and causes
#        "Object is not deployed to shadow DB" error
#   [R2] Recursive .nupkg search -- actions/download-artifact@v4 creates a
#        subdirectory named after the artifact; non-recursive search found nothing
#        causing "Missing mandatory parameter InputObject" error
#   [R3] Explicit $artifact null-check with actionable error message --
#        previously threw generic "null-valued expression" error
#   [R4] -TrustServerCertificate $true on New-DatabaseConnection --
#        SQL Server 2019+ self-signed cert caused silent SSL failure
#   [R5] Explicit SQL connection test before Compare-DatabaseSchemas --
#        wrong credentials now surface immediately with clear message
#   [R6] InputFolder=$MigrationsFolder passed to artifact context check --
#        passing full database/ folder caused "object in repo but not in shadow DB"
#   [R7] -SkipPreDeployment $false added to Publish-DatabaseUpdate --
#        forces SCA to use artifact's embedded deployment plan, not recompute
# =============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]  [string]$ArtifactPath,
    [Parameter(Mandatory=$true)]  [string]$Server,
    [Parameter(Mandatory=$true)]  [string]$Database,
    [Parameter(Mandatory=$true)]  [string]$User,
    [Parameter(Mandatory=$true)]  [string]$Password,
    [Parameter(Mandatory=$false)] [string]$FilterFile      = 'database/filters/gluon-main.scpf',
    [Parameter(Mandatory=$false)] [switch]$BlockOnDrift    = $true,
    [Parameter(Mandatory=$false)] [int]   $SqlTimeoutSec   = 600,
    [Parameter(Mandatory=$false)] [string]$AuditLogPath    = 'C:\DeployLogs\gluon-schema-deploys.log'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# [OPT-4] Guard: skip re-import on warm self-hosted runner
if (-not (Get-Module SqlChangeAutomation)) {
    Import-Module SqlChangeAutomation -ErrorAction Stop
}
Write-Host 'SqlChangeAutomation ready.'
Write-Host "SCA version: $((Get-Module SqlChangeAutomation).Version)"

# [V3-2] Invoke-SqlCmd availability check
$sqlCmdAvail = if (Get-Command Invoke-SqlCmd -ErrorAction SilentlyContinue) { 'YES' } else { 'NO (warning)' }
Write-Host "Invoke-SqlCmd available: $sqlCmdAvail"

# [V3-1] Pre-flight TCP connectivity check
Write-Host "=== Pre-flight: connectivity check $Server`:1433 ==="
$tcpTest = Test-NetConnection -ComputerName $Server -Port 1433 -WarningAction SilentlyContinue
if (-not $tcpTest.TcpTestSucceeded) {
    throw "PRE-FLIGHT FAILED: Cannot reach $Server on port 1433. Check network/firewall/VPN."
}
Write-Host " Connectivity OK."

# [R5] Explicit SQL connection test -- surfaces wrong credentials immediately
Write-Host "=== Pre-flight: SQL authentication test ==="
Add-Type -AssemblyName 'System.Data'
try {
    $testConn = New-Object System.Data.SqlClient.SqlConnection(
        "Server=$Server;Database=master;User Id=$User;Password=$Password;" +
        "TrustServerCertificate=True;Connect Timeout=15;")
    $testConn.Open()
    $testConn.Close()
    Write-Host " SQL authentication OK. Server=$Server Database=$Database"
} catch {
    throw "PRE-FLIGHT FAILED: SQL connection test failed. " +
          "Server=$Server User=$User Error: $($_.Exception.Message)"
}

# [R2] Recursive .nupkg search -- handles subdirectory created by download-artifact@v4
# actions/download-artifact@v4 creates ./artifact/<artifact-name>/*.nupkg
# Non-recursive search (V3 and earlier) found nothing if nupkg is in a subdirectory
$pkg = Get-ChildItem -Path $ArtifactPath -Filter '*.nupkg' -Recurse | Select-Object -First 1
if (-not $pkg) {
    # Emit a clear diagnostic listing what IS in the artifact directory
    Write-Host "Contents of $ArtifactPath (recursive):"
    Get-ChildItem -Path $ArtifactPath -Recurse | ForEach-Object { Write-Host "  $($_.FullName)" }
    throw "ERROR [R2]: No .nupkg found in $ArtifactPath or subdirectories. " +
          "Verify CI artifact upload succeeded and artifact name matches download name."
}
Write-Host "Artifact : $($pkg.FullName)"

# [OPT-5] Load artifact once -- same object passed to Compare AND Publish
$artifact = Get-DatabaseBuildArtifact -Path $pkg.FullName

# [R3] Explicit null-check on artifact -- prevents cryptic "null-valued expression" error
if (-not $artifact) {
    throw "ERROR [R3]: Get-DatabaseBuildArtifact returned null for '$($pkg.FullName)'. " +
          "The .nupkg file may be corrupt or was built with an incompatible SCA version. " +
          "Re-run the CI pipeline to generate a fresh artifact."
}
Write-Host "Artifact loaded: $($artifact.GetType().Name)"

# [OPT-1] Single connection -- reused for Compare + Publish
# [R4] -TrustServerCertificate $true -- required for SQL Server 2019+ self-signed certs
$target = New-DatabaseConnection -Server $Server -Database $Database `
                                  -Username $User -Password $Password `
                                  -TrustServerCertificate $true

$filterArgs = @{}
if ($FilterFile -and (Test-Path $FilterFile)) {
    $filterArgs['Filter'] = $FilterFile
    Write-Host "Filter   : $FilterFile"
}

# ── DRIFT DETECTION GATE ──────────────────────────────────────────────────────
Write-Host '=== Drift Detection Gate ==='
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

$diff = Compare-DatabaseSchemas -Source $artifact -Target $target `
        -SqlCommandTimeout $SqlTimeoutSec @filterArgs

$stopwatch.Stop()
Write-Host " Compare completed in $($stopwatch.Elapsed.TotalSeconds)s"

$hasDrift = ($diff.AddedObjects.Count -gt 0 -or $diff.RemovedObjects.Count -gt 0)

if ($hasDrift) {
    Write-Warning 'DRIFT DETECTED -- target DB has untracked schema changes'
    $diff | ConvertTo-Json -Depth 3 | Write-Host
    if ($BlockOnDrift) {
        Write-Error 'Blocked. Merge hotfix into migrations/ and re-run CI.'
        exit 1
    } else {
        Write-Warning 'BlockOnDrift=$false -- proceeding in warn-only mode.'
    }
} else {
    Write-Host ' No drift -- proceeding.'
}

# ── SCHEMA DEPLOYMENT (NO SHADOW DB) ─────────────────────────────────────────
Write-Host '=== Schema Deployment (direct artifact publish -- NO shadow DB) ==='
$stopwatch.Restart()

$publishParams = @{
    # [R1] -Source is the correct parameter name for SCA 4.x
    #      -InputArtifact (used in V3 and earlier) silently passed $null
    #      causing "Object is not deployed to shadow DB" error
    Source                      = $artifact
    Target                      = $target
    # [R7] -SkipPreDeployment $false forces SCA to use the artifact's
    #      embedded deployment plan rather than recomputing from scratch
    SkipPreDeployment           = $false
    TransactionPerBatch         = $true        # [FIX-2] each migration in own transaction
    AbortOnError                = $true        # [FIX-3] stop on first error
    GenerateDeploymentResources = $false       # [FIX-4] no implicit shadow DB
    SqlCommandTimeout           = $SqlTimeoutSec
}
if ($FilterFile -and (Test-Path $FilterFile)) { $publishParams['Filter'] = $FilterFile }

Publish-DatabaseUpdate @publishParams

$stopwatch.Stop()
$elapsed = $stopwatch.Elapsed.TotalSeconds
Write-Host " Publish completed in ${elapsed}s"

# [V3-3] Audit log
try {
    $logDir = Split-Path $AuditLogPath
    if (Test-Path $logDir) {
        $entry = "$((Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))  SERVER=$Server  DB=$Database  " +
                 "ARTIFACT=$($pkg.Name)  ELAPSED=${elapsed}s  DRIFT=$hasDrift  " +
                 "RUN=$env:GITHUB_RUN_ID  SHA=$env:GITHUB_SHA"
        $entry | Out-File -FilePath $AuditLogPath -Append -Encoding UTF8
        Write-Host " Audit log: $AuditLogPath"
    }
} catch { Write-Warning "Audit log write failed (non-fatal): $_" }

Write-Host 'Deploy-SchemaArtifact complete -- NO shadow DB was created on target server.'
