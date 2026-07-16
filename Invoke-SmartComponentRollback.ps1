<#
================================================================================
Invoke-SmartComponentRollback.ps1  (NEW FILE)
================================================================================
.SYNOPSIS
    Component-level rollback. Given:
      - the BACKUP zip (solution as it was in the target BEFORE this
        deployment, exported by Export-Import-Solutions-OnPrem.ps1),
      - the NEW zip (solution just deployed),
      - the list of components that failed validation
        (Test-DeployedSolution.ps1 output),
    this script rebuilds a CORRECTED zip where:
      - every component in -FailedComponents is put back to its BACKUP
        (old, stable) version,
      - every other component keeps the NEW version.

    It does NOT reimport anything itself - it only produces the corrected
    zip on disk. The caller re-imports it with Import-CrmSolution, exactly
    like a normal import.

.SUPPORTED COMPONENT TYPES
    'Workflow'        -> swaps the <Workflow> node in customizations.xml,
                         matched by the Name attribute.
    'PluginAssembly'  -> swaps the whole chain: the <PluginAssembly> node,
                         its <PluginType> children, and every
                         <SdkMessageProcessingStep> that references one of
                         those plugin types. Matched by assembly Name.

    Rationale: these two types cover the example in the spec (Plugin B +
    Workflow C) and are the two component types most commonly the source of
    "the new code throws, but the metadata around it is fine" failures.
    Other component types (entities, forms, views, ...) are NOT swapped
    automatically because a partial swap of those is far more likely to
    corrupt the solution than to fix it (e.g. an Entity node also carries
    every attribute/relationship change). If a failed component has a type
    other than the two above, this script throws rather than guessing -
    see the "unsupported" branch below.

.NOTES ON THE MECHANISM
    Dynamics CRM does not expose a supported "restore just this component"
    API. This script works directly on the exported solution package
    (solution.xml / customizations.xml inside the zip), which is the
    documented, if manual, structure of a solution file. ASCII-only file
    (see Connect-OnPrem.ps1 header for why).
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string]$BackupZipPath,
    [Parameter(Mandatory = $true)] [string]$NewZipPath,
    [Parameter(Mandatory = $true)] [string]$WorkDirectory,
    [Parameter(Mandatory = $true)] [array]$FailedComponents,   # objects with .Type and .Name
    [Parameter(Mandatory = $true)] [string]$CorrectedZipPath
)

Add-Type -AssemblyName System.IO.Compression.FileSystem

$backupFolder = Join-Path $WorkDirectory "backup_extracted"
$newFolder    = Join-Path $WorkDirectory "new_extracted"

foreach ($f in @($backupFolder, $newFolder)) {
    if (Test-Path $f) { Remove-Item $f -Recurse -Force }
}

Write-Host "Extracting backup zip: $BackupZipPath" -ForegroundColor Cyan
[System.IO.Compression.ZipFile]::ExtractToDirectory($BackupZipPath, $backupFolder)

Write-Host "Extracting new zip: $NewZipPath" -ForegroundColor Cyan
[System.IO.Compression.ZipFile]::ExtractToDirectory($NewZipPath, $newFolder)

$backupCustPath = Join-Path $backupFolder "customizations.xml"
$newCustPath    = Join-Path $newFolder "customizations.xml"

[xml]$backupCust = Get-Content $backupCustPath -Raw
[xml]$newCust    = Get-Content $newCustPath -Raw

$rolledBack = New-Object System.Collections.Generic.List[Object]
$skipped    = New-Object System.Collections.Generic.List[Object]

function Swap-Node {
    param(
        [xml]$TargetDoc,
        [System.Xml.XmlNode]$ParentInTarget,
        [System.Xml.XmlNode]$OldNodeInTarget,     # node currently in the NEW doc to remove (or $null)
        [System.Xml.XmlNode]$SourceNode            # node from the BACKUP doc to insert
    )
    $imported = $TargetDoc.ImportNode($SourceNode, $true)
    if ($OldNodeInTarget) {
        $ParentInTarget.ReplaceChild($imported, $OldNodeInTarget) | Out-Null
    } else {
        $ParentInTarget.AppendChild($imported) | Out-Null
    }
}

