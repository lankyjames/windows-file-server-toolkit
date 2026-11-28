[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables set in Pester BeforeAll blocks are used in It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub functions declare parameters only so Pester can mock them.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Windows-only cmdlets are stubbed so they can be mocked on Linux.')]
param()

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    . (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/permissions/Repair-HomeFolderAcl.ps1') -Path $PSScriptRoot -Domain 'CORP'
    Set-StrictMode -Version Latest

    if (-not (Get-Command -Name Get-Acl -ErrorAction SilentlyContinue)) {
        function Get-Acl { [CmdletBinding()] param([string]$LiteralPath) }
    }
    if (-not (Get-Command -Name Set-Acl -ErrorAction SilentlyContinue)) {
        function Set-Acl { [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test stub for mocking')] [CmdletBinding()] param([string]$LiteralPath, [object]$AclObject) }
    }

    function Get-TestEntry {
        param([string]$Identity, [string]$Sid, [string]$Rights = 'Modify', [string]$Type = 'Allow')
        [pscustomobject]@{ Identity = $Identity; Sid = $Sid; Rights = $Rights; AccessType = $Type; IsInherited = $true }
    }
    $script:UsersSid = 'S-1-5-32-545'
    $script:Targets = @([pscustomobject]@{ Name = 'BUILTIN\Users'; Sid = $script:UsersSid }, [pscustomobject]@{ Name = 'CORP\former.admin'; Sid = $null })
}

Describe 'Get-HomeFolderAclPlan (remediation decisions)' {
    It 'plans the full remediation for a typical inherited folder' {
        $entries = @(
            (Get-TestEntry -Identity 'BUILTIN\Users' -Sid $script:UsersSid -Rights 'ReadAndExecute'),
            (Get-TestEntry -Identity 'CORP\former.admin' -Rights 'FullControl'),
            (Get-TestEntry -Identity 'NT AUTHORITY\SYSTEM' -Sid 'S-1-5-18' -Rights 'FullControl')
        )
        $plan = Get-HomeFolderAclPlan -FolderPath 'D:\Users\alex.example' -UserPrincipal 'CORP\alex.example' -UserSid 'S-1-5-21-1-2-3-1001' -AceEntry $entries -RemoveTarget $script:Targets
        $plan.DisableInheritance | Should -BeTrue
        $plan.RemoveIdentity | Should -Be @('BUILTIN\Users', 'CORP\former.admin')
        $plan.GrantFullControl | Should -BeTrue
        $plan.SetOwner | Should -BeTrue
        $plan.ResetChildInheritance | Should -BeTrue
        $plan.HasChanges | Should -BeTrue
        $plan.Actions | Should -Contain 'Grant FullControl to CORP\alex.example'
    }

    It 'matches removal targets by SID when the displayed name differs' {
        $entries = @(Get-TestEntry -Identity 'SERVER01\Users' -Sid $script:UsersSid)
        $plan = Get-HomeFolderAclPlan -FolderPath 'X' -UserPrincipal 'CORP\u' -UserSid 'S-1-5-21-9' -AceEntry $entries -RemoveTarget $script:Targets
        $plan.RemoveIdentity | Should -Be @('BUILTIN\Users')
    }

    It 'does not grant again when the user already has FullControl' {
        $entries = @(Get-TestEntry -Identity 'CORP\alex.example' -Sid 'S-1-5-21-1' -Rights 'FullControl')
        $plan = Get-HomeFolderAclPlan -FolderPath 'X' -UserPrincipal 'CORP\alex.example' -UserSid 'S-1-5-21-1' -AceEntry $entries -AccessRulesProtected $true -RemoveTarget $script:Targets
        $plan.GrantFullControl | Should -BeFalse
        $plan.DisableInheritance | Should -BeFalse
        $plan.RemoveIdentity.Count | Should -Be 0
    }

    It 'still cleans up but skips grant and owner change when the user does not resolve' {
        $entries = @(Get-TestEntry -Identity 'BUILTIN\Users' -Sid $script:UsersSid)
        $plan = Get-HomeFolderAclPlan -FolderPath 'X' -UserPrincipal 'CORP\gone.user' -UserSid $null -AceEntry $entries -RemoveTarget $script:Targets
        $plan.UserResolved | Should -BeFalse
        $plan.RemoveIdentity | Should -Be @('BUILTIN\Users')
        $plan.GrantFullControl | Should -BeFalse
        $plan.SetOwner | Should -BeFalse
        $plan.DisableInheritance | Should -BeTrue
        ($plan.Actions -join ';') | Should -Match 'did not resolve'
    }

    It 'never removes the folder user even if listed as a target' {
        $entries = @(Get-TestEntry -Identity 'CORP\alex.example' -Sid 'S-1-5-21-1' -Rights 'FullControl')
        $targets = @([pscustomobject]@{ Name = 'CORP\alex.example'; Sid = 'S-1-5-21-1' })
        $plan = Get-HomeFolderAclPlan -FolderPath 'X' -UserPrincipal 'CORP\alex.example' -UserSid 'S-1-5-21-1' -AceEntry $entries -RemoveTarget $targets -WarningAction SilentlyContinue
        $plan.RemoveIdentity.Count | Should -Be 0
    }

    It 'honours -SkipChildReset and -SkipOwnerChange' {
        $plan = Get-HomeFolderAclPlan -FolderPath 'X' -UserPrincipal 'CORP\u' -UserSid 'S-1-5-21-1' -AceEntry @(Get-TestEntry -Identity 'CORP\u' -Sid 'S-1-5-21-1' -Rights 'FullControl') -AccessRulesProtected $true -SkipChildReset -SkipOwnerChange
        $plan.ResetChildInheritance | Should -BeFalse
        $plan.SetOwner | Should -BeFalse
        $plan.HasChanges | Should -BeFalse
    }
}

Describe 'Test-AceEntryMatch' {
    It 'matches by name case-insensitively or by SID' {
        $e = Get-TestEntry -Identity 'BUILTIN\Users' -Sid 'S-1-5-32-545'
        Test-AceEntryMatch -Entry $e -Name 'builtin\users' -Sid $null | Should -BeTrue
        Test-AceEntryMatch -Entry $e -Name 'Other\Name' -Sid 'S-1-5-32-545' | Should -BeTrue
        Test-AceEntryMatch -Entry $e -Name 'Other\Name' -Sid 'S-1-5-18' | Should -BeFalse
    }
}

Describe 'Invoke-HomeFolderAclRepair' {
    BeforeAll {
        $root = Join-Path -Path $TestDrive -ChildPath 'users'
        foreach ($u in @('alex.example', 'sam.sample')) { $null = New-Item -ItemType Directory -Path (Join-Path -Path $root -ChildPath $u) -Force }
    }

    BeforeEach {
        Mock Get-Acl { New-TestAcl -Ace @((New-TestAce -Identity 'BUILTIN\Users' -Inherited $true), (New-TestAce -Identity 'CORP\former.admin')) }
        Mock Set-Acl { }
        Mock Invoke-IcaclsCommand { [pscustomobject]@{ ExitCode = 0; Output = '' } }
        Mock Set-HomeFolderAcl { [pscustomobject]@{ BeforeSddl = 'before'; AfterSddl = 'after'; Warnings = @() } }
        Mock Resolve-AccountSid { 'S-1-5-21-1-2-3-1001' } -ParameterFilter { $Identity -like 'CORP\*' }
        Mock Resolve-AccountSid { $null }
        Mock Get-AccountType { 'User' }
    }

    It 'defaults to preview and changes nothing' {
        $results = @(Invoke-HomeFolderAclRepair -Path $root -Domain 'CORP' -RemoveIdentity 'BUILTIN\Users', 'CORP\former.admin' -WarningAction SilentlyContinue)
        $results.Count | Should -Be 2
        $results.Status | Should -Be @('Preview', 'Preview')
        $results[0].Mode | Should -Be 'Preview'
        $results[0].UserPrincipal | Should -Be 'CORP\alex.example'
        $results[0].Actions | Should -Match 'Remove 1 entry for BUILTIN\\Users'
        $results[0].BeforeSddl | Should -Not -BeNullOrEmpty
        Should -Invoke Set-HomeFolderAcl -Times 0 -Exactly
        Should -Invoke Set-Acl -Times 0 -Exactly
        Should -Invoke Invoke-IcaclsCommand -Times 0 -Exactly
    }

    It 'writes the preview plan to a CSV log' {
        $log = Join-Path -Path $TestDrive -ChildPath 'preview.csv'
        $null = Invoke-HomeFolderAclRepair -Path $root -Domain 'CORP' -LogPath $log -WarningAction SilentlyContinue
        $rows = @(Import-Csv -LiteralPath $log)
        $rows.Count | Should -Be 2
        $rows[0].Status | Should -Be 'Preview'
    }

    It 'applies only with -Apply, and honours -FolderName and -AccountMap' {
        $results = @(Invoke-HomeFolderAclRepair -Path $root -Domain 'CORP' -FolderName 'sam.sample' -AccountMap @{ 'sam.sample' = 'CORP\s.sample' } -Apply)
        $results.Count | Should -Be 1
        $results[0].UserPrincipal | Should -Be 'CORP\s.sample'
        $results[0].Status | Should -Be 'Applied'
        $results[0].AfterSddl | Should -Be 'after'
        Should -Invoke Set-HomeFolderAcl -Times 1 -Exactly
    }

    It 'reports a folder as Skipped when -WhatIf is combined with -Apply' {
        Mock Set-HomeFolderAcl { }
        $results = @(Invoke-HomeFolderAclRepair -Path $root -Domain 'CORP' -FolderName 'alex.example' -Apply -WhatIf)
        $results[0].Status | Should -Be 'Skipped'
    }

    It 'skips folders whose account does not resolve, even with -Apply' {
        Mock Resolve-AccountSid { $null } -ParameterFilter { $Identity -eq 'CORP\sam.sample' }
        $results = @(Invoke-HomeFolderAclRepair -Path $root -Domain 'CORP' -Apply -WarningAction SilentlyContinue)
        ($results | Where-Object UserPrincipal -EQ 'CORP\sam.sample').Status | Should -Be 'Skipped'
        ($results | Where-Object UserPrincipal -EQ 'CORP\sam.sample').Message | Should -Match 'CleanUnresolved'
        Should -Invoke Set-HomeFolderAcl -Times 1 -Exactly
        Should -Invoke Get-Acl -Times 0 -Exactly -ParameterFilter { $LiteralPath -like '*sam.sample' }
    }

    It 'cleans unresolved folders only with -CleanUnresolved, without grant or owner change' {
        Mock Resolve-AccountSid { $null } -ParameterFilter { $Identity -eq 'CORP\sam.sample' }
        $results = @(Invoke-HomeFolderAclRepair -Path $root -Domain 'CORP' -FolderName 'sam.sample' -CleanUnresolved -WarningAction SilentlyContinue)
        $results[0].Status | Should -Be 'Preview'
        $results[0].Actions | Should -Match 'Skip FullControl grant and owner change'
        $results[0].Actions | Should -Not -Match 'Set owner'
    }

    It 'skips folders whose name resolves to a group or a well-known account' {
        Mock Get-AccountType { 'Group' } -ParameterFilter { $Sid -eq 'S-1-5-21-1-2-3-1001' }
        $results = @(Invoke-HomeFolderAclRepair -Path $root -Domain 'CORP' -Apply -WarningAction SilentlyContinue)
        $results.Status | Should -Be @('Skipped', 'Skipped')
        $results[0].Message | Should -Match 'Group account, not a user'
        Should -Invoke Set-HomeFolderAcl -Times 0 -Exactly
    }

    It 'refuses to remove SYSTEM or Administrators' {
        { Invoke-HomeFolderAclRepair -Path $root -Domain 'CORP' -RemoveIdentity 'BUILTIN\Administrators' -WarningAction SilentlyContinue } | Should -Throw '*Refusing to remove*'
        Mock Resolve-AccountSid { 'S-1-5-18' } -ParameterFilter { $Identity -eq 'LOCALSYS' }
        { Invoke-HomeFolderAclRepair -Path $root -Domain 'CORP' -RemoveIdentity 'LOCALSYS' -WarningAction SilentlyContinue } | Should -Throw '*Refusing to remove*'
    }
}

Describe 'Account safety helpers' {
    It 'classifies SIDs outside the domain account range as well-known without a lookup' {
        Get-AccountType -Sid 'S-1-5-32-545' | Should -Be 'WellKnown'
        Get-AccountType -Sid 'S-1-5-21-1-2-3-513' | Should -Be 'WellKnown'
    }

    It 'decides folder eligibility' {
        (Get-FolderEligibility -UserPrincipal 'CORP\u' -UserResolved $true -AccountType 'User').Process | Should -BeTrue
        (Get-FolderEligibility -UserPrincipal 'CORP\u' -UserResolved $true -AccountType 'Unknown').Process | Should -BeFalse
        (Get-FolderEligibility -UserPrincipal 'CORP\u' -UserResolved $true -AccountType 'Unknown' -SkipAccountTypeCheck).Process | Should -BeTrue
        (Get-FolderEligibility -UserPrincipal 'CORP\u' -UserResolved $false).Process | Should -BeFalse
        $cleanup = Get-FolderEligibility -UserPrincipal 'CORP\u' -UserResolved $false -CleanUnresolved
        $cleanup.Process | Should -BeTrue
        $cleanup.CleanupOnly | Should -BeTrue
    }

    It 'recognises protected identities by name or SID' {
        Test-ProtectedIdentity -Name 'nt authority\system' -Sid $null | Should -BeTrue
        Test-ProtectedIdentity -Name 'Other' -Sid 'S-1-5-32-544' | Should -BeTrue
        Test-ProtectedIdentity -Name 'BUILTIN\Users' -Sid 'S-1-5-32-545' | Should -BeFalse
    }
}

Describe 'Set-HomeFolderAcl' {
    It 'does nothing under -WhatIf' {
        Mock Get-Acl { New-TestAcl }
        Mock Set-Acl { }
        Mock Invoke-IcaclsCommand { [pscustomobject]@{ ExitCode = 0; Output = '' } }
        $plan = Get-HomeFolderAclPlan -FolderPath 'D:\Users\u' -UserPrincipal 'CORP\u' -UserSid 'S-1-5-21-1' -AceEntry @() -RemoveTarget @()
        Set-HomeFolderAcl -Plan $plan -WhatIf | Should -BeNullOrEmpty
        Should -Invoke Get-Acl -Times 0 -Exactly
        Should -Invoke Set-Acl -Times 0 -Exactly
        Should -Invoke Invoke-IcaclsCommand -Times 0 -Exactly
    }
}
