<#
================================================================================
Export-Import-Solutions-OnPrem.ps1
================================================================================
Equivalent on-premises of the "pac solution export/import" scripts used in
the cloud version. Uses Microsoft.Xrm.Data.PowerShell.
 
TWO MODES:
   -SolutionName "MySolution"        -> exports/imports ONE solution
                                         (this is the mode the pipeline uses
                                         when the client types a name).
   -ManifestPath ".\manifest.json"   -> existing batch mode, several
                                         solutions in manifest order.
Provide exactly one of the two.
 
NOTE ON ENCODING: this file is ASCII-only on purpose (no accents, no emoji).
Windows PowerShell 5.1 needs a UTF-8 BOM to read non-ASCII text correctly,
and files checked out from git often lose that BOM, causing garbled text
and "missing string terminator" parse errors at runtime.
================================================================================
#>
 
param(
    [Parameter(Mandatory = $false)] [string]$SolutionName,
    [Parameter(Mandatory = $false)] [string]$ManifestPath,
 
    [Parameter(Mandatory = $true)] [string]$BuildDirectory,
    [Parameter(Mandatory = $true)] [string]$AuthMode,
    [Parameter(Mandatory = $true)] [string]$SourceServerUrl,
    [Parameter(Mandatory = $true)] [string]$TargetServerUrl,
    [Parameter(Mandatory = $true)] [string]$Domain,
    [Parameter(Mandatory = $true)] [string]$ServiceAccountUser,
    [Parameter(Mandatory = $true)] [securestring]$ServiceAccountPassword,
 
    [ValidateSet("Managed", "Unmanaged")]
    [string]$SolutionType = "Managed",
 
    [int]$MaxWaitTimeInSeconds = 3600,

    # --------------------------------------------------------------------
    # SMART COMPONENT ROLLBACK (new, opt-in, default OFF so existing
    # pipelines that don't pass this switch keep their current behavior
    # exactly as-is).
    # --------------------------------------------------------------------
    [switch]$EnableSmartRollback,
    [string]$BackupDirectory,
    [string[]]$RollbackCheckWorkflows = @(),
    [string[]]$RollbackCheckPluginAssemblies = @()
)
 
if (-not $SolutionName -and -not $ManifestPath) {
    throw "Provide either -SolutionName (single solution) or -ManifestPath (batch mode). Neither was provided."
}
if ($SolutionName -and $ManifestPath) {
    throw "Provide -SolutionName OR -ManifestPath, not both."
}
 
Import-Module Microsoft.Xrm.Data.PowerShell -ErrorAction Stop
 
