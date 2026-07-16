<#
================================================================================
Connect-OnPrem.ps1  (pipeline-ready, no hardcoded values, no prompts)
================================================================================
.SYNOPSIS
    Validates that a connection to a Dynamics CRM on-premises org succeeds,
    given fully explicit parameters. Used as a fail-fast gate in the pipeline
    before the export/import step runs.
 
.NOTES
    Each Azure DevOps PowerShell@2 task runs in its own process. This script
    does NOT hand a live connection object to a later pipeline step - it only
    proves the credentials/URL/AuthMode combination works. The export/import
    script opens its own connections independently.
 
    File deliberately contains ASCII characters only (no accents, no emoji).
    Windows PowerShell 5.1 (powershell.exe) requires a UTF-8 BOM to read
    non-ASCII text correctly, and files checked out from git frequently lose
    that BOM, which causes garbled text and "missing string terminator"
    parse errors. Sticking to ASCII sidesteps the issue entirely.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet("AD", "IFD")][string]$AuthMode,
    [Parameter(Mandatory = $true)][string]$ServerUrl,
    [Parameter(Mandatory = $true)][string]$Domain,
    [Parameter(Mandatory = $true)][string]$ServiceAccountUser,
    [Parameter(Mandatory = $true)][securestring]$ServiceAccountPassword,
    [string]$HomeRealmUrl
)
 
if ($AuthMode -eq "IFD" -and -not $HomeRealmUrl) {
    throw "AuthMode 'IFD' requires -HomeRealmUrl (ADFS federation endpoint)."
}
 
if (-not (Get-Module -ListAvailable -Name Microsoft.Xrm.Data.PowerShell)) {
    Install-Module -Name Microsoft.Xrm.Data.PowerShell -Force -Scope CurrentUser -AllowClobber
}
Import-Module Microsoft.Xrm.Data.PowerShell -ErrorAction Stop
 
$plainPassword = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto(
    [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($ServiceAccountPassword)
)
 
$connectionString = if ($AuthMode -eq "AD") {
    "AuthType=AD;Url=$ServerUrl;Domain=$Domain;Username=$ServiceAccountUser;Password=$plainPassword"
} else {
    "AuthType=IFD;Url=$ServerUrl;Domain=$Domain;Username=$ServiceAccountUser;Password=$plainPassword;HomeRealmUri=$HomeRealmUrl"
}
 
Write-Host "Connecting to on-premises server ($AuthMode): $ServerUrl ..." -ForegroundColor Cyan
[System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
 
try {
    $conn = Get-CrmConnection -ConnectionString $connectionString
 
    if (-not $conn.IsReady) {
        Write-Error "Connection established but not ready: $($conn.LastCrmError)"
        exit 1
    }
 
    Write-Host "[OK] Connection succeeded - Organization: $($conn.ConnectedOrgFriendlyName) (v$($conn.ConnectedOrgVersion))" -ForegroundColor Green
}
catch {
    Write-Error "[ERROR] Connection to $ServerUrl failed: $($_.Exception.Message)"
    exit 1
}