<#
.SYNOPSIS
    Diagnose and repair Windows paging files configured on a non-OS volume.

.DESCRIPTION
    Windows can host a paging file on any local fixed NTFS volume. However, once
    BitLocker Drive Encryption (BDE) has been used, BDE writes

        HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management
            \PagefileOnOsVolume = 1

    When that value is 1, the kernel skips paging files located on volumes other
    than the OS volume at boot. The symptoms are confusing:

      * System Properties still shows D:\pagefile.sys with the size you set;
      * HKEY ...\ExistingPageFiles even lists it;
      * but after every reboot Win32_PageFileUsage only reports C:\pagefile.sys,
        no pagefile appears on D:, and there is no error in the event log.

    This script diagnoses that state and offers two fixes:

      registry : clear PagefileOnOsVolume (set to 0). The kernel then honours
                 paging files on non-OS volumes again. BDE may or may not set it
                 back to 1 on a later boot; run `verify` after a reboot.
      boottask : install a SYSTEM scheduled task that re-creates the paging file
                 at every boot with NtCreatePagingFile(). Useful when the
                 registry value is reverted, or the volume is not ready when the
                 kernel creates paging files.

.PARAMETER Command
    diagnose   Read-only report (default).
    fix        Apply the selected fix mode. Without -Apply it only prints a plan.
    verify     Check whether the target volume currently hosts a live paging file.
               Exit code 0 = live, 1 = missing.
    uninstall  Remove the boot task and restore PagefileOnOsVolume from backup.
    boot-run   Internal: executed by the scheduled task at boot. Do not call
               this manually unless you know why.

.PARAMETER Mode
    registry | boottask. Only used by `fix`.

.PARAMETER Drive
    Target volume drive letter, for example D (a trailing colon is accepted).

.PARAMETER InitialSizeMB
    Initial paging file size in MiB (default 2000, the Windows default).

.PARAMETER MaximumSizeMB
    Maximum paging file size in MiB (default 50000, the Windows default).

.PARAMETER Apply
    Actually make changes. Without it, `fix` and `uninstall` are dry runs.

.EXAMPLE
    .\pagefile-non-os-volume.ps1 diagnose

.EXAMPLE
    # elevated shell
    .\pagefile-non-os-volume.ps1 fix -Mode registry -Apply
    # reboot, then
    .\pagefile-non-os-volume.ps1 verify

.NOTES
    Tested on Windows 11 24H2 (build 26100) with BitLocker XTS-AES 128.
    Requires PowerShell 5.1 or later; the fixing commands require elevation.
    Exit codes: 0 ok, 1 verify failed, 2 precondition failed, 3 elevation required.
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('diagnose', 'fix', 'verify', 'uninstall', 'boot-run')]
    [string]$Command = 'diagnose',

    [ValidateSet('registry', 'boottask')]
    [string]$Mode = 'registry',

    [string]$Drive = 'D',

    [int]$InitialSizeMB = 2000,
    [int]$MaximumSizeMB = 50000,

    [switch]$Apply,
    [switch]$RemoveEntry
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ScriptName = $MyInvocation.MyCommand.Name

$MMKey   = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
$TaskName = 'PagefileNonOsVolume'
$StateDir = Join-Path $env:ProgramData 'PagefileNonOsVolume'
$StateFile = Join-Path $StateDir 'state.json'

# ---------------------------------------------------------------- helpers ---

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p  = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-DriveLetter {
    param([string]$Value)
    $letter = $Value.Trim().TrimEnd(':').ToUpperInvariant()
    if ($letter -notmatch '^[A-Z]$') {
        throw "Drive must be a single letter such as D or D: (got '$Value')."
    }
    return $letter
}

function Get-SystemDrive {
    return ($env:SystemDrive.Substring(0, 1)).ToUpperInvariant()
}

function Get-PoovValue {
    $prop = Get-ItemProperty -Path $MMKey -Name 'PagefileOnOsVolume' -ErrorAction SilentlyContinue
    if ($null -eq $prop) { return $null }
    return [int]$prop.PagefileOnOsVolume
}

