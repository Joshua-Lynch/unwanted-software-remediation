#Requires -Version 5.1
<#
    UnwantedSoftwareRemediation
    Finds and removes an unwanted program plus the persistence it uses to come back,
    then re-scans to prove the cleanup worked. Target software is described by data
    (a JSON file or parameters), never hardcoded.

    Every finder is read-only and every removal goes through Invoke-RemovalAction,
    which honors -WhatIf and records a Removed / WouldRemove / Failed result instead
    of swallowing errors.
#>

Set-StrictMode -Version Latest

# Processes that must never be stopped, however broad a pattern is.
$script:ProtectedProcessNames = @(
    'System', 'Idle', 'smss', 'csrss', 'wininit', 'winlogon', 'services', 'lsass',
    'svchost', 'explorer', 'dwm', 'powershell', 'pwsh', 'conhost', 'MsMpEng'
)

$script:RunSubKeys = @(
    'Software\Microsoft\Windows\CurrentVersion\Run',
    'Software\Microsoft\Windows\CurrentVersion\RunOnce'
)

$script:DefaultMachineRunKeyPaths = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
)

$script:UninstallSubKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall'

# Profile folders checked one level deep (the folder's direct children only).
$script:ShallowProfileFolders = @('', 'AppData\Local', 'AppData\Roaming', 'AppData\LocalLow')

# Profile folders searched recursively for installers, shortcuts and leftovers.
$script:DeepProfileFolders = @(
    'Desktop',
    'Downloads',
    'AppData\Roaming\Microsoft\Windows\Start Menu'
)

#region Targets

function Get-JsonProperty {
    <# Reads an optional property from parsed JSON without tripping strict mode. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Object,
        [Parameter(Mandatory)] [string]$Name
    )

    $property = $Object.PSObject.Properties[$Name]
    if ($property) { $property.Value }
}

function Get-RemediationTarget {
    <#
    .SYNOPSIS
        Builds a validated target definition from a JSON file or from parameters.
    .DESCRIPTION
        A target has a display name, optional exact process names, and one or more
        case-insensitive regular expressions matched against file, task, registry
        and uninstall entry names. Patterns that match an empty string (for example
        '.*') are rejected because they would match everything on the machine.
    .EXAMPLE
        Get-RemediationTarget -Path .\targets\wave-browser.json
    .EXAMPLE
        Get-RemediationTarget -Name 'Example Toolbar' -NamePatterns 'ExampleToolbar' -ProcessNames 'extoolbar'
    #>
    [CmdletBinding(DefaultParameterSetName = 'File')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'File')]
        [string]$Path,

        [Parameter(Mandatory, ParameterSetName = 'Inline')]
        [string]$Name,

        [Parameter(ParameterSetName = 'Inline')]
        [AllowEmptyCollection()]
        [string[]]$ProcessNames = @(),

        [Parameter(Mandatory, ParameterSetName = 'Inline')]
        [string[]]$NamePatterns
    )

    if ($PSCmdlet.ParameterSetName -eq 'File') {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            throw "Target file not found: $Path"
        }
        try {
            $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            throw "Target file '$Path' is not valid JSON: $($_.Exception.Message)"
        }
        $Name = [string](Get-JsonProperty -Object $raw -Name 'name')
        $ProcessNames = @(Get-JsonProperty -Object $raw -Name 'processNames' | Where-Object { $_ })
        $NamePatterns = @(Get-JsonProperty -Object $raw -Name 'namePatterns' | Where-Object { $_ })
    }

    if ([string]::IsNullOrWhiteSpace($Name)) {
        throw 'Target must have a name.'
    }
    $ProcessNames = @($ProcessNames | Where-Object { $_ })
    $NamePatterns = @($NamePatterns | Where-Object { $_ })
    if ($NamePatterns.Count -eq 0) {
        throw "Target '$Name' must have at least one name pattern."
    }

    foreach ($pattern in $NamePatterns) {
        try {
            $null = [regex]::new($pattern)
        }
        catch {
            throw "Target '$Name' has an invalid regex pattern '$pattern': $($_.Exception.Message)"
        }
        if ('' -match $pattern) {
            throw "Target '$Name' pattern '$pattern' matches an empty string, so it would match everything. Use a more specific pattern."
        }
    }

    $combined = ($NamePatterns | ForEach-Object { "(?:$_)" }) -join '|'

    [pscustomobject]@{
        Name         = $Name
        ProcessNames = [string[]]$ProcessNames
        NamePatterns = [string[]]$NamePatterns
        Regex        = [regex]::new($combined, 'IgnoreCase')
    }
}

