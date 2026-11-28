[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables set in Pester BeforeAll blocks are used in It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub functions declare parameters only so Pester can mock them.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Windows-only cmdlets are stubbed so they can be mocked on Linux.')]
param()

BeforeAll {
    function Get-ADObject { [CmdletBinding()] param([string]$LDAPFilter, [string]$Server) }
    function Get-ADGroup { [CmdletBinding()] param([string]$LDAPFilter, [string]$Server) }
    function New-ADGroup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test stub for mocking')]
        [CmdletBinding()]
        param($Name, $SamAccountName, $GroupCategory, $GroupScope, $Path, $DisplayName, $Description, $Server)
    }
    . (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/permissions/New-FolderAccessGroup.ps1') -FolderName 'x' -OrganizationalUnit 'OU=Groups,DC=corp,DC=example,DC=com'
    Set-StrictMode -Version Latest
    $script:Ou = 'OU=File Share Groups,OU=Groups,DC=corp,DC=example,DC=com'
}

Describe 'Group naming' {
    It 'joins prefix, folder and suffix' {
        Get-AccessGroupName -Prefix 'ACL' -FolderName 'Projects' -Suffix 'Read' | Should -Be 'ACL-Projects-Read'
        Get-AccessGroupName -FolderName 'Projects' -Suffix 'Read' -Separator '_' | Should -Be 'Projects_Read'
    }

    It 'escapes LDAP filter values' {
        ConvertTo-LdapFilterValue -Value 'a*b(c)\d' | Should -Be 'a\2ab\28c\29\5cd'
    }
}

Describe 'sAMAccountName truncation and uniqueness' {
    It 'removes characters that are not allowed' {
        ConvertTo-SamAccountNameBase -Name 'ACL-R&D [Lab]: A/B.' | Should -Be 'ACL-R&DLabAB'
    }

    It 'keeps short names and truncates long ones to 20 characters' {
        Get-TruncatedSamAccountName -Name 'ACL-Short-Read' | Should -Be 'ACL-Short-Read'
        $long = Get-TruncatedSamAccountName -Name 'ACL-EngineeringArchive-Read'
        $long | Should -Be 'ACL-EngineeringArchi'
        $long.Length | Should -Be 20
    }

    It 'makes room for a numeric suffix within 20 characters' {
        $value = Get-TruncatedSamAccountName -Name 'ACL-EngineeringArchive-Read' -Suffix '-01'
        $value | Should -Be 'ACL-EngineeringAr-01'
        $value.Length | Should -Be 20
    }

    It 'returns the truncated name when it is free' {
        Mock Test-SamAccountNameInUse { $false }
        Get-UniqueSamAccountName -Name 'ACL-EngineeringArchive-Read' | Should -Be 'ACL-EngineeringArchi'
    }

    It 'appends -01, -02 ... while names are taken in the directory' {
        Mock Test-SamAccountNameInUse { $SamAccountName -in @('ACL-EngineeringArchi', 'ACL-EngineeringAr-01') }
        Get-UniqueSamAccountName -Name 'ACL-EngineeringArchive-Read' | Should -Be 'ACL-EngineeringAr-02'
    }

    It 'does not reuse a name reserved earlier in the same run' {
        Mock Test-SamAccountNameInUse { $false }
        $reserved = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $first = Get-UniqueSamAccountName -Name 'ACL-EngineeringArchive-Read' -Reserved $reserved
        $second = Get-UniqueSamAccountName -Name 'ACL-EngineeringArchive-Modify' -Reserved $reserved
        $first | Should -Be 'ACL-EngineeringArchi'
        $second | Should -Be 'ACL-EngineeringAr-01'
    }

    It 'queries the directory with an escaped filter' {
        Mock Get-ADObject { $null }
        $null = Test-SamAccountNameInUse -SamAccountName 'a*b'
        Should -Invoke Get-ADObject -Times 1 -Exactly -ParameterFilter { $LDAPFilter -eq '(sAMAccountName=a\2ab)' }
    }

    It 'throws when all 99 suffixes are taken' {
        Mock Test-SamAccountNameInUse { $true }
        { Get-UniqueSamAccountName -Name 'ACL-Busy-Read' } | Should -Throw '*99 attempts*'
    }
}

Describe 'Invoke-FolderAccessGroupCreation' {
    BeforeEach {
        Mock Get-ADObject { $null }
        Mock Get-ADGroup { $null }
        Mock Get-ADGroup { [pscustomobject]@{ Name = 'ACL-Finance-Read'; SamAccountName = 'ACL-Finance-Read' } } -ParameterFilter { $LDAPFilter -eq '(name=ACL-Finance-Read)' }
        Mock New-ADGroup { }
    }

    It 'uses the neutral default prefix and suffixes and creates nothing in preview' {
        $results = @(Invoke-FolderAccessGroupCreation -FolderName 'Projects', 'Finance' -OrganizationalUnit $script:Ou)
        $results.Count | Should -Be 6
        $results[0..2].Name | Should -Be @('ACL-Projects-Read', 'ACL-Projects-Modify', 'ACL-Projects-Full')
        @($results | Where-Object Status -EQ 'Planned').Count | Should -Be 5
        ($results | Where-Object Name -EQ 'ACL-Finance-Read').Status | Should -Be 'Exists'
        Should -Invoke New-ADGroup -Times 0 -Exactly
    }

    It 'honours a custom prefix, suffixes and separator' {
        $results = @(Invoke-FolderAccessGroupCreation -FolderName 'Projects' -OrganizationalUnit $script:Ou -Prefix 'Share' -Suffix 'ReadOnly', 'Change' -Separator '_')
        $results.Name | Should -Be @('Share_Projects_ReadOnly', 'Share_Projects_Change')
        $noPrefix = @(Invoke-FolderAccessGroupCreation -FolderName 'Projects' -OrganizationalUnit $script:Ou -Prefix '' -Suffix 'R')
        $noPrefix.Name | Should -Be 'Projects-R'
    }

    It 'creates missing groups with -Apply using the computed sAMAccountName' {
        $results = @(Invoke-FolderAccessGroupCreation -FolderName 'EngineeringArchive' -OrganizationalUnit $script:Ou -Suffix 'Read', 'Modify' -Apply)
        $results.Status | Should -Be @('Created', 'Created')
        $results[0].SamAccountName | Should -Be 'ACL-EngineeringArchi'
        $results[1].SamAccountName | Should -Be 'ACL-EngineeringAr-01'
        Should -Invoke New-ADGroup -Times 1 -Exactly -ParameterFilter { $Name -eq 'ACL-EngineeringArchive-Modify' -and $SamAccountName -eq 'ACL-EngineeringAr-01' -and $GroupScope -eq 'DomainLocal' -and $Path -eq $script:Ou }
    }

    It 'reports failures without stopping the run' {
        Mock New-ADGroup { throw 'Access is denied' } -ParameterFilter { $Name -eq 'ACL-Projects-Full' }
        $results = @(Invoke-FolderAccessGroupCreation -FolderName 'Projects' -OrganizationalUnit $script:Ou -Apply -WarningAction SilentlyContinue)
        ($results | Where-Object Name -EQ 'ACL-Projects-Full').Status | Should -Be 'Failed'
        @($results | Where-Object Status -EQ 'Created').Count | Should -Be 2
    }
}