function Get-PagingFileEntries {
    $prop = Get-ItemProperty -Path $MMKey -Name 'PagingFiles' -ErrorAction SilentlyContinue
    if ($null -eq $prop) { return @() }
    $entries = @()
    foreach ($line in @($prop.PagingFiles)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $parts = ($line.Trim() -split '\s+')
        $entries += [pscustomobject]@{
            Path       = $parts[0]
            InitialMB  = if ($parts.Count -ge 2) { [int]$parts[1] } else { 0 }
            MaximumMB  = if ($parts.Count -ge 3) { [int]$parts[2] } else { 0 }
        }
    }
    return $entries
}

function Get-RuntimePagefiles {
    $list = @()
    foreach ($pf in @(Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction SilentlyContinue)) {
        $list += [pscustomobject]@{
            Name     = $pf.Name
            BaseMB   = [int]$pf.AllocatedBaseSize
            PeakMB   = [int]$pf.PeakUsage
            CurrentMB = [int]$pf.CurrentUsage
        }
    }
    return $list
}

function Get-TargetVolumeInfo {
    param([string]$Letter)
    $vol = Get-CimInstance -ClassName Win32_Volume -Filter "DriveLetter='$Letter`:'" -ErrorAction SilentlyContinue
    if ($null -eq $vol) { return $null }
    return [pscustomobject]@{
        Letter    = $Letter
        Label     = $vol.Label
        FileSystem = $vol.FileSystem
        DriveType = $vol.DriveType
        FreeGB    = [math]::Round($vol.FreeSpace / 1GB, 1)
        SizeGB    = [math]::Round($vol.Capacity / 1GB, 1)
    }
}

function Get-DriveTypeName {
    param([int]$Type)
    switch ($Type) {
        2 { 'removable' }
        3 { 'fixed' }
        4 { 'network' }
        5 { 'cdrom' }
        6 { 'ramdisk' }
        default { "type $Type" }
    }
}

function Get-BitLockerInfo {
    param([string]$Letter)
    try {
        $vol = Get-BitLockerVolume -MountPoint "${Letter}:" -ErrorAction Stop
        return [pscustomobject]@{
            ProtectionStatus = [string]$vol.ProtectionStatus
            VolumeStatus     = [string]$vol.VolumeStatus
            EncryptionMethod = [string]$vol.EncryptionMethod
        }
    } catch {
        return $null
    }
}

function Ensure-StateDir {
    if (-not (Test-Path -LiteralPath $StateDir)) {
        New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
    }
}

function Save-Backup {
    param([int[]]$EntriesInitial, [string[]]$EntriesRaw)
    Ensure-StateDir
    $backup = [ordered]@{
        CreatedAt    = (Get-Date).ToString('o')
        PoovExisted  = ($null -ne (Get-PoovValue))
        PoovValue    = (Get-PoovValue)
        PagingFiles  = @(Get-PagingFileEntries | ForEach-Object { "$($_.Path) $($_.InitialMB) $($_.MaximumMB)".Trim() })
    }
    $backup | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $StateFile -Encoding UTF8
    return $StateFile
}

function Set-PagefileEntry {
    param([string]$Letter, [int]$Initial, [int]$Max)
    $path = "$($Letter):\pagefile.sys"
    $existing = Get-CimInstance -ClassName Win32_PageFileSetting -Filter "Name='$($path.Replace('\','\\'))'" -ErrorAction SilentlyContinue
    if ($null -eq $existing) {
        # Win32_PageFileSetting is a setting class: create and modify via CIM.
        $props = @{ Name = $path }
        $instance = New-CimInstance -ClassName Win32_PageFileSetting -Property $props -ErrorAction Stop
        $instance.InitialSize = $Initial
        $instance.MaximumSize = $Max
        Set-CimInstance -InputObject $instance -ErrorAction Stop
    } else {
        $existing.InitialSize = $Initial
        $existing.MaximumSize = $Max
        Set-CimInstance -InputObject $existing -ErrorAction Stop
    }
}

function Remove-PagefileEntry {
    param([string]$Letter)
    $path = "$($Letter):\pagefile.sys"
    $inst = Get-CimInstance -ClassName Win32_PageFileSetting -Filter "Name='$($path.Replace('\','\\'))'" -ErrorAction SilentlyContinue
    if ($null -ne $inst) {
        Remove-CimInstance -InputObject $inst -ErrorAction Stop
        return $true
    }
    return $false
}

# ------------------------------------------------------------ native call ---