#endregion

#region Finders (read-only)

function Find-TargetProcess {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Target)

    foreach ($process in @(Get-Process -ErrorAction SilentlyContinue)) {
        if ($script:ProtectedProcessNames -contains $process.Name) { continue }
        if ($process.Id -eq $PID) { continue }
        if (($Target.ProcessNames -contains $process.Name) -or $Target.Regex.IsMatch($process.Name)) {
            $process
        }
    }
}

function Find-TargetScheduledTask {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Target)

    foreach ($task in @(Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        if ($Target.Regex.IsMatch([string]$task.TaskName) -or $Target.Regex.IsMatch([string]$task.TaskPath)) {
            $task
        }
    }
}

function Get-RootTaskFolderName {
    <# Returns the names of Task Scheduler folders directly under the root. #>
    [CmdletBinding()]
    param()

    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    foreach ($folder in @($service.GetFolder('\').GetFolders(0))) {
        $folder.Name
    }
}

function Remove-RootTaskFolder {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [string]$FolderName)

    if ($PSCmdlet.ShouldProcess("\$FolderName", 'Delete Task Scheduler folder')) {
        $service = New-Object -ComObject Schedule.Service
        $service.Connect()
        $service.GetFolder('\').DeleteFolder($FolderName, 0)
    }
}

function Find-TargetTaskFolder {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Target)

    foreach ($folderName in @(Get-RootTaskFolderName)) {
        if ($Target.Regex.IsMatch([string]$folderName)) {
            $folderName
        }
    }
}

function Get-RunKeyPath {
    <# Machine Run keys plus the Run and RunOnce keys of every loaded user hive. #>
    [CmdletBinding()]
    param(
        [string[]]$MachineRunKeyPaths = $script:DefaultMachineRunKeyPaths,
        [string]$UserHivesRoot = 'Registry::HKEY_USERS'
    )

    foreach ($path in $MachineRunKeyPaths) { $path }

    foreach ($hive in @(Get-ChildItem -LiteralPath $UserHivesRoot -ErrorAction SilentlyContinue)) {
        foreach ($subKey in $script:RunSubKeys) {
            Join-Path $hive.PSPath $subKey
        }
    }
}

function Find-TargetRunKeyValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Target,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$RunKeyPaths
    )

    foreach ($path in $RunKeyPaths) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $key = Get-Item -LiteralPath $path
        foreach ($valueName in $key.GetValueNames()) {
            $value = [string]$key.GetValue($valueName)
            if ($Target.Regex.IsMatch($valueName) -or $Target.Regex.IsMatch($value)) {
                [pscustomobject]@{ Path = $path; Name = $valueName; Value = $value }
            }
        }
    }
}

