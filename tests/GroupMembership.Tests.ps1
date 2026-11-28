[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables set in Pester BeforeAll blocks are used in It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub functions declare parameters only so Pester can mock them.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Windows-only cmdlets are stubbed so they can be mocked on Linux.')]
param()

BeforeAll {
    function Get-ADUser { [CmdletBinding()] param($Identity, [string]$Server, [string[]]$Properties) }
    function Get-ADGroup { [CmdletBinding()] param([string]$LDAPFilter, [string]$Server, [string[]]$Properties) }
    function Get-ADGroupMember { [CmdletBinding()] param($Identity, [switch]$Recursive, [string]$Server) }
    function Add-ADGroupMember { [CmdletBinding()] param($Identity, $Members, [string]$Server) }
    function Get-ADDomainController { [CmdletBinding()] param($Filter) }
    Set-StrictMode -Version Latest
}

Describe 'Copy-UserGroupMembership' {
    BeforeAll {
        . (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/permissions/Copy-UserGroupMembership.ps1') -SourceUser 'a' -TargetUser 'b'
        $script:SourceDn = 'CN=Example\, Alex,OU=Staff,DC=corp,DC=example,DC=com'
        $script:TargetDn = 'CN=Sample\, Sam,OU=Staff,DC=corp,DC=example,DC=com'
    }

    BeforeEach {
        Mock Get-ADUser { [pscustomobject]@{ DistinguishedName = $script:SourceDn; SamAccountName = 'alex.example' } } -ParameterFilter { $Identity -eq 'alex.example' }
        Mock Get-ADUser { [pscustomobject]@{ DistinguishedName = $script:TargetDn; SamAccountName = 'sam.sample' } } -ParameterFilter { $Identity -eq 'sam.sample' }
        Mock Get-ADGroup {
            @(
                [pscustomobject]@{ Name = 'ACL-Projects-Modify'; DistinguishedName = 'CN=ACL-Projects-Modify,OU=G,DC=corp,DC=example,DC=com' },
                [pscustomobject]@{ Name = 'ACL-Finance-Read'; DistinguishedName = 'CN=ACL-Finance-Read,OU=G,DC=corp,DC=example,DC=com' },
                [pscustomobject]@{ Name = 'ACL-Projects-Full'; DistinguishedName = 'CN=ACL-Projects-Full,OU=G,DC=corp,DC=example,DC=com' },
                [pscustomobject]@{ Name = 'VPN-Users'; DistinguishedName = 'CN=VPN-Users,OU=G,DC=corp,DC=example,DC=com' },
                [pscustomobject]@{ Name = 'Archive-Reader'; DistinguishedName = 'CN=Archive-Reader,OU=G,DC=corp,DC=example,DC=com' },
                [pscustomobject]@{ Name = 'Domain Admins'; DistinguishedName = 'CN=Domain Admins,CN=Users,DC=corp,DC=example,DC=com'; adminCount = 1 }
            )
        } -ParameterFilter { $LDAPFilter -like '*Alex*' }
        Mock Get-ADGroup { @([pscustomobject]@{ Name = 'ACL-Finance-Read'; DistinguishedName = 'CN=ACL-Finance-Read,OU=G,DC=corp,DC=example,DC=com' }) } -ParameterFilter { $LDAPFilter -like '*Sam*' }
        Mock Add-ADGroupMember { }
    }

    It 'escapes the DN in the member filter' {
        $null = Get-DirectGroupOfMember -DistinguishedName $script:SourceDn
        Should -Invoke Get-ADGroup -Times 1 -Exactly -ParameterFilter { $LDAPFilter -eq '(member=CN=Example\5c, Alex,OU=Staff,DC=corp,DC=example,DC=com)' -and $Properties -contains 'adminCount' }
    }

    It 'plans only groups matching the anchored default pattern and flags existing memberships' {
        $results = @(Invoke-UserGroupMembershipCopy -SourceUser 'alex.example' -TargetUser 'sam.sample' -WarningAction SilentlyContinue)
        $results.Group | Should -Be @('ACL-Finance-Read', 'ACL-Projects-Modify')
        $results.Status | Should -Be @('AlreadyMember', 'Planned')
        Should -Invoke Add-ADGroupMember -Times 0 -Exactly
    }

    It 'adds the missing memberships with -Apply' {
        $results = @(Invoke-UserGroupMembershipCopy -SourceUser 'alex.example' -TargetUser 'sam.sample' -GroupNamePattern '^ACL-.+-(Read|Modify|Full)$' -Apply)
        @($results | Where-Object Status -EQ 'Added').Group | Should -Be @('ACL-Projects-Full', 'ACL-Projects-Modify')
        Should -Invoke Add-ADGroupMember -Times 2 -Exactly -ParameterFilter { $Members -eq $script:TargetDn }
    }

    It 'copies every group with -AllGroups but still skips protected groups' {
        $results = @(Invoke-UserGroupMembershipCopy -SourceUser 'alex.example' -TargetUser 'sam.sample' -AllGroups -Apply)
        ($results | Where-Object Group -EQ 'VPN-Users').Status | Should -Be 'Added'
        ($results | Where-Object Group -EQ 'Domain Admins').Status | Should -Be 'SkippedProtected'
        Should -Invoke Add-ADGroupMember -Times 0 -Exactly -ParameterFilter { $Identity -like 'CN=Domain Admins*' }
    }

    It 'copies protected groups only with -IncludeProtectedGroups' {
        $plan = @(Get-GroupMembershipPlan -SourceGroup @([pscustomobject]@{ Name = 'Domain Admins'; DistinguishedName = 'CN=DA'; adminCount = 1 }) -TargetGroup @() -AllGroups -IncludeProtectedGroups)
        $plan[0].Protected | Should -BeFalse
    }

    It 'refuses to copy a user onto itself' {
        { Invoke-UserGroupMembershipCopy -SourceUser 'alex.example' -TargetUser 'alex.example' -WarningAction SilentlyContinue } | Should -Throw '*same user*'
    }
}

Describe 'Add-GroupMemberWithExclusion' {
    BeforeAll {
        . (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/permissions/Add-GroupMemberWithExclusion.ps1') -SourceGroup 'a' -TargetGroup 'b'
        function Get-TestMember { param($Sam, $Class = 'user') [pscustomobject]@{ SamAccountName = $Sam; DistinguishedName = "CN=$Sam,DC=corp,DC=example,DC=com"; objectClass = $Class } }
    }

    BeforeEach {
        Mock Get-ADGroupMember { @((Get-TestMember 'alex'), (Get-TestMember 'sam'), (Get-TestMember 'taylor'), (Get-TestMember 'nested' 'group'), (Get-TestMember 'pc01' 'computer')) } -ParameterFilter { $Identity -eq 'Staff-All' }
        Mock Get-ADGroupMember { @(Get-TestMember 'sam') } -ParameterFilter { $Identity -eq 'Staff-Contractors' }
        Mock Get-ADGroupMember { @(Get-TestMember 'taylor') } -ParameterFilter { $Identity -eq 'ACL-Projects-Read' }
        Mock Add-ADGroupMember { }
    }

    It 'classifies members and reads the exclusion group only once' {
        $results = @(Invoke-GroupMemberCopy -SourceGroup 'Staff-All' -TargetGroup 'ACL-Projects-Read' -ExcludeGroup 'Staff-Contractors' -WarningAction SilentlyContinue)
        ($results | Where-Object SamAccountName -EQ 'alex').Status | Should -Be 'Planned'
        ($results | Where-Object SamAccountName -EQ 'sam').Status | Should -Be 'Excluded'
        ($results | Where-Object SamAccountName -EQ 'taylor').Status | Should -Be 'AlreadyMember'
        ($results | Where-Object SamAccountName -EQ 'pc01').Status | Should -Be 'WrongClass'
        Should -Invoke Get-ADGroupMember -Times 1 -Exactly -ParameterFilter { $Identity -eq 'Staff-Contractors' -and $Recursive }
        Should -Invoke Add-ADGroupMember -Times 0 -Exactly
    }

    It 'adds only the planned members with -Apply' {
        $null = Invoke-GroupMemberCopy -SourceGroup 'Staff-All' -TargetGroup 'ACL-Projects-Read' -ExcludeGroup 'Staff-Contractors' -Apply
        Should -Invoke Add-ADGroupMember -Times 1 -Exactly -ParameterFilter { $Members -eq 'CN=alex,DC=corp,DC=example,DC=com' }
    }

    It 'deduplicates members in the plan' {
        $set = [System.Collections.Generic.HashSet[string]]::new()
        $plan = @(Get-MembershipAdditionPlan -Member @((Get-TestMember 'alex'), (Get-TestMember 'alex')) -ExcludedDn $set -ExistingDn $set)
        $plan.Count | Should -Be 1
    }
}

Describe 'Get-UserGroupMembershipByDC' {
    BeforeAll {
        . (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/permissions/Get-UserGroupMembershipByDC.ps1') -Identity 'a'
    }

    It 'flags DCs that differ from the majority and records errors' {
        Mock Get-ADDomainController { @([pscustomobject]@{ HostName = 'dc1.corp.example.com' }, [pscustomobject]@{ HostName = 'dc2.corp.example.com' }, [pscustomobject]@{ HostName = 'dc3.corp.example.com' }, [pscustomobject]@{ HostName = 'dc4.corp.example.com' }) }
        Mock Get-ADUser { [pscustomobject]@{ MemberOf = @('CN=G1', 'CN=G2') } }
        Mock Get-ADUser { [pscustomobject]@{ MemberOf = @('CN=G1') } } -ParameterFilter { $Server -eq 'dc3.corp.example.com' }
        Mock Get-ADUser { throw 'Server unavailable' } -ParameterFilter { $Server -eq 'dc4.corp.example.com' }
        $results = @(Invoke-MembershipComparison -Identity 'alex.example')
        $results.Count | Should -Be 4
        $results[0].Consistent | Should -BeTrue
        $results[2].Consistent | Should -BeFalse
        $results[2].Missing | Should -Be 'CN=G2'
        $results[3].Error | Should -Be 'Server unavailable'
    }
}