$plainPassword = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto(
    [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($ServiceAccountPassword)
)
 
function Get-OnPremConnectionString {
    param($Url)
    if ($AuthMode -eq "AD") {
        return "AuthType=AD;Url=$Url;Domain=$Domain;Username=$ServiceAccountUser;Password=$plainPassword"
    } else {
        return "AuthType=IFD;Url=$Url;Domain=$Domain;Username=$ServiceAccountUser;Password=$plainPassword"
    }
}
 
# --------------------------------------------------------------------------
# Ordered list of solutions to process
# --------------------------------------------------------------------------
if ($SolutionName) {
    $ordered = @([PSCustomObject]@{ name = $SolutionName; order = 1 })
} else {
    $manifest = Get-Content $ManifestPath | ConvertFrom-Json
    $ordered = $manifest.solutions | Sort-Object order
}
 
New-Item -ItemType Directory -Force -Path $BuildDirectory | Out-Null
 
# --------------------------------------------------------------------------
# SOURCE CONNECTION + VALIDATION (fail fast if the solution does not exist)
# --------------------------------------------------------------------------
Write-Host "=== Connecting to source on-premises ($SourceServerUrl) ===" -ForegroundColor Cyan
$sourceConn = Get-CrmConnection -ConnectionString (Get-OnPremConnectionString -Url $SourceServerUrl)
if (-not $sourceConn.IsReady) {
    throw "Could not connect to source: $($sourceConn.LastCrmError)"
}
 
foreach ($sol in $ordered) {
    $check = Get-CrmRecords `
        -conn $sourceConn `
        -EntityLogicalName solution `
        -FilterAttribute "uniquename" -FilterOperator "eq" -FilterValue $sol.name `
        -Fields uniquename `
        -WarningAction SilentlyContinue
 
    if (-not $check -or $check.CrmRecords.Count -eq 0) {
        throw "Solution '$($sol.name)' was not found in the source environment ($SourceServerUrl). Check the exact uniquename (case-sensitive, no spaces)."
    }
    Write-Host "[OK] Solution '$($sol.name)' confirmed in source." -ForegroundColor Green
}
 
# --------------------------------------------------------------------------
# EXPORT
# --------------------------------------------------------------------------
foreach ($sol in $ordered) {
    Write-Host "Exporting $($sol.name) ($SolutionType)..." -ForegroundColor Yellow
    if ($SolutionType -eq "Managed") {
        Export-CrmSolution -conn $sourceConn -SolutionName $sol.name -SolutionFilePath $BuildDirectory -SolutionZipFileName "$($sol.name).zip" -Managed
    } else {
        Export-CrmSolution -conn $sourceConn -SolutionName $sol.name -SolutionFilePath $BuildDirectory -SolutionZipFileName "$($sol.name).zip"
    }
}
 
# --------------------------------------------------------------------------
# TARGET CONNECTION + IMPORT
# --------------------------------------------------------------------------
Write-Host "`n=== Connecting to target on-premises ($TargetServerUrl) ===" -ForegroundColor Cyan
$targetConn = Get-CrmConnection -ConnectionString (Get-OnPremConnectionString -Url $TargetServerUrl)
if (-not $targetConn.IsReady) {
    throw "Could not connect to target: $($targetConn.LastCrmError)"
}

# --------------------------------------------------------------------------
# SMART ROLLBACK - STEP A: BACKUP the solution currently installed in the
# target BEFORE we overwrite it. This backup is what lets us restore a
# single failing component later instead of the whole solution.
# --------------------------------------------------------------------------
$backupZipPaths = @{}
if ($EnableSmartRollback) {
    if (-not $BackupDirectory) { $BackupDirectory = Join-Path $BuildDirectory "backup" }
    New-Item -ItemType Directory -Force -Path $BackupDirectory | Out-Null

    foreach ($sol in $ordered) {
        $existing = Get-CrmRecords -conn $targetConn -EntityLogicalName solution `
            -FilterAttribute "uniquename" -FilterOperator "eq" -FilterValue $sol.name `
            -Fields uniquename -WarningAction SilentlyContinue

        if ($existing -and $existing.CrmRecords.Count -gt 0) {
            Write-Host "Backing up currently installed '$($sol.name)' from target before deploying..." -ForegroundColor Cyan
            try {
                Export-CrmSolution -conn $targetConn -SolutionName $sol.name -SolutionFilePath $BackupDirectory -SolutionZipFileName "$($sol.name)-backup.zip" -Managed
                $backupZipPaths[$sol.name] = Join-Path $BackupDirectory "$($sol.name)-backup.zip"
                Write-Host "[OK] Backup saved: $($backupZipPaths[$sol.name])" -ForegroundColor Green
            } catch {
                Write-Warning "[ROLLBACK] Could not back up '$($sol.name)' from target ($($_.Exception.Message)). Smart rollback will not be possible for this solution if the deployment fails."
            }
        } else {
            Write-Warning "[ROLLBACK] '$($sol.name)' is not currently installed in the target - no backup baseline available (first-time deployment)."
        }
    }
}

foreach ($sol in $ordered) {
    $zipPath = Join-Path $BuildDirectory "$($sol.name).zip"
    if (-not (Test-Path $zipPath)) {
        Write-Error "[WARNING] $($sol.name).zip not found - export must have failed silently."
        exit 1
    }

    Write-Host "Importing $($sol.name)..." -ForegroundColor Yellow
    try {
        Import-CrmSolution -conn $targetConn -SolutionFilePath $zipPath -PublishChanges -MaxWaitTimeInSeconds $MaxWaitTimeInSeconds
        Write-Host "[OK] $($sol.name) imported" -ForegroundColor Green
    } catch {
        Write-Error "[ERROR] Failed on $($sol.name): $($_.Exception.Message)"
        exit 1
    }

    # ----------------------------------------------------------------------
    # SMART ROLLBACK - STEP B: post-import validation. If some components
    # are unhealthy AND we have a backup baseline, roll back ONLY those
    # components and reimport the corrected package.
    # ----------------------------------------------------------------------
    if ($EnableSmartRollback) {
        Write-Host "Running post-deployment validation for '$($sol.name)'..." -ForegroundColor Cyan
        $validation = & (Join-Path $PSScriptRoot "Test-DeployedSolution.ps1") `
            -conn $targetConn `
            -SolutionName $sol.name `
            -WorkflowNames $RollbackCheckWorkflows `
            -PluginAssemblyNames $RollbackCheckPluginAssemblies

        if (-not $validation.IsHealthy) {
            Write-Warning "[ROLLBACK] Validation found $($validation.FailedComponents.Count) unhealthy component(s) in '$($sol.name)'."

            if (-not $backupZipPaths.ContainsKey($sol.name)) {
                Write-Error "[ERROR] No backup baseline for '$($sol.name)' - cannot perform a smart rollback. Manual intervention required."
                exit 1
            }

            $correctedZipPath = Join-Path $BuildDirectory "$($sol.name)-corrected.zip"
            $rollbackWorkDir  = Join-Path $BuildDirectory "rollback_work_$($sol.name)"
            New-Item -ItemType Directory -Force -Path $rollbackWorkDir | Out-Null

            $rollbackResult = & (Join-Path $PSScriptRoot "Invoke-SmartComponentRollback.ps1") `
                -BackupZipPath $backupZipPaths[$sol.name] `
                -NewZipPath $zipPath `
                -WorkDirectory $rollbackWorkDir `
                -FailedComponents $validation.FailedComponents `
                -CorrectedZipPath $correctedZipPath

            Write-Host "Reimporting corrected solution '$($sol.name)' (failing components rolled back)..." -ForegroundColor Yellow
            try {
                Import-CrmSolution -conn $targetConn -SolutionFilePath $rollbackResult.CorrectedZipPath -PublishChanges -MaxWaitTimeInSeconds $MaxWaitTimeInSeconds
                Write-Host "[OK] Corrected '$($sol.name)' imported (rest of the solution stays on the new version)." -ForegroundColor Green
            } catch {
                Write-Error "[ERROR] Reimport of corrected solution failed for '$($sol.name)': $($_.Exception.Message)"
                exit 1
            }

            $finalCheck = & (Join-Path $PSScriptRoot "Test-DeployedSolution.ps1") `
                -conn $targetConn `
                -SolutionName $sol.name `
                -WorkflowNames $RollbackCheckWorkflows `
                -PluginAssemblyNames $RollbackCheckPluginAssemblies

            if (-not $finalCheck.IsHealthy) {
                Write-Error "[ERROR] '$($sol.name)' is still unhealthy after the smart rollback. Manual intervention required."
                exit 1
            }
            Write-Host "[OK] '$($sol.name)' is healthy after smart rollback." -ForegroundColor Green
        } else {
            Write-Host "[OK] '$($sol.name)' passed post-deployment validation, no rollback needed." -ForegroundColor Green
        }
    }
}

Write-Host "`n[OK] On-premises export/import complete." -ForegroundColor Green