function Find-TargetProfileItem {
    <#
    .SYNOPSIS
        Finds matching files and folders in every user profile.
    .DESCRIPTION
        Checks the direct children of the profile root and AppData folders, and searches
        Desktop, Downloads, the Start Menu and any OneDrive Desktop recursively. Results are
        de-duplicated so a matching folder is returned once, without its contents.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Target,
        [Parameter(Mandatory)] [string]$ProfileRoot
    )

    $found = New-Object System.Collections.Generic.List[string]

    foreach ($userProfile in @(Get-ChildItem -LiteralPath $ProfileRoot -Directory -Force -ErrorAction SilentlyContinue)) {
        foreach ($relative in $script:ShallowProfileFolders) {
            $folder = if ($relative) { Join-Path $userProfile.FullName $relative } else { $userProfile.FullName }
            foreach ($item in @(Get-ChildItem -LiteralPath $folder -Force -ErrorAction SilentlyContinue)) {
                if ($Target.Regex.IsMatch($item.Name)) { $found.Add($item.FullName) }
            }
        }

        $deepFolders = @($script:DeepProfileFolders | ForEach-Object { Join-Path $userProfile.FullName $_ })
        $deepFolders += @(Get-ChildItem -LiteralPath $userProfile.FullName -Directory -Filter 'OneDrive*' -Force -ErrorAction SilentlyContinue |
            ForEach-Object { Join-Path $_.FullName 'Desktop' })

        foreach ($folder in $deepFolders) {
            foreach ($item in @(Get-ChildItem -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue)) {
                if ($Target.Regex.IsMatch($item.Name)) { $found.Add($item.FullName) }
            }
        }
    }

    # Sorted order puts parents before children, so a child under a kept folder is skipped.
    $kept = New-Object System.Collections.Generic.List[string]
    foreach ($path in ($found | Sort-Object -Unique)) {
        $isChild = $false
        foreach ($parent in $kept) {
            if ($path.StartsWith($parent + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
                $isChild = $true
                break
            }
        }
        if (-not $isChild) {
            $kept.Add($path)
            $path
        }
    }
}

function Find-TargetPrefetchFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Target,
        [Parameter(Mandatory)] [string]$PrefetchPath
    )

    foreach ($file in @(Get-ChildItem -LiteralPath $PrefetchPath -File -Force -ErrorAction SilentlyContinue)) {
        if ($Target.Regex.IsMatch($file.Name)) { $file.FullName }
    }
}

function Find-TargetUninstallEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Target,
        [string]$UserHivesRoot = 'Registry::HKEY_USERS'
    )

    foreach ($hive in @(Get-ChildItem -LiteralPath $UserHivesRoot -ErrorAction SilentlyContinue)) {
        $uninstallPath = Join-Path $hive.PSPath $script:UninstallSubKey
        if (-not (Test-Path -LiteralPath $uninstallPath)) { continue }
        foreach ($entry in @(Get-ChildItem -LiteralPath $uninstallPath -ErrorAction SilentlyContinue)) {
            $displayName = [string]$entry.GetValue('DisplayName')
            if ($displayName -and $Target.Regex.IsMatch($displayName)) {
                [pscustomobject]@{ Path = $entry.PSPath; DisplayName = $displayName }
            }
        }
    }
}

#endregion

#region Actions

function ConvertTo-RemediationResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Category,
        [Parameter(Mandatory)] [string]$Item,
        [Parameter(Mandatory)] [ValidateSet('Removed', 'WouldRemove', 'Failed', 'Remaining')] [string]$Status,
        [string]$Message
    )

    [pscustomobject]@{
        Category = $Category
        Item     = $Item
        Status   = $Status
        Message  = $Message
    }
}

function Invoke-RemovalAction {
    <#
    .SYNOPSIS
        Runs one removal under ShouldProcess and reports what happened.
    .DESCRIPTION
        The action script block must use -ErrorAction Stop so failures are caught here
        and reported as Failed with the real error message.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string]$Category,
        [Parameter(Mandatory)] [string]$Item,
        [Parameter(Mandatory)] [scriptblock]$Action
    )

    if (-not $PSCmdlet.ShouldProcess($Item, "Remove $Category")) {
        return ConvertTo-RemediationResult -Category $Category -Item $Item -Status 'WouldRemove'
    }

    try {
        & $Action
        Write-Verbose "Removed $Category`: $Item"
        ConvertTo-RemediationResult -Category $Category -Item $Item -Status 'Removed'
    }
    catch {
        Write-Warning "Failed to remove $Category '$Item': $($_.Exception.Message)"
        ConvertTo-RemediationResult -Category $Category -Item $Item -Status 'Failed' -Message $_.Exception.Message
    }
}

