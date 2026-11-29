#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $repoRoot 'src\UnwantedSoftwareRemediation.psm1') -Force

    function New-FakeFile {
        param([string]$Path)
        New-Item -ItemType File -Path $Path -Force | Out-Null
    }

    function New-FakeMachine {
        <# Builds a fake C:\Users and Prefetch folder under TestDrive with target and decoy files. #>
        $root = Join-Path $TestDrive 'machine'
        $users = Join-Path $root 'Users'
        $alice = Join-Path $users 'alice'
        $bob = Join-Path $users 'bob'

        # Target artifacts
        New-FakeFile (Join-Path $alice 'AppData\Local\WaveBrowser\Application\wavebrowser.exe')
        New-FakeFile (Join-Path $alice 'AppData\Roaming\Wavesor Software\settings.dat')
        New-FakeFile (Join-Path $alice 'Downloads\Wave Browser Setup.exe')
        New-FakeFile (Join-Path $alice 'Desktop\Wave Browser.lnk')
        New-FakeFile (Join-Path $alice 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs\WaveBrowser.lnk')
        New-FakeFile (Join-Path $bob 'OneDrive - Contoso\Desktop\Wave Browser.lnk')
        New-FakeFile (Join-Path $bob 'Wavesor Software\updater.exe')

        # Decoys that must survive
        New-FakeFile (Join-Path $alice 'Documents\wave-report.docx')
        New-FakeFile (Join-Path $alice 'AppData\Local\Google\Chrome\chrome.exe')
        New-FakeFile (Join-Path $alice 'Downloads\Microwave Manual.pdf')
        New-FakeFile (Join-Path $bob 'Desktop\Notes.txt')

        $prefetch = Join-Path $root 'Prefetch'
        New-FakeFile (Join-Path $prefetch 'WAVEBROWSER.EXE-1A2B3C4D.pf')
        New-FakeFile (Join-Path $prefetch 'CHROME.EXE-5E6F7A8B.pf')

        [pscustomobject]@{ Users = $users; Prefetch = $prefetch; Alice = $alice; Bob = $bob }
    }

    function New-FakeRegistry {
        <# Builds fake HKLM Run and HKEY_USERS hives under Pester's TestRegistry drive. #>
        $hklmRun = 'TestRegistry:\HKLM\Run'
        New-Item -Path $hklmRun -Force | Out-Null
        New-ItemProperty -Path $hklmRun -Name 'Wavesor SWUpdater' -Value 'C:\Program Files\Wavesor Software\SWUpdater.exe' | Out-Null
        New-ItemProperty -Path $hklmRun -Name 'SecurityHealth' -Value 'C:\Windows\System32\SecurityHealthSystray.exe' | Out-Null

        $hives = 'TestRegistry:\HKU'
        $userRun = "$hives\S-1-5-21-1001\Software\Microsoft\Windows\CurrentVersion\Run"
        New-Item -Path $userRun -Force | Out-Null
        New-ItemProperty -Path $userRun -Name 'Wave' -Value 'C:\Users\alice\AppData\Local\WaveBrowser\wavebrowser.exe --no-startup-window' | Out-Null
        New-ItemProperty -Path $userRun -Name 'OneDrive' -Value 'C:\Program Files\Microsoft OneDrive\OneDrive.exe /background' | Out-Null

        $uninstall = "$hives\S-1-5-21-1001\Software\Microsoft\Windows\CurrentVersion\Uninstall"
        New-Item -Path "$uninstall\WaveBrowser" -Force | Out-Null
        New-ItemProperty -Path "$uninstall\WaveBrowser" -Name 'DisplayName' -Value 'Wave Browser' | Out-Null
        New-Item -Path "$uninstall\Notepad++" -Force | Out-Null
        New-ItemProperty -Path "$uninstall\Notepad++" -Name 'DisplayName' -Value 'Notepad++ (64-bit x64)' | Out-Null

        [pscustomobject]@{ MachineRun = @($hklmRun); Hives = $hives; Uninstall = $uninstall; UserRun = $userRun }
    }

    $script:targetFile = Join-Path $repoRoot 'targets\wave-browser.json'
}

