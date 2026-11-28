#Requires -Version 5.1
<#
.SYNOPSIS
    Mirrors file share access group memberships from one user to another. Preview by default.

.DESCRIPTION
    Finds the groups that list the source user in their member attribute (an LDAP
    "member=<DN>" query, which works even when the user's memberOf appears empty, for
    example when reading from a global catalog or a lagging DC), keeps the groups whose
    name matches -GroupNamePattern (default: '^ACL-.+-(Read|Modify)$', the Read and Modify
    groups created by New-FolderAccessGroup.ps1 with its default naming), and adds the target
    user to each group the target is not already a member of.

    Groups protected by AdminSDHolder (adminCount = 1, for example Domain Admins) are never
    copied unless -IncludeProtectedGroups is given.

    Use -AllGroups to copy every group membership instead of the filtered set. The primary
    group (normally Domain Users) is not stored in the member attribute and is not copied.

    Without -Apply the script only lists the planned additions.

.PARAMETER SourceUser
    sAMAccountName, distinguished name, GUID or SID of the user to copy from.

.PARAMETER TargetUser
    sAMAccountName, distinguished name, GUID or SID of the user to copy to.

.PARAMETER GroupNamePattern
    Regular expression applied to group names. Default '^ACL-.+-(Read|Modify)$'. Anchor your
    own pattern (^ and $) so that unrelated groups do not match by accident.

.PARAMETER AllGroups
    Ignore -GroupNamePattern and copy all groups (protected groups are still skipped).

.PARAMETER IncludeProtectedGroups
    Also copy memberships of groups with adminCount = 1 (privileged groups).

.PARAMETER Server
    Optional domain controller to target (use the same DC for reads and writes).

.PARAMETER Apply
    Add the memberships. Without this switch the script only previews.

.EXAMPLE
    .\Copy-UserGroupMembership.ps1 -SourceUser alex.example -TargetUser sam.sample

    Lists the ACL-*-Read and ACL-*-Modify groups that sam.sample would be added to.

.EXAMPLE
    .\Copy-UserGroupMembership.ps1 -SourceUser alex.example -TargetUser sam.sample -GroupNamePattern '^Share-.+-(ReadOnly|Change)$' -Apply

.NOTES
    Requires the ActiveDirectory module (RSAT) and rights to modify the groups.
    Adding group memberships grants access; review the preview before using -Apply.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$SourceUser,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$TargetUser,

    [ValidateNotNullOrEmpty()]
    [string]$GroupNamePattern = '^ACL-.+-(Read|Modify)$',

    [switch]$AllGroups,

    [switch]$IncludeProtectedGroups,

    [string]$Server,

    [switch]$Apply
)

function ConvertTo-LdapFilterValue {
    <#
    .SYNOPSIS
        Escapes a value for use inside an LDAP filter (RFC 4515).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)

    $sb = [System.Text.StringBuilder]::new()
    foreach ($ch in $Value.ToCharArray()) {
        switch ($ch) {
            '\' { [void]$sb.Append('\5c') }
            '*' { [void]$sb.Append('\2a') }
            '(' { [void]$sb.Append('\28') }
            ')' { [void]$sb.Append('\29') }
            ([char]0) { [void]$sb.Append('\00') }
            default { [void]$sb.Append($ch) }
        }
    }
    return $sb.ToString()
}

function Get-DirectGroupOfMember {
    <#
    .SYNOPSIS
        Returns the groups whose member attribute contains the given distinguished name.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [Parameter(Mandatory)][string]$DistinguishedName,
        [string]$Server
    )

    $params = @{ LDAPFilter = ('(member={0})' -f (ConvertTo-LdapFilterValue -Value $DistinguishedName)); Properties = @('adminCount') }
    if ($Server) { $params.Server = $Server }
    @(Get-ADGroup @params)
}

