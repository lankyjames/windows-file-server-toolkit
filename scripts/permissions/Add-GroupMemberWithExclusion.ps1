#Requires -Version 5.1
<#
.SYNOPSIS
    Adds the members of one group to another group, skipping members of exclusion groups.
    Preview by default.

.DESCRIPTION
    Reads the members of -SourceGroup (optionally recursively), removes every object that
    is a (recursive) member of any -ExcludeGroup, removes objects already in -TargetGroup,
    and adds the rest to -TargetGroup.

    The exclusion list and the existing target membership are each read once and kept in
    a hash set, so large source groups do not trigger one directory query per member.

    By default only user objects are added. Use -ObjectClass to change that.

    Without -Apply the script only lists the planned additions.

.PARAMETER SourceGroup
    Group whose members are copied.

.PARAMETER TargetGroup
    Group that receives the members.

.PARAMETER ExcludeGroup
    Groups whose (recursive) members are never added.

.PARAMETER ObjectClass
    Object classes to include. Default 'user'.

.PARAMETER Recursive
    Expand nested groups in -SourceGroup.

.PARAMETER Server
    Optional domain controller to target.

.PARAMETER Apply
    Add the members. Without this switch the script only previews.

.EXAMPLE
    .\Add-GroupMemberWithExclusion.ps1 -SourceGroup 'Staff-All' -TargetGroup 'ACL-Projects-Read' -ExcludeGroup 'Staff-Contractors'

.EXAMPLE
    .\Add-GroupMemberWithExclusion.ps1 -SourceGroup 'Staff-All' -TargetGroup 'ACL-Projects-Read' -ExcludeGroup 'Staff-Contractors' -Recursive -Apply

.NOTES
    Requires the ActiveDirectory module (RSAT). Copying a broad group (for example Domain
    Users) into a resource group grants wide access; review the preview first. Nesting the
    source group into the target group is often the better design.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$SourceGroup,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$TargetGroup,

    [AllowEmptyCollection()]
    [string[]]$ExcludeGroup = @(),

    [ValidateNotNullOrEmpty()]
    [string[]]$ObjectClass = @('user'),

    [switch]$Recursive,

    [string]$Server,

    [switch]$Apply
)

function Get-MemberDnSet {
    <#
    .SYNOPSIS
        Returns a case-insensitive set of member distinguished names for one or more groups.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.HashSet[string]])]
    param(
        [AllowEmptyCollection()][string[]]$Group = @(),
        [switch]$Recursive,
        [string]$Server
    )

    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($g in $Group) {
        $params = @{ Identity = $g; Recursive = [bool]$Recursive }
        if ($Server) { $params.Server = $Server }
        foreach ($member in @(Get-ADGroupMember @params)) { [void]$set.Add([string]$member.DistinguishedName) }
    }
    return , $set
}

function Get-MembershipAdditionPlan {
    <#
    .SYNOPSIS
        Classifies each source member as Add, Excluded, AlreadyMember or WrongClass.
        Pure function.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Member,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$ExcludedDn,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$ExistingDn,
        [string[]]$ObjectClass = @('user')
    )

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($m in $Member) {
        $dn = [string]$m.DistinguishedName
        if (-not $seen.Add($dn)) { continue }
        $decision = if ($ObjectClass -notcontains [string]$m.objectClass) { 'WrongClass' }
        elseif ($ExcludedDn.Contains($dn)) { 'Excluded' }
        elseif ($ExistingDn.Contains($dn)) { 'AlreadyMember' }
        else { 'Add' }
        [pscustomobject]@{
            SamAccountName    = [string]$m.SamAccountName
            DistinguishedName = $dn
            ObjectClass       = [string]$m.objectClass
            Decision          = $decision
        }
    }
}

function Invoke-GroupMemberCopy {
    <#
    .SYNOPSIS
        Main entry point; see the script help for parameter descriptions.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$SourceGroup,
        [Parameter(Mandatory)][string]$TargetGroup,
        [AllowEmptyCollection()][string[]]$ExcludeGroup = @(),
        [string[]]$ObjectClass = @('user'),
        [switch]$Recursive,
        [string]$Server,
        [switch]$Apply
    )

    if (-not $Apply) { Write-Warning 'Preview mode: no members will be added. Re-run with -Apply.' }
    $serverParam = @{}
    if ($Server) { $serverParam.Server = $Server }

    $sourceParams = @{ Identity = $SourceGroup; Recursive = [bool]$Recursive } + $serverParam
    $members = @(Get-ADGroupMember @sourceParams)
    $excluded = Get-MemberDnSet -Group $ExcludeGroup -Recursive -Server $Server
    $existing = Get-MemberDnSet -Group @($TargetGroup) -Server $Server
    Write-Verbose "Source members: $($members.Count); excluded: $($excluded.Count); already in target: $($existing.Count)"

    foreach ($item in @(Get-MembershipAdditionPlan -Member $members -ExcludedDn $excluded -ExistingDn $existing -ObjectClass $ObjectClass)) {
        $status = $item.Decision
        $message = ''
        if ($item.Decision -eq 'Add') {
            if (-not $Apply) {
                $status = 'Planned'
            }
            elseif ($PSCmdlet.ShouldProcess($TargetGroup, "Add $($item.SamAccountName)")) {
                try {
                    Add-ADGroupMember -Identity $TargetGroup -Members $item.DistinguishedName -ErrorAction Stop @serverParam
                    $status = 'Added'
                }
                catch {
                    $status = 'Failed'
                    $message = $_.Exception.Message
                    Write-Warning "Failed to add '$($item.SamAccountName)': $message"
                }
            }
            else {
                $status = 'Skipped'
                $message = 'Declined by -WhatIf or -Confirm'
            }
        }
        [pscustomobject]@{
            SamAccountName = $item.SamAccountName
            ObjectClass    = $item.ObjectClass
            TargetGroup    = $TargetGroup
            Status         = $status
            Message        = $message
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    try {
        if (-not (Get-Command -Name Get-ADGroupMember -ErrorAction SilentlyContinue)) {
            Import-Module -Name ActiveDirectory -ErrorAction Stop
        }
        Invoke-GroupMemberCopy @PSBoundParameters
    }
    catch {
        throw "Group member copy failed: $($_.Exception.Message)"
    }
}
