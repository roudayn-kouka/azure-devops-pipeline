<#
================================================================================
Test-DeployedSolution.ps1  (NEW FILE)
================================================================================
.SYNOPSIS
    Post-deployment smoke test. Checks that every Workflow and every
    SdkMessageProcessingStep (plugin step) that belongs to the solution is in
    a healthy state in the target org (Activated / Enabled), and returns the
    list of components that are NOT healthy.

    This is the hook that feeds Invoke-SmartComponentRollback.ps1: the
    caller (Export-Import-Solutions-OnPrem.ps1) runs this AFTER import, and
    if FailedComponents is not empty, triggers the component-level rollback
    instead of rolling back the whole solution.

.NOTES
    This is intentionally a generic baseline check (does the platform
    consider the component "on"?). It does NOT replace real functional /
    regression tests. If you already have a test suite (e.g. Easy Repro,
    Postman collection hitting the Web API, custom smoke tests), plug its
    result into the same output shape used here:

        [PSCustomObject]@{
            FailedComponents = @(
                [PSCustomObject]@{ Type = 'Workflow'; Name = 'Workflow C' }
                [PSCustomObject]@{ Type = 'PluginAssembly'; Name = 'PluginB.dll' }
            )
        }

    Supported -Type values consumed downstream by
    Invoke-SmartComponentRollback.ps1: 'Workflow', 'PluginAssembly'.

    ASCII-only file on purpose (see Connect-OnPrem.ps1 header for why).
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] $conn,                 # live Get-CrmConnection object (target org)
    [Parameter(Mandatory = $true)] [string]$SolutionName,
    [Parameter(Mandatory = $false)] [string[]]$WorkflowNames = @(),
    [Parameter(Mandatory = $false)] [string[]]$PluginAssemblyNames = @()
)

$failed = New-Object System.Collections.Generic.List[Object]

# --------------------------------------------------------------------------
# 1) Workflows must be Activated (statecode = 1)
# --------------------------------------------------------------------------
foreach ($wfName in $WorkflowNames) {
    try {
        $rec = Get-CrmRecords -conn $conn -EntityLogicalName workflow `
            -FilterAttribute "name" -FilterOperator "eq" -FilterValue $wfName `
            -Fields statecode -WarningAction SilentlyContinue

        if (-not $rec -or $rec.CrmRecords.Count -eq 0) {
            Write-Warning "[TEST] Workflow '$wfName' not found in target after import."
            $failed.Add([PSCustomObject]@{ Type = 'Workflow'; Name = $wfName; Reason = 'NotFound' })
            continue
        }

        $stateCode = $rec.CrmRecords[0].statecode_Property.Value.Value
        if ($stateCode -ne 1) {
            Write-Warning "[TEST] Workflow '$wfName' is not Activated (statecode=$stateCode)."
            $failed.Add([PSCustomObject]@{ Type = 'Workflow'; Name = $wfName; Reason = 'NotActivated' })
        } else {
            Write-Host "[TEST OK] Workflow '$wfName' is Activated." -ForegroundColor Green
        }
    } catch {
        Write-Warning "[TEST] Error checking workflow '$wfName': $($_.Exception.Message)"
        $failed.Add([PSCustomObject]@{ Type = 'Workflow'; Name = $wfName; Reason = 'Exception' })
    }
}

# --------------------------------------------------------------------------
# 2) Plugin assemblies: every step registered under the assembly must be
#    Enabled (statecode = 0), and the assembly + its types must exist.
# --------------------------------------------------------------------------
foreach ($asmName in $PluginAssemblyNames) {
    try {
        $asm = Get-CrmRecords -conn $conn -EntityLogicalName pluginassembly `
            -FilterAttribute "name" -FilterOperator "eq" -FilterValue $asmName `
            -Fields pluginassemblyid -WarningAction SilentlyContinue

        if (-not $asm -or $asm.CrmRecords.Count -eq 0) {
            Write-Warning "[TEST] PluginAssembly '$asmName' not found in target after import."
            $failed.Add([PSCustomObject]@{ Type = 'PluginAssembly'; Name = $asmName; Reason = 'NotFound' })
            continue
        }

        $asmId = $asm.CrmRecords[0].pluginassemblyid
        $types = Get-CrmRecords -conn $conn -EntityLogicalName plugintype `
            -FilterAttribute "pluginassemblyid" -FilterOperator "eq" -FilterValue $asmId `
            -Fields plugintypeid -WarningAction SilentlyContinue

        $assemblyHealthy = $true
        foreach ($t in $types.CrmRecords) {
            $steps = Get-CrmRecords -conn $conn -EntityLogicalName sdkmessageprocessingstep `
                -FilterAttribute "plugintypeid" -FilterOperator "eq" -FilterValue $t.plugintypeid `
                -Fields statecode -WarningAction SilentlyContinue

            foreach ($s in $steps.CrmRecords) {
                $stateCode = $s.statecode_Property.Value.Value
                if ($stateCode -ne 0) {
                    $assemblyHealthy = $false
                }
            }
        }

        if (-not $assemblyHealthy) {
            Write-Warning "[TEST] PluginAssembly '$asmName' has at least one disabled step."
            $failed.Add([PSCustomObject]@{ Type = 'PluginAssembly'; Name = $asmName; Reason = 'StepDisabled' })
        } else {
            Write-Host "[TEST OK] PluginAssembly '$asmName' and its steps are healthy." -ForegroundColor Green
        }
    } catch {
        Write-Warning "[TEST] Error checking plugin assembly '$asmName': $($_.Exception.Message)"
        $failed.Add([PSCustomObject]@{ Type = 'PluginAssembly'; Name = $asmName; Reason = 'Exception' })
    }
}

return [PSCustomObject]@{
    SolutionName     = $SolutionName
    FailedComponents = $failed
    IsHealthy        = ($failed.Count -eq 0)
}