function Get-GroupMembershipPlan {
    <#
    .SYNOPSIS
        Decides which of the source user's groups the target user must be added to.
        Pure function.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$SourceGroup,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$TargetGroup,
        [string]$GroupNamePattern = '^ACL-.+-(Read|Modify)$',
        [switch]$AllGroups,
        [switch]$IncludeProtectedGroups
    )

    $existing = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($g in $TargetGroup) { [void]$existing.Add([string]$g.DistinguishedName) }

    foreach ($group in ($SourceGroup | Sort-Object -Property Name)) {
        $matchesPattern = $AllGroups -or ([string]$group.Name -match $GroupNamePattern)
        if (-not $matchesPattern) { continue }
        $isProtected = $group.PSObject.Properties['adminCount'] -and ([string]$group.adminCount -eq '1')
        [pscustomobject]@{
            GroupName         = [string]$group.Name
            DistinguishedName = [string]$group.DistinguishedName
            AlreadyMember     = $existing.Contains([string]$group.DistinguishedName)
            Protected         = [bool]($isProtected -and -not $IncludeProtectedGroups)
        }
    }
}

function Invoke-UserGroupMembershipCopy {
    <#
    .SYNOPSIS
        Main entry point; see the script help for parameter descriptions.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$SourceUser,
        [Parameter(Mandatory)][string]$TargetUser,
        [string]$GroupNamePattern = '^ACL-.+-(Read|Modify)$',
        [switch]$AllGroups,
        [switch]$IncludeProtectedGroups,
        [string]$Server,
        [switch]$Apply
    )

    if (-not $Apply) { Write-Warning 'Preview mode: no memberships will be added. Re-run with -Apply.' }
    $serverParam = @{}
    if ($Server) { $serverParam.Server = $Server }

    $source = Get-ADUser -Identity $SourceUser @serverParam
    $target = Get-ADUser -Identity $TargetUser @serverParam
    if ($source.DistinguishedName -eq $target.DistinguishedName) { throw 'Source and target are the same user.' }

    $sourceGroups = @(Get-DirectGroupOfMember -DistinguishedName $source.DistinguishedName -Server $Server)
    $targetGroups = @(Get-DirectGroupOfMember -DistinguishedName $target.DistinguishedName -Server $Server)
    Write-Verbose "Source is a direct member of $($sourceGroups.Count) group(s)."

    $plan = @(Get-GroupMembershipPlan -SourceGroup $sourceGroups -TargetGroup $targetGroups -GroupNamePattern $GroupNamePattern -AllGroups:$AllGroups -IncludeProtectedGroups:$IncludeProtectedGroups)
    foreach ($item in $plan) {
        $status = ''
        $message = ''
        if ($item.AlreadyMember) {
            $status = 'AlreadyMember'
        }
        elseif ($item.Protected) {
            $status = 'SkippedProtected'
            $message = 'Group has adminCount = 1; use -IncludeProtectedGroups to copy it'
        }
        elseif (-not $Apply) {
            $status = 'Planned'
        }
        elseif ($PSCmdlet.ShouldProcess($item.GroupName, "Add $($target.SamAccountName)")) {
            try {
                Add-ADGroupMember -Identity $item.DistinguishedName -Members $target.DistinguishedName -ErrorAction Stop @serverParam
                $status = 'Added'
            }
            catch {
                $status = 'Failed'
                $message = $_.Exception.Message
                Write-Warning "Failed to add to '$($item.GroupName)': $message"
            }
        }
        else {
            $status = 'Skipped'
            $message = 'Declined by -WhatIf or -Confirm'
        }
        [pscustomobject]@{
            Group      = $item.GroupName
            TargetUser = [string]$target.SamAccountName
            Status     = $status
            Message    = $message
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    try {
        if (-not (Get-Command -Name Get-ADUser -ErrorAction SilentlyContinue)) {
            Import-Module -Name ActiveDirectory -ErrorAction Stop
        }
        Invoke-UserGroupMembershipCopy @PSBoundParameters
    }
    catch {
        throw "Group membership copy failed: $($_.Exception.Message)"
    }
}