foreach ($comp in $FailedComponents) {

    switch ($comp.Type) {

        'Workflow' {
            $backupNode = $backupCust.SelectSingleNode("//Workflows/Workflow[Name='$($comp.Name)']")
            $newNode    = $newCust.SelectSingleNode("//Workflows/Workflow[Name='$($comp.Name)']")

            if (-not $backupNode) {
                Write-Warning "[ROLLBACK] No prior version of Workflow '$($comp.Name)' found in backup. Cannot roll it back - it will stay on the NEW (failing) version."
                $skipped.Add($comp)
                continue
            }

            $parent = $newCust.SelectSingleNode("//Workflows")
            if (-not $parent) {
                Write-Warning "[ROLLBACK] New solution has no <Workflows> section to attach '$($comp.Name)' to. Skipping."
                $skipped.Add($comp)
                continue
            }

            Swap-Node -TargetDoc $newCust -ParentInTarget $parent -OldNodeInTarget $newNode -SourceNode $backupNode
            Write-Host "[ROLLBACK] Workflow '$($comp.Name)' reverted to backup version." -ForegroundColor Yellow
            $rolledBack.Add($comp)
        }

        'PluginAssembly' {
            $backupAsm = $backupCust.SelectSingleNode("//PluginAssemblies/PluginAssembly[Name='$($comp.Name)']")
            $newAsm    = $newCust.SelectSingleNode("//PluginAssemblies/PluginAssembly[Name='$($comp.Name)']")

            if (-not $backupAsm) {
                Write-Warning "[ROLLBACK] No prior version of PluginAssembly '$($comp.Name)' found in backup. Cannot roll it back - it will stay on the NEW (failing) version."
                $skipped.Add($comp)
                continue
            }

            $asmParent = $newCust.SelectSingleNode("//PluginAssemblies")
            if (-not $asmParent) {
                Write-Warning "[ROLLBACK] New solution has no <PluginAssemblies> section. Skipping '$($comp.Name)'."
                $skipped.Add($comp)
                continue
            }

            # Assembly node itself (contains the binary Content in base64)
            Swap-Node -TargetDoc $newCust -ParentInTarget $asmParent -OldNodeInTarget $newAsm -SourceNode $backupAsm

            # PluginTypes that belong to this assembly (matched by Name/AssemblyName, since
            # PluginTypeId GUIDs differ between exports of the "same" logical component)
            $backupTypes = $backupCust.SelectNodes("//PluginTypes/PluginType[AssemblyName='$($comp.Name)']")
            $newTypesParent = $newCust.SelectSingleNode("//PluginTypes")

            foreach ($bt in $backupTypes) {
                $typeName = $bt.Name
                $nt = $newCust.SelectSingleNode("//PluginTypes/PluginType[AssemblyName='$($comp.Name)' and Name='$typeName']")
                if ($newTypesParent) {
                    Swap-Node -TargetDoc $newCust -ParentInTarget $newTypesParent -OldNodeInTarget $nt -SourceNode $bt
                }
            }

            # SdkMessageProcessingSteps registered against those plugin types
            $backupSteps = $backupCust.SelectNodes("//SdkMessageProcessingSteps/SdkMessageProcessingStep[PluginTypeAssemblyName='$($comp.Name)']")
            $newStepsParent = $newCust.SelectSingleNode("//SdkMessageProcessingSteps")

            foreach ($bs in $backupSteps) {
                $stepName = $bs.Name
                $ns = $newCust.SelectSingleNode("//SdkMessageProcessingSteps/SdkMessageProcessingStep[PluginTypeAssemblyName='$($comp.Name)' and Name='$stepName']")
                if ($newStepsParent) {
                    Swap-Node -TargetDoc $newCust -ParentInTarget $newStepsParent -OldNodeInTarget $ns -SourceNode $bs
                }
            }

            Write-Host "[ROLLBACK] PluginAssembly '$($comp.Name)' (+ its plugin types/steps) reverted to backup version." -ForegroundColor Yellow
            $rolledBack.Add($comp)
        }

        default {
            throw "Component type '$($comp.Type)' is not supported by the smart rollback (only 'Workflow' and 'PluginAssembly' are). Manual intervention required for '$($comp.Name)'."
        }
    }
}

if ($rolledBack.Count -eq 0) {
    throw "Smart rollback could not roll back ANY of the failing components (no backup baseline available for them). Refusing to produce a corrected zip - a full solution rollback is safer here."
}

$newCust.Save($newCustPath)

if (Test-Path $CorrectedZipPath) { Remove-Item $CorrectedZipPath -Force }
[System.IO.Compression.ZipFile]::CreateFromDirectory($newFolder, $CorrectedZipPath)

Write-Host "`n[OK] Corrected solution built: $CorrectedZipPath" -ForegroundColor Green
Write-Host "     Rolled back : $(($rolledBack | ForEach-Object { $_.Name }) -join ', ')"
if ($skipped.Count -gt 0) {
    Write-Host "     Could NOT roll back (no backup baseline): $(($skipped | ForEach-Object { $_.Name }) -join ', ')" -ForegroundColor Red
}

return [PSCustomObject]@{
    CorrectedZipPath = $CorrectedZipPath
    RolledBack       = $rolledBack
    Skipped          = $skipped
}