function Invoke-NtCreatePagefile {
    param([string]$Letter, [int]$InitialMB, [int]$MaximumMB)

    if (-not ('PagefileNative' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class PagefileNative
{
    [StructLayout(LayoutKind.Sequential)]
    public struct UNICODE_STRING
    {
        public ushort Length;
        public ushort MaximumLength;
        public IntPtr Buffer;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct LUID
    {
        public uint LowPart;
        public int HighPart;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct TOKEN_PRIVILEGES
    {
        public uint PrivilegeCount;
        public LUID Luid;
        public uint Attributes;
    }

    [DllImport("ntdll.dll")]
    public static extern int NtCreatePagingFile(ref UNICODE_STRING PageFileName,
        ref long MinimumSize, ref long MaximumSize, uint Priority);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool LookupPrivilegeValue(string systemName, string name, ref LUID luid);

    [DllImport("advapi32.dll", SetLastError = true)]
    public static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll,
        ref TOKEN_PRIVILEGES newState, int bufferLength, IntPtr prevState, IntPtr returnLength);

    [DllImport("advapi32.dll", SetLastError = true)]
    public static extern bool OpenProcessToken(IntPtr process, int access, out IntPtr token);

    [DllImport("kernel32.dll")]
    public static extern IntPtr GetCurrentProcess();

    public static bool EnablePrivilege(string name)
    {
        IntPtr token;
        if (!OpenProcessToken(GetCurrentProcess(), 0x0020 | 0x0008, out token)) return false;
        LUID luid = new LUID();
        if (!LookupPrivilegeValue(null, name, ref luid)) return false;
        TOKEN_PRIVILEGES tp = new TOKEN_PRIVILEGES();
        tp.PrivilegeCount = 1;
        tp.Luid = luid;
        tp.Attributes = 0x00000002;
        return AdjustTokenPrivileges(token, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
    }

    public static int Create(string dosPath, long minimumBytes, long maximumBytes)
    {
        EnablePrivilege("SeCreatePagefilePrivilege");
        string ntPath = @"\??\" + dosPath;
        IntPtr buffer = Marshal.StringToHGlobalUni(ntPath);
        UNICODE_STRING us = new UNICODE_STRING();
        us.Buffer = buffer;
        us.Length = (ushort)(ntPath.Length * 2);
        us.MaximumLength = (ushort)((ntPath.Length + 1) * 2);
        try
        {
            return NtCreatePagingFile(ref us, ref minimumBytes, ref maximumBytes, 0);
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }
}
'@ -Language CSharp
    }

    $minBytes = [long]$InitialMB * 1MB
    $maxBytes = [long]$MaximumMB * 1MB
    $path = "$($Letter):\pagefile.sys"
    return [PagefileNative]::Create($path, $minBytes, $maxBytes)
}

function Format-NtStatus {
    param([int]$Status)
    # NtCreatePagingFile returns a signed NTSTATUS (for example -1073741771).
    # Normalise through int64: a direct [uint32] cast overflows on PowerShell 5.1.
    $u = [uint32](([int64]$Status) -band 4294967295)
    $hex = '0x{0:X8}' -f $u
    if ($u -eq 0) { return '0x00000000 (success)' }
    # Compare the hex text: Windows PowerShell parses 0xC0000035 as a negative
    # int32, so comparing that literal against a uint32 silently never matches.
    if ($hex -eq '0xC0000035') { return "$hex (already exists)" }
    return $hex
}

function Get-NtStatusHint {
    param([int]$Status)
    $u = [uint32](([int64]$Status) -band 4294967295)
    # Compare the numeric status: 0xC00000xx literals parse as negative int32 in
    # Windows PowerShell, so they never equal a uint32. The decimals below are
    # 0xC0000035 / 33 / 43 / 13 / 22.
    switch ($u) {
        3221225525 { return 'A paging file already exists on that volume; nothing to do.' }
        3221225523 { return 'Invalid path. Use <letter>:\pagefile.sys.' }
        3221225539 { return 'Sharing violation: the paging file may be in use.' }
        3221225491 { return 'Not enough space for the requested size.' }
        3221225506 { return 'Access denied. Run the elevated shell and retry.' }
        default    { return 'See https://learn.microsoft.com/en-us/openspecs/windows_protocols/ for NTSTATUS values.' }
    }
}

# ------------------------------------------------------------------- fix ----

function Invoke-FixPlan {
    param([string]$Mode, [string]$Letter)

    $sys = Get-SystemDrive
    if ($Letter -eq $sys) {
        throw "The target volume is the system volume; this tool only fixes non-OS volumes."
    }

    $vol = Get-TargetVolumeInfo -Letter $Letter
    if ($null -eq $vol) {
        throw "Volume ${Letter}: was not found."
    }
    if ($vol.FileSystem -ne 'NTFS') {
        throw "Volume ${Letter}: uses $($vol.FileSystem); paging files require NTFS."
    }

    Write-Host "PLAN (no changes made; re-run with -Apply to execute)"
    Write-Host "  1. Back up PagefileOnOsVolume and PagingFiles to $StateFile"
    Write-Host "  2. Ensure paging file entry ${Letter}:\pagefile.sys = $InitialSizeMB-$MaximumSizeMB MiB"
    if ($Mode -eq 'registry') {
        Write-Host "  3. Set PagefileOnOsVolume = 0 (kernel then honours non-OS paging files)"
    } else {
        Write-Host "  3. Register SYSTEM scheduled task '$TaskName' at startup (+30s) that"
        Write-Host "     re-creates ${Letter}:\pagefile.sys with NtCreatePagingFile()"
    }
    Write-Host "  4. Reboot, then run:  $ScriptName verify -Drive $Letter"
    Write-Host ""
    Write-Host "Note: with -Mode registry, BitLocker may set PagefileOnOsVolume back to 1"
    Write-Host "on a later boot. If that happens, use -Mode boottask."
}

function Invoke-FixApply {
    param([string]$Mode, [string]$Letter)

    if (-not (Test-Admin)) {
        Write-Host "ERROR: applying changes requires an elevated PowerShell." -ForegroundColor Red
        exit 3
    }

    $sys = Get-SystemDrive
    if ($Letter -eq $sys) {
        throw "The target volume is the system volume; this tool only fixes non-OS volumes."
    }

    $vol = Get-TargetVolumeInfo -Letter $Letter
    if ($null -eq $vol) { throw "Volume ${Letter}: was not found." }
    if ($vol.FileSystem -ne 'NTFS') { throw "Volume ${Letter}: uses $($vol.FileSystem); paging files require NTFS." }

    $backupPath = Save-Backup
    Write-Host "Backup written to $backupPath"

    Set-PagefileEntry -Letter $Letter -Initial $InitialSizeMB -Max $MaximumSizeMB
    Write-Host "Paging file entry set: ${Letter}:\pagefile.sys $InitialSizeMB-$MaximumSizeMB MiB (applies on reboot)"

    if ($Mode -eq 'registry') {
        New-ItemProperty -Path $MMKey -Name 'PagefileOnOsVolume' -Value 0 -PropertyType DWord -Force | Out-Null
        Write-Host "PagefileOnOsVolume = 0"
    } else {
        Install-BootTask -Letter $Letter
        Write-Host "Scheduled task '$TaskName' registered (SYSTEM, at startup, +30s delay)"
    }

    Write-Host ""
    Write-Host "Reboot required. After the reboot run:"
    Write-Host "  $ScriptName verify -Drive $Letter"
}

# --------------------------------------------------------------- boottask ---

function Install-BootTask {
    param([string]$Letter)

    $scriptPath = $MyInvocation.MyCommand.Path
    $args = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -Command boot-run -Drive $Letter -InitialSizeMB $InitialSizeMB -MaximumSizeMB $MaximumSizeMB"
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $args
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $trigger.Delay = 'PT30S'
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
}

function Remove-BootTask {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -ne $task) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        return $true
    }
    return $false
}

function Invoke-BootRun {
    param([string]$Letter)
    Ensure-StateDir
    $log = Join-Path $StateDir 'boot.log'
    $stamp = (Get-Date).ToString('o')
    try {
        $status = Invoke-NtCreatePagefile -Letter $Letter -InitialMB $InitialSizeMB -MaximumMB $MaximumMB
        $line = "$stamp NtCreatePagingFile ${Letter}:\pagefile.sys $InitialSizeMB-$MaximumSizeMB -> $(Format-NtStatus $status)"
        Add-Content -LiteralPath $log -Value $line -Encoding UTF8
        if ([uint32]$status -eq 0 -or [uint32]$status -eq 0xC0000035) { exit 0 }
        exit 1
    } catch {
        Add-Content -LiteralPath $log -Value "$stamp ERROR $($_.Exception.Message)" -Encoding UTF8
        exit 1
    }
}

# --------------------------------------------------------------- diagnose ---

function Invoke-Diagnose {
    param([string]$Letter, [int]$Initial, [int]$Max)

    $sys = Get-SystemDrive
    $poov = Get-PoovValue
    $entries = @(Get-PagingFileEntries)
    $runtime = @(Get-RuntimePagefiles)
    $vol = Get-TargetVolumeInfo -Letter $Letter
    $bl = Get-BitLockerInfo -Letter $Letter
    $admin = Test-Admin

    Write-Host "== Pagefile on non-OS volume :: diagnose =="
    Write-Host ("Time        : {0}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
    Write-Host ("Elevated    : {0}" -f $admin)
    Write-Host ("System drive: {0}:" -f $sys)
    Write-Host ""

    Write-Host "Configuration (HKLM\...\Memory Management)"
    Write-Host ("  PagefileOnOsVolume : {0}" -f $(if ($null -eq $poov) { '<not set>' } else { $poov }))
    Write-Host ("  PagingFiles        : {0}" -f $(if ($entries.Count -eq 0) { '<empty>' } else { ($entries | ForEach-Object { "$($_.Path) $($_.InitialMB) $($_.MaximumMB)" }) -join ' | ' }))
    Write-Host ""

    Write-Host "Runtime paging files (Win32_PageFileUsage)"
    if ($runtime.Count -eq 0) {
        Write-Host "  <none>"
    } else {
        foreach ($r in $runtime) {
            Write-Host ("  {0} base {1} MiB, peak {2} MiB, current {3} MiB" -f $r.Name, $r.BaseMB, $r.PeakMB, $r.CurrentMB)
        }
    }
    Write-Host ""

    Write-Host ("Target volume {0}:" -f $Letter)
    if ($null -eq $vol) {
        Write-Host "  <not found>"
    } else {
        Write-Host ("  filesystem {0}, {1}, free {2} GB of {3} GB" -f $vol.FileSystem, (Get-DriveTypeName -Type $vol.DriveType), $vol.FreeGB, $vol.SizeGB)
    }
    $blText = if ($null -ne $bl) {
        "protection=$($bl.ProtectionStatus), status=$($bl.VolumeStatus), method=$($bl.EncryptionMethod)"
    } elseif (-not $admin) {
        'requires elevation (run diagnose from an elevated shell)'
    } else {
        'not reported by this Windows edition'
    }
    Write-Host ("  BitLocker  : {0}" -f $blText)
    Write-Host ""

    $targetPath = ("{0}:\pagefile.sys" -f $Letter)
    $configured = $false
    foreach ($e in $entries) {
        if ($e.Path -ieq $targetPath) { $configured = $true }
    }
    $live = $false
    foreach ($r in $runtime) {
        if ($r.Name -ieq $targetPath) { $live = $true }
    }

    Write-Host "Verdict"
    if ($live) {
        Write-Host ("  OK: {0} is live with {1} MiB." -f $targetPath, ($runtime | Where-Object { $_.Name -ieq $targetPath } | Select-Object -First 1).BaseMB)
        exit 0
    }
    if (-not $configured) {
        Write-Host ("  {0} is not in PagingFiles. Add it, or run: fix -Mode registry -Apply" -f $targetPath)
        exit 2
    }
    if ($null -eq $vol) {
        Write-Host ("  Configured {0} but volume {1}: is missing." -f $targetPath, $Letter)
        exit 2
    }
    if ($vol.FileSystem -ne 'NTFS') {
        Write-Host ("  Configured {0} but volume {1}: is {2}, not NTFS." -f $targetPath, $Letter, $vol.FileSystem)
        exit 2
    }
    if ($null -ne $poov -and $poov -eq 1) {
        Write-Host ("  BLOCKED: {0} is configured but not created, and PagefileOnOsVolume=1." -f $targetPath)
        Write-Host "  BitLocker sets that value; the kernel skips pagefiles on non-OS volumes while it is 1."
        Write-Host "  Fix: fix -Mode registry -Apply    (then reboot; re-run verify)"
        Write-Host "  If BitLocker reverts the value later, use: fix -Mode boottask -Apply"
        exit 1
    }
    Write-Host ("  Configured {0} but not created at runtime; PagefileOnOsVolume={1}." -f $targetPath, $(if ($null -eq $poov) { '<not set>' } else { $poov }))
    Write-Host "  Try: fix -Mode boottask -Apply (SYSTEM startup task recreates it), or reboot and re-run verify."
    exit 1
}

# ----------------------------------------------------------------- verify ---

function Invoke-Verify {
    param([string]$Letter)

    $targetPath = ("{0}:\pagefile.sys" -f $Letter)
    $runtime = @(Get-RuntimePagefiles)
    $match = $runtime | Where-Object { $_.Name -ieq $targetPath }
    if ($null -eq $match) {
        Write-Host ("FAIL: {0} is not live. Runtime: {1}" -f $targetPath, (($runtime | ForEach-Object { $_.Name }) -join ', '))
        exit 1
    }
    $entry = (Get-PagingFileEntries) | Where-Object { $_.Path -ieq $targetPath }
    $expected = if ($null -ne $entry) { $entry.MaximumMB } else { 0 }
    Write-Host ("OK: {0} is live with {1} MiB (peak {2} MiB, current {3} MiB)." -f $match.Name, $match.BaseMB, $match.PeakMB, $match.CurrentMB)
    if ($expected -gt 0 -and $match.BaseMB -gt $expected) {
        Write-Host ("WARN: live size {0} MiB exceeds configured maximum {1} MiB." -f $match.BaseMB, $expected)
    }
    exit 0
}

# -------------------------------------------------------------- uninstall ---

function Invoke-Uninstall {
    param([string]$Letter)

    if (-not $Apply) {
        Write-Host "PLAN (no changes made; re-run with -Apply to execute)"
        Write-Host "  1. Remove scheduled task '$TaskName' if present"
        Write-Host "  2. Restore PagefileOnOsVolume from $StateFile if present"
        if ($RemoveEntry) { Write-Host "  3. Remove the ${Letter}:\pagefile.sys entry from PagingFiles" }
        return
    }

    if (-not (Test-Admin)) {
        Write-Host "ERROR: uninstall requires an elevated PowerShell." -ForegroundColor Red
        exit 3
    }

    $removedTask = Remove-BootTask
    Write-Host ("Scheduled task removed: {0}" -f $removedTask)

    if (Test-Path -LiteralPath $StateFile) {
        $backup = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
        if ($backup.PoovExisted) {
            New-ItemProperty -Path $MMKey -Name 'PagefileOnOsVolume' -Value ([int]$backup.PoovValue) -PropertyType DWord -Force | Out-Null
            Write-Host ("PagefileOnOsVolume restored to {0}" -f $backup.PoovValue)
        } else {
            Remove-ItemProperty -Path $MMKey -Name 'PagefileOnOsVolume' -ErrorAction SilentlyContinue
            Write-Host "PagefileOnOsVolume was absent before; removed."
        }
    } else {
        Write-Host "No backup found; PagefileOnOsVolume left unchanged."
    }

    if ($RemoveEntry) {
        $removed = Remove-PagefileEntry -Letter $Letter
        Write-Host ("PagingFiles entry removed: {0}" -f $removed)
    }

    Write-Host "Reboot to apply the paging file changes."
}

# ---------------------------------------------------------------- dispatch --

# Dot-sourcing (used by the Pester suite) only loads the function definitions.
# Never run a command or call exit/return from the caller's session in that case.
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    $letter = Get-DriveLetter -Value $Drive

    switch ($Command) {
        'diagnose'  { Invoke-Diagnose  -Letter $letter -Initial $InitialSizeMB -Max $MaximumSizeMB }
        'verify'    { Invoke-Verify    -Letter $letter }
        'fix'       { if ($Apply) { Invoke-FixApply -Mode $Mode -Letter $letter } else { Invoke-FixPlan -Mode $Mode -Letter $letter } }
        'uninstall' { Invoke-Uninstall -Letter $letter }
        'boot-run'  { Invoke-BootRun   -Letter $letter }
    }
} catch {
    Write-Host ("ERROR: {0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 2
}