function Get-RemainingArtifact {
    <# Re-runs every finder and reports anything still present. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Target,
        [Parameter(Mandatory)] [string]$ProfileRoot,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$RunKeyPaths,
        [Parameter(Mandatory)] [string]$UserHivesRoot,
        [switch]$SkipTaskScheduler
    )

    foreach ($process in @(Find-TargetProcess -Target $Target)) {
        ConvertTo-RemediationResult -Category 'Process' -Item "$($process.Name) ($($process.Id))" -Status 'Remaining'
    }
    if (-not $SkipTaskScheduler) {
        foreach ($task in @(Find-TargetScheduledTask -Target $Target)) {
            ConvertTo-RemediationResult -Category 'ScheduledTask' -Item "$($task.TaskPath)$($task.TaskName)" -Status 'Remaining'
        }
        foreach ($folderName in @(Find-TargetTaskFolder -Target $Target)) {
            ConvertTo-RemediationResult -Category 'TaskFolder' -Item "\$folderName" -Status 'Remaining'
        }
    }
    foreach ($runValue in @(Find-TargetRunKeyValue -Target $Target -RunKeyPaths $RunKeyPaths)) {
        ConvertTo-RemediationResult -Category 'RunKey' -Item "$($runValue.Path)\$($runValue.Name)" -Status 'Remaining'
    }
    foreach ($path in @(Find-TargetProfileItem -Target $Target -ProfileRoot $ProfileRoot)) {
        ConvertTo-RemediationResult -Category 'ProfileItem' -Item $path -Status 'Remaining'
    }
    foreach ($entry in @(Find-TargetUninstallEntry -Target $Target -UserHivesRoot $UserHivesRoot)) {
        ConvertTo-RemediationResult -Category 'UninstallEntry' -Item $entry.DisplayName -Status 'Remaining'
    }
}

