#Requires -Version 5.1
<#
.SYNOPSIS
    Removes only the Microsoft Store apps explicitly selected by EnduranceIT.
.DESCRIPTION
    Removes matching APPX/MSIX packages from existing user registrations and
    removes corresponding provisioned packages for future Windows user profiles.
    This is a one-time cleanup, not a policy that blocks future reinstalls.
    Does not touch apps that were set to False in the source policy.
.PARAMETER AuditOnly
    Inventory and report matches without removing anything.
.NOTES
    Run as SYSTEM via Intune, using the 64-bit Windows PowerShell host.
    Log:    C:\ProgramData\EnduranceIT\Logs\Remove-ConsumerApps.log
    Report: C:\ProgramData\EnduranceIT\Logs\Remove-ConsumerApps.csv
    Exit 0 = targets absent after cleanup (or audit completed)
    Exit 1 = at least one target remains, or a fatal error occurred
#>
[CmdletBinding()]
param(
    [switch]$AuditOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$LogDirectory = Join-Path $env:ProgramData 'EnduranceIT\Logs'
$LogFile = Join-Path $LogDirectory 'Remove-ConsumerApps.log'
$ReportFile = Join-Path $LogDirectory 'Remove-ConsumerApps.csv'
$ExitCode = 0

function Write-Log {
    param([Parameter(Mandatory = $true)][string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), ($Message -replace '[\r\n]+', ' ')
    Write-Output $line
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
}

# Exact package family names prevent accidental removal of unrelated packages.
# The nine originally selected removals, two additional package families,
# and both Copilot application packages are explicitly targeted.
# All other originally unselected apps remain untouched.
$Targets = @(
    [pscustomobject]@{ App = 'Xbox Gaming App';             Family = 'Microsoft.GamingApp_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'Xbox Speech to Text Overlay'; Family = 'Microsoft.XboxSpeechToTextOverlay_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'Microsoft Solitaire Collection'; Family = 'Microsoft.MicrosoftSolitaireCollection_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'Xbox Identity Provider';      Family = 'Microsoft.XboxIdentityProvider_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'Feedback Hub';                Family = 'Microsoft.WindowsFeedbackHub_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'Quick Assist';                Family = 'MicrosoftCorporationII.QuickAssist_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'Microsoft News';             Family = 'Microsoft.BingNews_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'MSN Weather';                Family = 'Microsoft.BingWeather_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'Xbox TCUI';                  Family = 'Microsoft.Xbox.TCUI_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'Microsoft Copilot (consumer)'; Family = 'Microsoft.Copilot_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'Microsoft 365 Copilot';      Family = 'Microsoft.MicrosoftOfficeHub_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'Power Automate Desktop';     Family = 'Microsoft.PowerAutomateDesktop_8wekyb3d8bbwe' }
    [pscustomobject]@{ App = 'Microsoft Get Started';      Family = 'Microsoft.Getstarted_8wekyb3d8bbwe' }
)

try {
    New-Item -Path $LogDirectory -ItemType Directory -Force | Out-Null

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Administrative or SYSTEM context is required.'
    }
    if (-not [Environment]::Is64BitProcess) {
        throw 'Use the 64-bit Windows PowerShell host.'
    }

    Import-Module Appx -ErrorAction Stop
    Import-Module Dism -ErrorAction Stop

    Write-Log ('Starting cleanup. Computer={0}; AuditOnly={1}; Targets={2}' -f $env:COMPUTERNAME, $AuditOnly, $Targets.Count)

    # Read the inventories once. Both are checked again after the changes.
    $InstalledBefore = @(Get-AppxPackage -AllUsers -PackageTypeFilter Bundle,Main -ErrorAction Stop)
    $ProvisionedBefore = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop)
    $Results = New-Object System.Collections.Generic.List[object]
    $RemovalErrors = @{}

    foreach ($target in $Targets) {
        $family = $target.Family
        $packageName = $family.Substring(0, $family.LastIndexOf('_'))
        $publisherId = $family.Substring($family.LastIndexOf('_') + 1)
        $errorsForApp = New-Object System.Collections.Generic.List[string]

        $installedMatches = @(
            $InstalledBefore |
                Where-Object { $_.PackageFamilyName -ieq $family } |
                Sort-Object -Property @{ Expression = 'IsBundle'; Descending = $true }, PackageFullName -Unique
        )
        $provisionedMatches = @(
            $ProvisionedBefore |
                Where-Object {
                    $_.DisplayName -ieq $packageName -and
                    $_.PackageName -like ('*_{0}' -f $publisherId)
                } |
                Sort-Object -Property PackageName -Unique
        )

        Write-Log ('{0}: installed packages={1}; provisioned packages={2}' -f $target.App, $installedMatches.Count, $provisionedMatches.Count)

        if (-not $AuditOnly) {
            foreach ($package in $installedMatches) {
                try {
                    # A removed bundle may also remove its main package. Recheck to
                    # avoid attempting a duplicate removal from stale inventory.
                    $stillInstalled = @(
                        Get-AppxPackage -AllUsers -Name $packageName -PackageTypeFilter Bundle,Main -ErrorAction Stop |
                            Where-Object {
                                $_.PackageFamilyName -ieq $family -and
                                $_.PackageFullName -ieq $package.PackageFullName
                            }
                    )
                    if ($stillInstalled.Count -eq 0) {
                        Write-Log ('SKIPPED (already absent): {0}' -f $package.PackageFullName)
                        continue
                    }
                    if (@($stillInstalled | Where-Object { $_.NonRemovable }).Count -gt 0) {
                        throw 'Windows marks this package as non-removable; no force removal attempted.'
                    }

                    # Handles registrations for all users, not just the SYSTEM account.
                    Remove-AppxPackage -Package $package.PackageFullName -AllUsers -ErrorAction Stop
                    Write-Log ('REMOVED (existing users): {0}' -f $package.PackageFullName)
                }
                catch {
                    $message = '{0}: {1}' -f $package.PackageFullName, $_.Exception.Message
                    $errorsForApp.Add($message)
                    Write-Log ('WARNING (existing users): {0}' -f $message)
                }
            }

            foreach ($package in $provisionedMatches) {
                try {
                    # Removes the package from the default provisioned-app list.
                    Remove-AppxProvisionedPackage -Online -PackageName $package.PackageName -ErrorAction Stop | Out-Null
                    Write-Log ('REMOVED (new profiles): {0}' -f $package.PackageName)
                }
                catch {
                    $message = '{0}: {1}' -f $package.PackageName, $_.Exception.Message
                    $errorsForApp.Add($message)
                    Write-Log ('WARNING (new profiles): {0}' -f $message)
                }
            }
        }

        $RemovalErrors[$family] = @($errorsForApp.ToArray())
    }

    $InstalledAfter = @(Get-AppxPackage -AllUsers -PackageTypeFilter Bundle,Main -ErrorAction Stop)
    $ProvisionedAfter = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop)

    foreach ($target in $Targets) {
        $family = $target.Family
        $packageName = $family.Substring(0, $family.LastIndexOf('_'))
        $publisherId = $family.Substring($family.LastIndexOf('_') + 1)

        $beforeUser = @($InstalledBefore | Where-Object { $_.PackageFamilyName -ieq $family }).Count
        $beforeProv = @($ProvisionedBefore | Where-Object { $_.DisplayName -ieq $packageName -and $_.PackageName -like ('*_{0}' -f $publisherId) }).Count
        $afterUser = @($InstalledAfter | Where-Object { $_.PackageFamilyName -ieq $family }).Count
        $afterProv = @($ProvisionedAfter | Where-Object { $_.DisplayName -ieq $packageName -and $_.PackageName -like ('*_{0}' -f $publisherId) }).Count

        if ($AuditOnly) {
            if (($beforeUser + $beforeProv) -gt 0) { $status = 'Audit: present' }
            else { $status = 'Audit: absent' }
        }
        elseif (($afterUser + $afterProv) -gt 0) {
            $status = 'FAILED: target remains'
            $ExitCode = 1
        }
        elseif ($RemovalErrors[$family].Count -gt 0) {
            $status = 'Removed (warnings)'
        }
        elseif (($beforeUser + $beforeProv) -eq 0) {
            $status = 'Already absent'
        }
        else {
            $status = 'Removed'
        }

        $Results.Add([pscustomobject]@{
            Application = $target.App
            PackageFamilyName = $family
            InstalledBefore = $beforeUser
            ProvisionedBefore = $beforeProv
            InstalledAfter = $afterUser
            ProvisionedAfter = $afterProv
            RemovalWarnings = $RemovalErrors[$family].Count
            Status = $status
        })
        Write-Log ('RESULT: {0} | {1} | installed remaining={2}; provisioned remaining={3}' -f $target.App, $status, $afterUser, $afterProv)
    }

    $Results | Export-Csv -LiteralPath $ReportFile -NoTypeInformation -Encoding UTF8 -Force
    $failedCount = @($Results | Where-Object { $_.Status -like 'FAILED*' }).Count
    $presentCount = @($Results | Where-Object { ($_.InstalledAfter + $_.ProvisionedAfter) -gt 0 }).Count
    Write-Log ('Finished. AuditOnly={0}; present targets={1}; failed targets={2}; exit code={3}; report={4}' -f $AuditOnly, $presentCount, $failedCount, $ExitCode, $ReportFile)
}
catch {
    $ExitCode = 1
    $message = 'FATAL: {0}' -f $_.Exception.Message
    # If logging could not be initialized, still emit the fatal exception.
    try { Write-Log $message }
    catch { Write-Output $message }
}

exit $ExitCode
