[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables set in Pester BeforeAll blocks are used in It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub functions declare parameters only so Pester can mock them.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Windows-only cmdlets are stubbed so they can be mocked on Linux.')]
param()

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/permissions/Restore-FolderOwner.ps1') -BackupFile $PSCommandPath
    Set-StrictMode -Version Latest
}

Describe 'Get-OwnerBackupEntry' {
    It 'accepts FolderPath or Path columns' {
        $rows = @(
            [pscustomobject]@{ FolderPath = 'D:\Users\a'; Owner = 'CORP\a' },
            [pscustomobject]@{ Path = 'D:\Users\b'; Owner = 'CORP\b' }
        )
        $entries = @(Get-OwnerBackupEntry -Row $rows)
        $entries.Path | Should -Be @('D:\Users\a', 'D:\Users\b')
    }

    It 'rejects files without a path column' {
        { Get-OwnerBackupEntry -Row @([pscustomobject]@{ Owner = 'x' }) } | Should -Throw '*FolderPath or Path*'
    }
}

Describe 'Invoke-FolderOwnerRestore' {
    BeforeAll {
        $existing = Join-Path -Path $TestDrive -ChildPath 'alex.example'
        $null = New-Item -ItemType Directory -Path $existing -Force
        $csv = Join-Path -Path $TestDrive -ChildPath 'folder-owner.csv'
        @(
            [pscustomobject]@{ FolderPath = $existing; Owner = 'CORP\alex.example' },
            [pscustomobject]@{ FolderPath = (Join-Path -Path $TestDrive -ChildPath 'missing'); Owner = 'CORP\x' },
            [pscustomobject]@{ FolderPath = $existing; Owner = 'ERROR: access denied' }
        ) | Export-Csv -LiteralPath $csv -NoTypeInformation
    }

    BeforeEach { Mock Invoke-IcaclsCommand { [pscustomobject]@{ ExitCode = 0; Output = '' } } }

    It 'previews by default' {
        $results = @(Invoke-FolderOwnerRestore -BackupFile $csv -WarningAction SilentlyContinue)
        $results.Status | Should -Be @('Preview', 'Skipped', 'Skipped')
        Should -Invoke Invoke-IcaclsCommand -Times 0 -Exactly
    }

    It 'restores with -Apply' {
        $results = @(Invoke-FolderOwnerRestore -BackupFile $csv -Apply)
        $results[0].Status | Should -Be 'Restored'
        Should -Invoke Invoke-IcaclsCommand -Times 1 -Exactly -ParameterFilter { $ArgumentList[1] -eq '/setowner' -and $ArgumentList[2] -eq 'CORP\alex.example' }
    }
}
