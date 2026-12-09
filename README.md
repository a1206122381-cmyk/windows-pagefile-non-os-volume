# windows-pagefile-non-os-volume

[![Tests](https://github.com/a1206122381-cmyk/windows-pagefile-non-os-volume/actions/workflows/tests.yml/badge.svg)](https://github.com/a1206122381-cmyk/windows-pagefile-non-os-volume/actions/workflows/tests.yml)
[![Lint](https://github.com/a1206122381-cmyk/windows-pagefile-non-os-volume/actions/workflows/lint.yml/badge.svg)](https://github.com/a1206122381-cmyk/windows-pagefile-non-os-volume/actions/workflows/lint.yml)
[![Release](https://img.shields.io/github/v/release/a1206122381-cmyk/windows-pagefile-non-os-volume)](https://github.com/a1206122381-cmyk/windows-pagefile-non-os-volume/releases)
[![License](https://img.shields.io/github/license/a1206122381-cmyk/windows-pagefile-non-os-volume)](LICENSE)
[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%20%7C%207-5391FE?logo=powershell&logoColor=white)](#requirements-and-limits)
[![Windows 11](https://img.shields.io/badge/tested%20on-Windows%2011%2024H2-0078D6?logo=windows11&logoColor=white)](#verified-on)
[![Last commit](https://img.shields.io/github/last-commit/a1206122381-cmyk/windows-pagefile-non-os-volume)](https://github.com/a1206122381-cmyk/windows-pagefile-non-os-volume/commits/main)

[中文说明 / 中文文档](README.zh-CN.md)

> **You set `D:\pagefile.sys`, rebooted, and Windows still only uses
> `C:\pagefile.sys`. No error, no warning — the setting just does nothing.**
>
> This is a known BitLocker side effect: enabling BitLocker writes
> `PagefileOnOsVolume=1`, and with that value the kernel only creates a paging
> file on the OS volume. One command tells you whether that is your case, one
> command fixes it.

**30-second check** — no admin rights needed:

```
powershell -ExecutionPolicy Bypass -File .\pagefile-non-os-volume.ps1 diagnose
```

If it prints `PagefileOnOsVolume : 1`, both `C:` and `D:` in `PagingFiles`, and
only C: in the live list, this is your bug — see [Quick start](#quick-start).

**This is for you if** you configured a paging file on a second NTFS volume and
it never appears, on a Windows 10/11 machine that has (or once had) BitLocker
enabled. **This is not** a fix for "pagefile disabled by group policy", "disk
full", ReFS, or Storage Spaces thin volumes.

This repository is one PowerShell script plus notes: the mechanism, a read-only
diagnosis, and two fixes (registry, or a boot task for machines where BitLocker
re-enables the value). Both fixes are dry-run by default and back up the
original state before touching anything.

---

## Symptom

* You add `D:\pagefile.sys` in *System Properties → Advanced → Performance →
  Virtual memory*, for example 4 GB – 32 GB.
* `HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PagingFiles`
  lists both `c:\pagefile.sys` and `d:\pagefile.sys`.
* After every reboot `Win32_PageFileUsage` reports only `C:\pagefile.sys`.
  `D:\pagefile.sys` is never created, or is deleted again on the next boot.
* No error in the event log. No dialog. Rebooting "a thousand times" changes
  nothing.

## Cause

BitLocker Drive Encryption writes this registry value when it is enabled:

```
HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management
    PagefileOnOsVolume = 1   (REG_DWORD)
```

Microsoft documents the behaviour in [BitLocker enables the PagefileOnOsVolume
registry setting](https://learn.microsoft.com/en-us/troubleshoot/windows-server/data-security/bitlocker-enables-pagefileonossvolume-setting):
when the value is `1`, Windows only creates a paging file on the OS volume and
ignores every other entry in `PagingFiles`. Set it to `0` and non-OS volumes are
honoured again.

Two things make this hard to notice:

1. Nothing in the UI reflects it — the D: entry stays visible.
2. BDE may set the value back to `1` on a later boot (for example after enabling
   BitLocker on another volume), so a manual fix can silently regress.

The volume being encrypted is **not** the blocker. A BitLocker-encrypted data
volume with auto-unlock enabled can host a paging file perfectly well; this was
verified on the machine this tool was written on (Windows 11 24H2, XTS-AES 128,
100 % encrypted, auto-unlock on).

## Quick start

```powershell
# read-only report
powershell -ExecutionPolicy Bypass -File .\pagefile-non-os-volume.ps1 diagnose

# fix: lets the kernel honour the non-OS paging file again
# run from an elevated PowerShell
.\pagefile-non-os-volume.ps1 fix -Mode registry -Apply

# reboot, then check
.\pagefile-non-os-volume.ps1 verify
```

If `PagefileOnOsVolume` comes back as `1` on a later boot, use the boot-task
mode instead. It installs a SYSTEM scheduled task that re-creates the paging
file with `NtCreatePagingFile()` 30 seconds after every boot, so the kernel can
be left in its BitLocker-chosen state:

```powershell
.\pagefile-non-os-volume.ps1 fix -Mode boottask -Apply
```

## Commands

| Command | What it does |
| --- | --- |
| `diagnose` | Read-only. Prints config, live paging files, target volume, BitLocker state and a verdict. Exit `0` = healthy, `1` = configured but missing, `2` = precondition problem. |
| `fix` | Without `-Apply`, prints the plan. With `-Apply` (elevated) it backs up the current state, ensures the paging-file entry, then applies `-Mode registry` or `-Mode boottask`. |
| `verify` | Exit `0` if the target volume currently hosts a live paging file, `1` otherwise. Suitable for scripting after a reboot. |
| `uninstall` | Removes the boot task and restores `PagefileOnOsVolume` from the backup. Add `-RemoveEntry` to also delete the paging-file entry. |
| `boot-run` | Internal. Executed by the scheduled task; not meant to be called by hand. |

Parameters: `-Drive D` (or `D:`), `-InitialSizeMB 2000`, `-MaximumSizeMB 50000`,
`-Apply`, `-RemoveEntry`, `-Mode registry|boottask`.

## Tests

```powershell
Invoke-Pester -Path tests -Output Detailed
```

The suite covers the pure helpers (drive-letter parsing, drive-type names,
NTSTATUS formatting and hints, `PagingFiles` parsing) and the exit-code
contract of every command (`diagnose`, `verify` and a dry-run `fix` must exit
`2`/`1`/`2` for a missing volume; `fix` must refuse the system volume; nothing
writes to the registry). It needs no elevation and touches no configuration.
CI runs it on `windows-latest` with Pester 5+.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success / verify passed |
| 1 | Verify failed: paging file is configured but not live |
| 2 | Precondition failed (volume missing, not NTFS, system volume, ...) |
| 3 | Elevation required |

## How it works

* **registry mode** sets `PagefileOnOsVolume` to `0`. This is the same change
  documented in the troubleshooting article and the same result as the
  *PagefileOnOsVolume=0* answer found on Super User and Microsoft Q&A. It is the
  cleanest fix, but BDE may re-enable the value later.
* **boottask mode** registers the scheduled task `PagefileNonOsVolume`:
  principal `SYSTEM`, trigger *at startup* with a 30 s delay, action
  `powershell.exe -File <this script> -Command boot-run`. The task calls
  `NtCreatePagingFile("\??\D:\pagefile.sys", ...)` through P/Invoke. Status
  `0x00000000` means created; `0xC0000035` (`STATUS_OBJECT_NAME_COLLISION`)
  means the file already existed, which is also fine.
* Backup of the original state is written to
  `C:\ProgramData\PagefileNonOsVolume\state.json`; `uninstall` restores from it.
* The boot task logs to `C:\ProgramData\PagefileNonOsVolume\boot.log`.

## Lint

`lint.yml` runs [PSScriptAnalyzer](https://github.com/PowerShell/PSScriptAnalyzer)
with `PSScriptAnalyzerSettings.psd1` and fails on any Error or Warning. Four
rules are deliberately switched off because they do not fit a console tool:
`PSAvoidUsingWriteHost`, `PSUseShouldProcessForStateChangingFunctions`,
`PSUseSingularNouns` and `PSReviewUnusedParameter` (script-scope parameters are
consumed inside functions, which the analyser does not follow). Everything else
is enforced.

## Requirements and limits

* Windows 10 or Windows 11, Windows PowerShell 5.1 or PowerShell 7.
* `fix` and `uninstall` need an elevated shell; `diagnose` and `verify` run
  unprivileged (BitLocker details then show as unavailable).
* Target volume must be NTFS, fixed, and not the system volume.
* Not tested on ReFS, Storage Spaces thin volumes, iSCSI volumes, or Windows
  Server. Feedback is welcome.
* The pagefile entry is written through WMI (`Win32_PageFileSetting`), which is
  correct but requires a reboot to take effect. Nothing here changes the running
  system's commit limit immediately.

## Safety

* A paging file on an **unencrypted** volume is readable by anyone who can read
  the disk, and a paging file contains memory contents. Keep the volume
  encrypted, or do not put a pagefile on it.
* `fix` backs up `PagefileOnOsVolume` and `PagingFiles` before changing either.
  `uninstall` puts them back.
* Both `fix` and `uninstall` are dry runs unless `-Apply` is passed.

## Troubleshooting

* **The D: paging file disappears after every reboot, silently.** That is this
  bug. `diagnose` prints `PagefileOnOsVolume`; if it is `1`, that is the cause.
* **`Test-Path D:\pagefile.sys` returns `False` although the file exists.**
  The memory manager holds the file open exclusively, so ordinary existence
  checks lie. Use `Win32_PageFileUsage` — `verify` does exactly that.
* **System Properties still shows the entry, so the setting was applied.**
  The dialog shows configuration, not whether the file was created. Trust
  `Win32_PageFileUsage`.
* **`ExistingPageFiles` lists D:, yet the file is missing.** That value is
  partly derived from `PagingFiles`; it is not evidence of a live pagefile.
* **Registry mode works for a while, then breaks again.** BDE re-applied
  `PagefileOnOsVolume=1` (typically after enabling encryption on another
  volume). Switch to `fix -Mode boottask -Apply`.
* **Boot-task mode logs `0xC0000035`.** `STATUS_OBJECT_NAME_COLLISION` means
  the file already existed — success, not a failure.

## Verified on

Windows 11 24H2 (build 26100), 16 GB RAM, C: 400 GB (BitLocker, TPM + PIN) and
D: 551 GB (BitLocker XTS-AES 128, auto-unlock). Before: `PagefileOnOsVolume=1`,
D: entry configured but never created after any reboot.
After `fix -Mode registry -Apply` and a reboot: `D:\pagefile.sys` was created at
boot with the configured initial size and grows on demand, exactly like C:.

## License

MIT. See [LICENSE](LICENSE).
