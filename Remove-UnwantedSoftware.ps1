#Requires -Version 5.1
<#
.SYNOPSIS
    Removes an unwanted program and the persistence it uses to come back, then validates the cleanup.

.DESCRIPTION
    Built to be deployed by an RMM tool (ImmyBot, NinjaOne, Intune remediations and similar) running as
    SYSTEM. The target is described by a JSON file or by parameters, so one script handles any program
    your team has deemed unwanted.

    Exit codes (for the RMM to report success or failure):
      0  Clean: nothing matching the target remains (or a -WhatIf dry run finished)
      1  Cleanup ran but artifacts remain; they are listed in the output and the log
      2  The script could not run (bad target file, invalid pattern, not elevated)

.PARAMETER TargetFile
    Path to a JSON target definition. See the targets folder for examples.

.PARAMETER Name
    Display name of the target, when not using -TargetFile.

.PARAMETER ProcessNames
    Exact process names to stop (without .exe), when not using -TargetFile.

.PARAMETER NamePatterns
    Case-insensitive regular expressions matched against file, folder, task, registry and uninstall
    entry names, when not using -TargetFile.

.PARAMETER LogDirectory
    Folder for the transcript log. Defaults to %ProgramData%\UnwantedSoftwareRemediation\Logs.

.PARAMETER ProfileRoot
    Folder that holds user profiles. Defaults to C:\Users.

.EXAMPLE
    .\Remove-UnwantedSoftware.ps1 -TargetFile .\targets\wave-browser.json -WhatIf

    Dry run: lists everything that would be removed without changing anything.

.EXAMPLE
    .\Remove-UnwantedSoftware.ps1 -Name 'Example Toolbar' -ProcessNames extoolbar -NamePatterns 'ExampleToolbar','Example Toolbar'
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'File')]
param(
    [Parameter(Mandatory, ParameterSetName = 'File')]
    [string]$TargetFile,

    [Parameter(Mandatory, ParameterSetName = 'Inline')]
    [string]$Name,

    [Parameter(ParameterSetName = 'Inline')]
    [string[]]$ProcessNames = @(),

    [Parameter(Mandatory, ParameterSetName = 'Inline')]
    [string[]]$NamePatterns,

    [string]$LogDirectory = (Join-Path $env:ProgramData 'UnwantedSoftwareRemediation\Logs'),

    [string]$ProfileRoot = (Join-Path $env:SystemDrive 'Users')
)

$ErrorActionPreference = 'Stop'
$exitCode = 2
$transcriptStarted = $false

try {
    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        New-Item -ItemType Directory -Path $LogDirectory -Force -WhatIf:$false | Out-Null
    }
    $logFile = Join-Path $LogDirectory ("remediation-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
    Start-Transcript -LiteralPath $logFile -WhatIf:$false | Out-Null
    $transcriptStarted = $true

    Import-Module (Join-Path $PSScriptRoot 'src\UnwantedSoftwareRemediation.psm1') -Force

    $target = if ($PSCmdlet.ParameterSetName -eq 'File') {
        Get-RemediationTarget -Path $TargetFile
    }
    else {
        Get-RemediationTarget -Name $Name -ProcessNames $ProcessNames -NamePatterns $NamePatterns
    }

    $identity = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdmin = $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin -and -not $WhatIfPreference) {
        throw 'Run this script elevated (as Administrator or SYSTEM). Use -WhatIf for a dry run without elevation.'
    }

    Write-Output "Remediating '$($target.Name)' (patterns: $($target.NamePatterns -join ', '))"

    $result = Invoke-UnwantedSoftwareRemediation -Target $target -ProfileRoot $ProfileRoot -WhatIf:$WhatIfPreference

    $result.Actions | Format-Table Category, Status, Item, Message -AutoSize -Wrap | Out-String -Width 220 | Write-Output

    $failed = @($result.Actions | Where-Object Status -eq 'Failed')
    if ($result.WhatIf) {
        Write-Output "DRY RUN: $(@($result.Actions).Count) item(s) would be removed. Nothing was changed."
        $exitCode = 0
    }
    elseif ($result.Success) {
        Write-Output "SUCCESS: '$($target.Name)' fully removed. $(@($result.Actions).Count) item(s) removed, $($failed.Count) failure(s) recovered by later steps."
        $exitCode = 0
    }
    else {
        Write-Output "WARNING: $(@($result.Remaining).Count) artifact(s) remain after cleanup:"
        $result.Remaining | Format-Table Category, Item -AutoSize -Wrap | Out-String -Width 220 | Write-Output
        $exitCode = 1
    }
}
catch {
    Write-Output "ERROR: $($_.Exception.Message)"
    $exitCode = 2
}
finally {
    if ($transcriptStarted) {
        Stop-Transcript | Out-Null
    }
}

exit $exitCode
