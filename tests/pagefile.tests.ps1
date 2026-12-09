#Requires -Version 5.1
<#
    Pester tests for pagefile-non-os-volume.ps1.

    Layer A only: pure functions plus black-box exit-code contract checks.
    Nothing here writes to the registry or the paging-file configuration, and
    nothing requires elevation. Run with:

        Invoke-Pester -Path tests -Output Detailed
#>

Describe 'pagefile-non-os-volume' {
    BeforeAll {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        $script:EntryPath = Join-Path $repoRoot 'pagefile-non-os-volume.ps1'
        if (-not (Test-Path -LiteralPath $script:EntryPath)) {
            throw "Entry script not found: $script:EntryPath"
        }

        # Dot-sourcing must only define functions: the dispatch block at the
        # bottom of the script returns when InvocationName is '.'. If that
        # guard regresses, this file would launch a command instead.
        . $script:EntryPath
        Set-StrictMode -Off
        $script:MMPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'

        function Get-ChildExitCode {
            param([string[]]$ScriptArgs)
            $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:EntryPath) + $ScriptArgs
            $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $all -PassThru -Wait `
                -WindowStyle Hidden -WorkingDirectory (Split-Path -Parent $script:EntryPath)
            return $p.ExitCode
        }

        function Get-PagingFilesSnapshot {
            return (@((Get-ItemProperty -Path $script:MMPath -Name 'PagingFiles').PagingFiles) -join '|')
        }
    }

    Context 'function surface' {
        It 'loads every helper after dot-sourcing' {
            foreach ($name in @(
                    'Test-Admin',
                    'Get-DriveLetter',
                    'Get-SystemDrive',
                    'Get-PoovValue',
                    'Get-PagingFileEntries',
                    'Get-RuntimePagefiles',
                    'Get-TargetVolumeInfo',
                    'Get-DriveTypeName',
                    'Format-NtStatus',
                    'Get-NtStatusHint')) {
                $cmd = Get-Command $name -ErrorAction SilentlyContinue
                ($null -ne $cmd) | Should -Be $true
            }
        }
    }

    Context 'Get-DriveLetter' {
        It 'accepts a plain letter' {
            Get-DriveLetter -Value 'D' | Should -Be 'D'
        }
        It 'accepts lower case with a colon' {
            Get-DriveLetter -Value 'd:' | Should -Be 'D'
        }
        It 'trims surrounding whitespace' {
            Get-DriveLetter -Value '  e ' | Should -Be 'E'
        }
        It 'rejects a full path' {
            { Get-DriveLetter -Value 'D:\pagefile.sys' } | Should -Throw
        }
        It 'rejects an empty value' {
            { Get-DriveLetter -Value '' } | Should -Throw
        }
    }

    Context 'Get-DriveTypeName' {
        It 'maps the Win32_DiskDrive drive types' {
            Get-DriveTypeName -Type 2 | Should -Be 'removable'
            Get-DriveTypeName -Type 3 | Should -Be 'fixed'
            Get-DriveTypeName -Type 4 | Should -Be 'network'
            Get-DriveTypeName -Type 5 | Should -Be 'cdrom'
            Get-DriveTypeName -Type 6 | Should -Be 'ramdisk'
        }
        It 'falls back to a numbered description' {
            Get-DriveTypeName -Type 99 | Should -Be 'type 99'
        }
    }

    Context 'Format-NtStatus' {
        It 'renders success' {
            Format-NtStatus -Status 0 | Should -Be '0x00000000 (success)'
        }
        It 'renders STATUS_OBJECT_NAME_COLLISION' {
            Format-NtStatus -Status ([int]0xC0000035) | Should -Be '0xC0000035 (already exists)'
        }
        It 'renders an unknown status as hex' {
            Format-NtStatus -Status 291 | Should -Be '0x00000123'
        }
    }

    Context 'Get-NtStatusHint' {
        It 'explains a collision' {
            Get-NtStatusHint -Status ([int]0xC0000035) | Should -Match 'already exists'
        }
        It 'explains an invalid path' {
            Get-NtStatusHint -Status ([int]0xC0000033) | Should -Match 'Invalid path'
        }
        It 'explains access denied' {
            Get-NtStatusHint -Status ([int]0xC0000022) | Should -Match 'Access denied'
        }
        It 'points elsewhere for unknown codes' {
            Get-NtStatusHint -Status 291 | Should -Match 'NTSTATUS'
        }
    }

    Context 'Get-PagingFileEntries' {
        It 'parses the live PagingFiles value into well-formed entries' {
            $entries = @(Get-PagingFileEntries)
            $entries.Count | Should -BeGreaterThan 0
            foreach ($e in $entries) {
                $e.Path | Should -Match '^[A-Za-z]:\\pagefile\.sys$'
                ($e.InitialMB -is [int]) | Should -Be $true
                ($e.MaximumMB -is [int]) | Should -Be $true
                $e.InitialMB | Should -BeGreaterThan -1
                $e.MaximumMB | Should -BeGreaterThan -1
            }
        }
    }

    Context 'process contract (exit codes)' {
        It 'diagnose exits 2 for a missing volume' {
            Get-ChildExitCode @('diagnose', '-Drive', 'Z') | Should -Be 2
        }

        It 'verify exits 1 for a missing volume' {
            Get-ChildExitCode @('verify', '-Drive', 'Z') | Should -Be 1
        }

        It 'fix (dry run) exits 2 for a missing volume' {
            Get-ChildExitCode @('fix', '-Drive', 'Z', '-Mode', 'registry') | Should -Be 2
        }

        It 'fix refuses the system volume and changes nothing' {
            $before = Get-PagingFilesSnapshot
            Get-ChildExitCode @('fix', '-Drive', 'C', '-Mode', 'registry') | Should -Be 2
            (Get-PagingFilesSnapshot) | Should -Be $before
        }

        It 'diagnose never writes to the registry' {
            $before = Get-PagingFilesSnapshot
            Get-ChildExitCode @('diagnose', '-Drive', 'Z') | Should -Be 2
            (Get-PagingFilesSnapshot) | Should -Be $before
        }
    }
}