Describe 'Get-RemediationTarget' {
    It 'loads a target from JSON' {
        $target = Get-RemediationTarget -Path $script:targetFile
        $target.Name | Should -Be 'Wave Browser (Wavesor Software)'
        $target.ProcessNames | Should -Contain 'wavebrowser'
        $target.Regex.IsMatch('WaveBrowser') | Should -BeTrue
        $target.Regex.IsMatch('wave browser') | Should -BeTrue
    }

    It 'builds a target from parameters' {
        $target = Get-RemediationTarget -Name 'Example' -NamePatterns 'ExampleToolbar'
        $target.ProcessNames.Count | Should -Be 0
        $target.Regex.IsMatch('exampletoolbar.exe') | Should -BeTrue
    }

    It 'rejects a pattern that would match everything: <Pattern>' -ForEach @(
        @{ Pattern = '.*' }
        @{ Pattern = 'a*' }
        @{ Pattern = '^' }
    ) {
        { Get-RemediationTarget -Name 'Bad' -NamePatterns $Pattern } | Should -Throw '*matches an empty string*'
    }

    It 'rejects an invalid regex' {
        { Get-RemediationTarget -Name 'Bad' -NamePatterns '(unclosed' } | Should -Throw '*invalid regex*'
    }

    It 'rejects a missing target file' {
        { Get-RemediationTarget -Path (Join-Path $TestDrive 'nope.json') } | Should -Throw '*not found*'
    }

    It 'rejects a target file with no patterns' {
        $file = Join-Path $TestDrive 'empty.json'
        '{ "name": "Empty", "namePatterns": [] }' | Set-Content -LiteralPath $file
        { Get-RemediationTarget -Path $file } | Should -Throw '*at least one name pattern*'
    }
}

