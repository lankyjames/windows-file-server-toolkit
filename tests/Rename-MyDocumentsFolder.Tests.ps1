[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables set in Pester BeforeAll blocks are used in It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub functions declare parameters only so Pester can mock them.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Windows-only cmdlets are stubbed so they can be mocked on Linux.')]
param()

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/migration/Rename-MyDocumentsFolder.ps1') -Path $PSScriptRoot
    Set-StrictMode -Version Latest
}

Describe 'Invoke-MyDocumentsRename (real temp folders)' {
    BeforeEach {
        $root = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path -Path $root -ChildPath 'alex.example/My Documents') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path -Path $root -ChildPath 'sam.sample/My Documents') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path -Path $root -ChildPath 'sam.sample/Documents') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path -Path $root -ChildPath 'taylor.test/Desktop') -Force
    }

    It 'previews by default without renaming' {
        $results = @(Invoke-MyDocumentsRename -Path $root -WarningAction SilentlyContinue)
        $results.Count | Should -Be 2
        ($results | Where-Object User -EQ 'alex.example').Status | Should -Be 'Planned'
        ($results | Where-Object User -EQ 'sam.sample').Status | Should -Be 'Skipped'
        Test-Path -LiteralPath (Join-Path -Path $root -ChildPath 'alex.example/My Documents') | Should -BeTrue
    }

    It 'renames with -Apply and never merges into an existing Documents folder' {
        $results = @(Invoke-MyDocumentsRename -Path $root -Apply)
        ($results | Where-Object User -EQ 'alex.example').Status | Should -Be 'Renamed'
        Test-Path -LiteralPath (Join-Path -Path $root -ChildPath 'alex.example/Documents') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path -Path $root -ChildPath 'alex.example/My Documents') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path -Path $root -ChildPath 'sam.sample/My Documents') | Should -BeTrue
    }

    It 'renames nothing under -WhatIf' {
        $results = @(Invoke-MyDocumentsRename -Path $root -Apply -WhatIf)
        ($results | Where-Object User -EQ 'alex.example').Status | Should -Be 'Skipped'
        Test-Path -LiteralPath (Join-Path -Path $root -ChildPath 'alex.example/My Documents') | Should -BeTrue
    }
}
