[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables set in Pester BeforeAll blocks are used in It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub functions declare parameters only so Pester can mock them.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Windows-only cmdlets are stubbed so they can be mocked on Linux.')]
param()

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    . (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/permissions/Backup-FolderAcl.ps1') -Path $PSScriptRoot -BackupDirectory $PSScriptRoot
    Set-StrictMode -Version Latest

    if (-not (Get-Command -Name Get-Acl -ErrorAction SilentlyContinue)) {
        function Get-Acl { [CmdletBinding()] param([string]$LiteralPath) }
    }
}

Describe 'Backup file naming (no overwrite)' {
    It 'sanitizes folder names' {
        ConvertTo-SafeFileName -Name 'a:b*c?.' | Should -Be 'a_b_c_'
        ConvertTo-SafeFileName -Name '' | Should -Be 'folder'
    }

    It 'builds an indexed name per folder' {
        $dir = Join-Path -Path $TestDrive -ChildPath 'names'
        $null = New-Item -ItemType Directory -Path $dir -Force
        Split-Path -Path (Get-AclBackupFileName -Directory $dir -FolderName 'alex.example' -Index 7) -Leaf | Should -Be '0007_alex.example.icacls.txt'
    }

    It 'adds a suffix when the file already exists' {
        $dir = Join-Path -Path $TestDrive -ChildPath 'existing'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $null = New-Item -ItemType File -Path (Join-Path -Path $dir -ChildPath '0001_alex.icacls.txt')
        Split-Path -Path (Get-AclBackupFileName -Directory $dir -FolderName 'alex' -Index 1) -Leaf | Should -Be '0001_alex-2.icacls.txt'
    }

    It 'never hands out the same name twice in one run' {
        $dir = Join-Path -Path $TestDrive -ChildPath 'reserved'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $reserved = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $a = Get-AclBackupFileName -Directory $dir -FolderName 'x:y' -Index 1 -Reserved $reserved
        $b = Get-AclBackupFileName -Directory $dir -FolderName 'x?y' -Index 1 -Reserved $reserved
        $a | Should -Not -Be $b
    }

    It 'creates a new backup set folder instead of reusing an existing one' {
        $when = [datetime]'2026-01-02T03:04:05'
        $first = Get-BackupSetDirectory -BackupDirectory $TestDrive -Timestamp $when
        $null = New-Item -ItemType Directory -Path $first
        $second = Get-BackupSetDirectory -BackupDirectory $TestDrive -Timestamp $when
        Split-Path -Path $first -Leaf | Should -Be 'FolderAclBackup_20260102-030405'
        Split-Path -Path $second -Leaf | Should -Be 'FolderAclBackup_20260102-030405-2'
    }
}

Describe 'Invoke-FolderAclBackup (Get-Acl and icacls mocked)' {
    BeforeAll {
        $root = Join-Path -Path $TestDrive -ChildPath 'home'
        foreach ($u in @('alex.example', 'sam.sample', 'taylor.test')) { $null = New-Item -ItemType Directory -Path (Join-Path -Path $root -ChildPath $u) -Force }
        $backups = Join-Path -Path $TestDrive -ChildPath 'backups'
    }

    BeforeEach {
        Mock Get-Acl { New-TestAcl -Ace @((New-TestAce -Identity 'CORP\alex.example' -Rights 'FullControl'), (New-TestAce -Identity 'BUILTIN\Users' -Inherited $true)) }
        $script:saveTargets = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-IcaclsCommand {
            $script:saveTargets.Add($ArgumentList[2])
            Set-Content -LiteralPath $ArgumentList[2] -Value 'synthetic'
            [pscustomobject]@{ ExitCode = 0; Output = '' }
        }
    }

    It 'saves each folder to its own icacls file and writes CSV backups' {
        $result = Invoke-FolderAclBackup -Path $root -BackupDirectory $backups
        $result.FolderCount | Should -Be 3
        $script:saveTargets.Count | Should -Be 3
        @($script:saveTargets | Select-Object -Unique).Count | Should -Be 3
        Should -Invoke Invoke-IcaclsCommand -Times 3 -Exactly -ParameterFilter { $ArgumentList[1] -eq '/save' -and $ArgumentList -notcontains '/T' }

        @(Import-Csv -LiteralPath $result.AclCsv).Count | Should -Be 6
        $owners = @(Import-Csv -LiteralPath $result.OwnerCsv)
        $owners.Count | Should -Be 3
        $owners[0].Sddl | Should -Not -BeNullOrEmpty
        $manifest = @(Import-Csv -LiteralPath $result.Manifest)
        $manifest[0].RestoreCommand | Should -BeLike 'icacls "*" /restore "*0001_alex.example.icacls.txt" /C'
    }

    It 'adds /T with -Recurse and skips icacls with -Format Csv' {
        $null = Invoke-FolderAclBackup -Path $root -BackupDirectory $backups -Recurse -Format Icacls
        Should -Invoke Invoke-IcaclsCommand -Times 3 -Exactly -ParameterFilter { $ArgumentList -contains '/T' }
        $csvOnly = Invoke-FolderAclBackup -Path $root -BackupDirectory $backups -Format Csv
        $csvOnly.Manifest | Should -BeNullOrEmpty
        Should -Invoke Invoke-IcaclsCommand -Times 3 -Exactly
    }

    It 'writes nothing under -WhatIf' {
        $whatIfDir = Join-Path -Path $TestDrive -ChildPath 'whatif'
        Invoke-FolderAclBackup -Path $root -BackupDirectory $whatIfDir -WhatIf | Should -BeNullOrEmpty
        Test-Path -LiteralPath $whatIfDir | Should -BeFalse
        Should -Invoke Invoke-IcaclsCommand -Times 0 -Exactly
    }
}