function Invoke-UnwantedSoftwareRemediation {
    <#
    .SYNOPSIS
        Removes a target program and its persistence, then validates the result.
    .DESCRIPTION
        Order of work:
          1. Stop matching processes
          2. Remove matching scheduled tasks and root Task Scheduler folders
          3. Remove matching Run / RunOnce values (machine and every loaded user hive)
          4. Remove matching files and folders in every user profile
          5. Remove matching prefetch files
          6. Stop any process that respawned during cleanup
          7. Remove matching per-user uninstall entries
          8. Re-scan everything and report what remains
        With -WhatIf nothing is changed and step 8 is skipped.
    .OUTPUTS
        An object with Target, Actions, Remaining, WhatIf and Success properties.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] $Target,
        [string]$ProfileRoot = (Join-Path $env:SystemDrive 'Users'),
        [string]$PrefetchPath = (Join-Path $env:SystemRoot 'Prefetch'),
        [string[]]$MachineRunKeyPaths = $script:DefaultMachineRunKeyPaths,
        [string]$UserHivesRoot = 'Registry::HKEY_USERS',
        [switch]$SkipTaskScheduler
    )

    $runKeyPaths = @(Get-RunKeyPath -MachineRunKeyPaths $MachineRunKeyPaths -UserHivesRoot $UserHivesRoot)
    $actions = New-Object System.Collections.Generic.List[object]

    # 1. Processes
    foreach ($process in @(Find-TargetProcess -Target $Target)) {
        $processId = $process.Id
        $actions.Add((Invoke-RemovalAction -Category 'Process' -Item "$($process.Name) ($processId)" -Action {
                    Stop-Process -Id $processId -Force -ErrorAction Stop
                }))
    }

    # 2. Scheduled tasks and Task Scheduler folders
    if (-not $SkipTaskScheduler) {
        foreach ($task in @(Find-TargetScheduledTask -Target $Target)) {
            $taskName = $task.TaskName
            $taskPath = $task.TaskPath
            $actions.Add((Invoke-RemovalAction -Category 'ScheduledTask' -Item "$taskPath$taskName" -Action {
                        Unregister-ScheduledTask -TaskName $taskName -TaskPath $taskPath -Confirm:$false -ErrorAction Stop
                    }))
        }
        foreach ($folderName in @(Find-TargetTaskFolder -Target $Target)) {
            $name = $folderName
            $actions.Add((Invoke-RemovalAction -Category 'TaskFolder' -Item "\$name" -Action {
                        Remove-RootTaskFolder -FolderName $name -Confirm:$false -ErrorAction Stop
                    }))
        }
    }

    # 3. Run keys
    foreach ($runValue in @(Find-TargetRunKeyValue -Target $Target -RunKeyPaths $runKeyPaths)) {
        $keyPath = $runValue.Path
        $valueName = $runValue.Name
        $actions.Add((Invoke-RemovalAction -Category 'RunKey' -Item "$keyPath\$valueName" -Action {
                    Remove-ItemProperty -LiteralPath $keyPath -Name $valueName -Force -ErrorAction Stop
                }))
    }

    # 4. User profile files and folders
    foreach ($path in @(Find-TargetProfileItem -Target $Target -ProfileRoot $ProfileRoot)) {
        $itemPath = $path
        $actions.Add((Invoke-RemovalAction -Category 'ProfileItem' -Item $itemPath -Action {
                    Remove-Item -LiteralPath $itemPath -Recurse -Force -Confirm:$false -ErrorAction Stop
                }))
    }

    # 5. Prefetch
    foreach ($path in @(Find-TargetPrefetchFile -Target $Target -PrefetchPath $PrefetchPath)) {
        $itemPath = $path
        $actions.Add((Invoke-RemovalAction -Category 'Prefetch' -Item $itemPath -Action {
                    Remove-Item -LiteralPath $itemPath -Force -Confirm:$false -ErrorAction Stop
                }))
    }

    # 6. Anything that respawned while we worked
    foreach ($process in @(Find-TargetProcess -Target $Target)) {
        $processId = $process.Id
        $actions.Add((Invoke-RemovalAction -Category 'Process' -Item "$($process.Name) ($processId)" -Action {
                    Stop-Process -Id $processId -Force -ErrorAction Stop
                }))
    }

    # 7. Per-user uninstall entries
    foreach ($entry in @(Find-TargetUninstallEntry -Target $Target -UserHivesRoot $UserHivesRoot)) {
        $entryPath = $entry.Path
        $actions.Add((Invoke-RemovalAction -Category 'UninstallEntry' -Item $entry.DisplayName -Action {
                    Remove-Item -LiteralPath $entryPath -Recurse -Force -Confirm:$false -ErrorAction Stop
                }))
    }

    # 8. Validation
    $isWhatIf = [bool]$WhatIfPreference
    $remaining = @()
    if (-not $isWhatIf) {
        $remaining = @(Get-RemainingArtifact -Target $Target -ProfileRoot $ProfileRoot -RunKeyPaths $runKeyPaths `
                -UserHivesRoot $UserHivesRoot -SkipTaskScheduler:$SkipTaskScheduler)
    }

    [pscustomobject]@{
        Target    = $Target.Name
        Actions   = $actions.ToArray()
        Remaining = $remaining
        WhatIf    = $isWhatIf
        Success   = (-not $isWhatIf) -and ($remaining.Count -eq 0)
    }
}

#endregion

Export-ModuleMember -Function @(
    'Get-RemediationTarget',
    'Find-TargetProcess',
    'Find-TargetScheduledTask',
    'Find-TargetTaskFolder',
    'Find-TargetRunKeyValue',
    'Find-TargetProfileItem',
    'Find-TargetPrefetchFile',
    'Find-TargetUninstallEntry',
    'Get-RunKeyPath',
    'Get-RemainingArtifact',
    'Invoke-UnwantedSoftwareRemediation'
)
