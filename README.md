# Unwanted Software Remediation

![Tests](https://github.com/Joshua-Lynch/unwanted-software-remediation/actions/workflows/test.yml/badge.svg)

A PowerShell tool that removes an unwanted program **and everything it uses to come back**, then re-scans the machine to prove the cleanup worked. It is built to run unattended from an RMM tool as SYSTEM, and it reports the result with an exit code the RMM can act on.

The target software is described in a small JSON file, so one script handles any program your team flags. Wave Browser, a common potentially unwanted program, ships as the example target.

## Why this exists

Programs like browser hijackers and bundled "PUPs" survive a normal uninstall. They reinstall themselves from scheduled tasks, Run keys, leftover installers in Downloads, and per-user AppData copies. Endpoint security tools flag them over and over. This script removes the whole persistence chain on every profile in one pass and confirms nothing is left.

I wrote the first version with a teammate at my job, where it was deployed through an RMM tool to endpoints flagged by our EDR. That version was hardcoded to one program and hid errors. This public rebuild is written from scratch to fix that: it is data-driven, supports `-WhatIf`, logs everything, reports real errors, and is covered by tests.

## How it works

```mermaid
flowchart TD
    A[RMM runs script as SYSTEM<br/>with a target JSON file] --> B{Target valid?<br/>no match-everything patterns}
    B -- no --> X2[Exit 2]
    B -- yes --> C[1. Stop matching processes]
    C --> D[2. Remove scheduled tasks<br/>and Task Scheduler folders]
    D --> E[3. Remove Run / RunOnce entries<br/>HKLM + every user hive]
    E --> F[4. Remove files in every profile<br/>AppData, Downloads, Desktop, Start Menu]
    F --> G[5. Remove prefetch files]
    G --> H[6. Stop anything that respawned]
    H --> I[7. Remove per-user uninstall entries]
    I --> J{8. Re-scan:<br/>anything left?}
    J -- no --> X0[Exit 0: clean]
    J -- yes --> X1[Exit 1: list what remains]
```

Every removal is logged as Removed, WouldRemove (dry run) or Failed with the real error. With `-WhatIf`, steps 1 to 7 only report and step 8 is skipped.

## What it removes

| Step | What it checks | Where |
| --- | --- | --- |
| 1 | Running processes | Exact names from the target, plus pattern matches |
| 2 | Scheduled tasks and Task Scheduler folders | Task name or task path matches |
| 3 | Startup entries | `Run` / `RunOnce` in HKLM (including WOW6432Node) **and every loaded user hive** in HKEY_USERS |
| 4 | Files and folders in every user profile | Profile root and `AppData\Local`, `Roaming`, `LocalLow` (top level); `Desktop`, `Downloads`, Start Menu and OneDrive Desktop (recursive) |
| 5 | Prefetch files | `C:\Windows\Prefetch` |
| 6 | Processes that respawned during cleanup | Same as step 1 |
| 7 | Per-user uninstall entries | `HKEY_USERS\<SID>\...\Uninstall` by DisplayName |
| 8 | **Validation** | Re-runs every check above and lists anything that remains |

## Safety

- **Dry run first.** `-WhatIf` lists every item it would remove and changes nothing.
- **No match-everything patterns.** A pattern that matches an empty string (such as `.*`) is rejected before anything runs.
- **Protected processes.** System processes such as `explorer`, `svchost`, `lsass` and `winlogon` are never stopped, however broad a pattern is.
- **Errors are reported, not hidden.** Each removal is recorded as `Removed`, `WouldRemove` or `Failed` with the real error message. A failed item also shows up in validation.
- **Full transcript log** in `%ProgramData%\UnwantedSoftwareRemediation\Logs`.

## Usage

```powershell
# Dry run: see what would be removed
.\Remove-UnwantedSoftware.ps1 -TargetFile .\targets\wave-browser.json -WhatIf

# Real run (elevated, or as SYSTEM from an RMM)
.\Remove-UnwantedSoftware.ps1 -TargetFile .\targets\wave-browser.json

# Define a target inline instead of with a file
.\Remove-UnwantedSoftware.ps1 -Name 'Example Toolbar' -ProcessNames extoolbar -NamePatterns 'Example ?Toolbar'
```

### Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Clean: nothing matching the target remains, or a `-WhatIf` dry run finished |
| 1 | Cleanup ran but artifacts remain (listed in the output and the log) |
| 2 | Could not run: bad target file, invalid pattern, or not elevated |

### Target file format

```json
{
  "name": "Wave Browser (Wavesor Software)",
  "processNames": ["wavebrowser", "wavebrowser_proxy"],
  "namePatterns": ["Wave ?Browser", "Wavesor", "WaveInstaller"]
}
```

`namePatterns` are case-insensitive regular expressions. Keep them specific: `Wave ?Browser` matches "WaveBrowser" and "Wave Browser" but not "Microwave Manual.pdf".

## Deploying through an RMM

1. Add `Remove-UnwantedSoftware.ps1`, the `src` folder and your target file to the RMM's script library (or a deployment package).
2. Run it as **SYSTEM**, ideally with `-WhatIf` on a few test machines first.
3. Map exit code `0` to success and `1` or `2` to failure so flagged devices stay visible.
4. Optionally schedule it as a recurring maintenance task so reinstalls get caught automatically.

Note: Run keys and uninstall entries are cleaned for every **loaded** user hive. Users who are signed out have unloaded hives; a recurring schedule catches them on a later run.

## Project layout

```
Remove-UnwantedSoftware.ps1           Entry script: logging, elevation check, exit codes
src/UnwantedSoftwareRemediation.psm1  Finders (read-only), removal actions, validation
targets/                              Example target definitions
tests/                                Pester 5 tests (fake profiles, fake registry hives, mocks)
.github/workflows/test.yml            CI: PSScriptAnalyzer and Pester on Windows PowerShell 5.1
```

## Running the tests

```powershell
Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser
Invoke-Pester .\tests -Output Detailed
```

The tests build a fake `C:\Users` tree and fake registry hives in Pester's `TestDrive` and `TestRegistry`, so they never touch the real machine. They cover target validation, every finder, decoy files that must survive, `-WhatIf`, a locked file that fails to delete, a scheduled task that comes back, and the entry script's exit codes.

## License

MIT