Describe 'Finders' {
    BeforeAll {
        $target = Get-RemediationTarget -Path $script:targetFile
    }

    Context 'Find-TargetProfileItem' {
        BeforeAll {
            $machine = New-FakeMachine
            $found = @(Find-TargetProfileItem -Target $target -ProfileRoot $machine.Users)
        }

        It 'finds AppData folders, installers, shortcuts and OneDrive Desktop shortcuts' {
            $found | Should -Contain (Join-Path $machine.Alice 'AppData\Local\WaveBrowser')
            $found | Should -Contain (Join-Path $machine.Alice 'AppData\Roaming\Wavesor Software')
            $found | Should -Contain (Join-Path $machine.Alice 'Downloads\Wave Browser Setup.exe')
            $found | Should -Contain (Join-Path $machine.Alice 'Desktop\Wave Browser.lnk')
            $found | Should -Contain (Join-Path $machine.Alice 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs\WaveBrowser.lnk')
            $found | Should -Contain (Join-Path $machine.Bob 'OneDrive - Contoso\Desktop\Wave Browser.lnk')
            $found | Should -Contain (Join-Path $machine.Bob 'Wavesor Software')
        }

        It 'returns a matching folder once, without its contents' {
            $found | Should -Not -Contain (Join-Path $machine.Alice 'AppData\Local\WaveBrowser\Application\wavebrowser.exe')
            $found.Count | Should -Be 7
        }

        It 'ignores decoys with similar names' {
            ($found -join ';') | Should -Not -Match 'Microwave|wave-report|Chrome|Notes'
        }
    }

    Context 'Find-TargetPrefetchFile' {
        It 'finds only matching prefetch files' {
            $machine = New-FakeMachine
            $found = @(Find-TargetPrefetchFile -Target $target -PrefetchPath $machine.Prefetch)
            $found.Count | Should -Be 1
            $found[0] | Should -BeLike '*WAVEBROWSER.EXE-*.pf'
        }
    }

    Context 'Registry finders' {
        BeforeAll {
            $registry = New-FakeRegistry
        }

        It 'builds Run key paths for machine keys and every user hive' {
            $paths = @(Get-RunKeyPath -MachineRunKeyPaths $registry.MachineRun -UserHivesRoot $registry.Hives)
            $paths | Should -Contain $registry.MachineRun[0]
            ($paths | Where-Object { $_ -like '*S-1-5-21-1001*\Run' }).Count | Should -Be 1
            ($paths | Where-Object { $_ -like '*S-1-5-21-1001*\RunOnce' }).Count | Should -Be 1
        }

        It 'finds Run values by name or command line and leaves others' {
            $paths = @(Get-RunKeyPath -MachineRunKeyPaths $registry.MachineRun -UserHivesRoot $registry.Hives)
            $found = @(Find-TargetRunKeyValue -Target $target -RunKeyPaths $paths)
            $found.Name | Should -Be @('Wavesor SWUpdater', 'Wave')
        }

        It 'finds per-user uninstall entries by display name' {
            $found = @(Find-TargetUninstallEntry -Target $target -UserHivesRoot $registry.Hives)
            $found.Count | Should -Be 1
            $found[0].DisplayName | Should -Be 'Wave Browser'
        }
    }

    Context 'Find-TargetProcess' {
        It 'matches by exact name or pattern and never returns protected processes' {
            Mock -ModuleName UnwantedSoftwareRemediation Get-Process {
                @(
                    [pscustomobject]@{ Name = 'wavebrowser'; Id = 101 }
                    [pscustomobject]@{ Name = 'wavebrowser_proxy'; Id = 102 }
                    [pscustomobject]@{ Name = 'explorer'; Id = 103 }
                    [pscustomobject]@{ Name = 'chrome'; Id = 104 }
                )
            }
            $explorerTarget = Get-RemediationTarget -Name 'Broad' -NamePatterns 'wave', 'explorer'
            $found = @(Find-TargetProcess -Target $explorerTarget)
            $found.Name | Should -Be @('wavebrowser', 'wavebrowser_proxy')
        }
    }

    Context 'Scheduled task finders' {
        It 'matches tasks by name or folder path' {
            Mock -ModuleName UnwantedSoftwareRemediation Get-ScheduledTask {
                @(
                    [pscustomobject]@{ TaskName = 'WaveBrowser-StartAtLogin'; TaskPath = '\' }
                    [pscustomobject]@{ TaskName = 'Updater'; TaskPath = '\Wavesor\' }
                    [pscustomobject]@{ TaskName = 'GoogleUpdateTaskMachineCore'; TaskPath = '\' }
                )
            }
            $found = @(Find-TargetScheduledTask -Target $target)
            $found.TaskName | Should -Be @('WaveBrowser-StartAtLogin', 'Updater')
        }

        It 'matches root Task Scheduler folders' {
            Mock -ModuleName UnwantedSoftwareRemediation Get-RootTaskFolderName { 'Microsoft', 'WavesorSWUpdater', 'Mozilla' }
            @(Find-TargetTaskFolder -Target $target) | Should -Be @('WavesorSWUpdater')
        }
    }
}

Describe 'Invoke-UnwantedSoftwareRemediation' {
    BeforeAll {
        $target = Get-RemediationTarget -Path $script:targetFile
        Mock -ModuleName UnwantedSoftwareRemediation Get-Process { @() }
    }

    Context 'Dry run with -WhatIf' {
        BeforeAll {
            $machine = New-FakeMachine
            $registry = New-FakeRegistry
            $result = Invoke-UnwantedSoftwareRemediation -Target $target -ProfileRoot $machine.Users `
                -PrefetchPath $machine.Prefetch -MachineRunKeyPaths $registry.MachineRun `
                -UserHivesRoot $registry.Hives -SkipTaskScheduler -WhatIf
        }

        It 'reports every item as WouldRemove' {
            $result.WhatIf | Should -BeTrue
            $result.Actions.Count | Should -Be 11
            @($result.Actions | Where-Object Status -ne 'WouldRemove').Count | Should -Be 0
        }

        It 'changes nothing on disk or in the registry' {
            Test-Path (Join-Path $machine.Alice 'Desktop\Wave Browser.lnk') | Should -BeTrue
            Test-Path (Join-Path $registry.Uninstall 'WaveBrowser') | Should -BeTrue
            (Get-Item $registry.UserRun).GetValueNames() | Should -Contain 'Wave'
        }

        It 'does not claim success' {
            $result.Success | Should -BeFalse
        }
    }

    Context 'Real run' {
        BeforeAll {
            $machine = New-FakeMachine
            $registry = New-FakeRegistry
            $result = Invoke-UnwantedSoftwareRemediation -Target $target -ProfileRoot $machine.Users `
                -PrefetchPath $machine.Prefetch -MachineRunKeyPaths $registry.MachineRun `
                -UserHivesRoot $registry.Hives -SkipTaskScheduler -Confirm:$false
        }

        It 'removes every artifact and validates clean' {
            $result.Success | Should -BeTrue
            $result.Remaining.Count | Should -Be 0
            @($result.Actions | Where-Object Status -eq 'Removed').Count | Should -Be 11
        }

        It 'keeps decoy files, Run values and uninstall entries' {
            Test-Path (Join-Path $machine.Alice 'Documents\wave-report.docx') | Should -BeTrue
            Test-Path (Join-Path $machine.Alice 'Downloads\Microwave Manual.pdf') | Should -BeTrue
            Test-Path (Join-Path $machine.Alice 'AppData\Local\Google\Chrome\chrome.exe') | Should -BeTrue
            Test-Path (Join-Path $machine.Prefetch 'CHROME.EXE-5E6F7A8B.pf') | Should -BeTrue
            (Get-Item $registry.UserRun).GetValueNames() | Should -Contain 'OneDrive'
            (Get-Item $registry.MachineRun[0]).GetValueNames() | Should -Contain 'SecurityHealth'
            Test-Path (Join-Path $registry.Uninstall 'Notepad++') | Should -BeTrue
        }
    }

    Context 'A removal fails' {
        BeforeAll {
            $machine = New-FakeMachine
            $registry = New-FakeRegistry
            $locked = Join-Path $machine.Alice 'Downloads\Wave Browser Setup.exe'
            $stream = [IO.File]::Open($locked, 'Open', 'Read', 'None')
            try {
                $result = Invoke-UnwantedSoftwareRemediation -Target $target -ProfileRoot $machine.Users `
                    -PrefetchPath $machine.Prefetch -MachineRunKeyPaths $registry.MachineRun `
                    -UserHivesRoot $registry.Hives -SkipTaskScheduler -Confirm:$false -WarningAction SilentlyContinue
            }
            finally {
                $stream.Dispose()
            }
        }

        It 'records the failure with the real error message instead of hiding it' {
            $failure = @($result.Actions | Where-Object Status -eq 'Failed')
            $failure.Count | Should -Be 1
            $failure[0].Item | Should -Be $locked
            $failure[0].Message | Should -Not -BeNullOrEmpty
        }

        It 'reports the locked file as remaining and does not claim success' {
            $result.Success | Should -BeFalse
            # ForEach-Object, because .Item on an array resolves to the array's own Item() method.
            @($result.Remaining | ForEach-Object Item) | Should -Contain $locked
        }

        It 'still removes everything else' {
            @($result.Actions | Where-Object Status -eq 'Removed').Count | Should -Be 10
        }
    }

    Context 'Scheduled tasks' {
        It 'unregisters matching tasks and reports tasks that come back' {
            Mock -ModuleName UnwantedSoftwareRemediation Get-ScheduledTask {
                @([pscustomobject]@{ TaskName = 'WaveBrowser-StartAtLogin'; TaskPath = '\' })
            }
            Mock -ModuleName UnwantedSoftwareRemediation Unregister-ScheduledTask { }
            Mock -ModuleName UnwantedSoftwareRemediation Get-RootTaskFolderName { @() }

            $empty = Join-Path $TestDrive 'empty'
            New-Item -ItemType Directory -Path $empty -Force | Out-Null
            $result = Invoke-UnwantedSoftwareRemediation -Target $target -ProfileRoot $empty -PrefetchPath $empty `
                -MachineRunKeyPaths @() -UserHivesRoot 'TestRegistry:\NoHives' -Confirm:$false

            Should -Invoke -ModuleName UnwantedSoftwareRemediation Unregister-ScheduledTask -Times 1 -Exactly -ParameterFilter {
                $TaskName -eq 'WaveBrowser-StartAtLogin' -and $TaskPath -eq '\'
            }
            # The mock still returns the task on re-scan, which simulates a task that was recreated.
            $result.Success | Should -BeFalse
            @($result.Remaining | ForEach-Object Category) | Should -Contain 'ScheduledTask'
        }
    }
}

Describe 'Remove-UnwantedSoftware.ps1' {
    BeforeAll {
        $script:entry = Join-Path (Split-Path -Parent $PSScriptRoot) 'Remove-UnwantedSoftware.ps1'
        $script:logs = Join-Path $TestDrive 'logs'
    }

    It 'exits 2 for a pattern that would match everything' {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:entry -Name 'Bad' -NamePatterns '.*' -LogDirectory $script:logs -WhatIf | Out-Null
        $LASTEXITCODE | Should -Be 2
    }

    It 'exits 2 for a missing target file' {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:entry -TargetFile 'C:\does-not-exist.json' -LogDirectory $script:logs -WhatIf | Out-Null
        $LASTEXITCODE | Should -Be 2
    }

    It 'exits 0 for a dry run and writes a log file' {
        $profileRoot = Join-Path $TestDrive 'machine-dryrun'
        New-Item -ItemType File -Path (Join-Path $profileRoot 'carol\Desktop\Wave Browser.lnk') -Force | Out-Null
        $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:entry -TargetFile $script:targetFile `
            -ProfileRoot $profileRoot -LogDirectory $script:logs -WhatIf
        $LASTEXITCODE | Should -Be 0
        ($output -join "`n") | Should -Match 'DRY RUN'
        Test-Path (Join-Path $profileRoot 'carol\Desktop\Wave Browser.lnk') | Should -BeTrue
        @(Get-ChildItem $script:logs -Filter 'remediation-*.log').Count | Should -BeGreaterThan 0
    }
}
