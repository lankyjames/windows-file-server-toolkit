#Requires -Version 5.1
<#
.SYNOPSIS
    Compares a user's group memberships (memberOf) as seen by every domain controller.

.DESCRIPTION
    Queries each domain controller for the user's memberOf attribute and reports the group
    count per DC. The DC with the most common membership set is used as the reference, and
    each DC's result is flagged when it differs (groups missing or extra). Useful when a
    group change made on one DC does not show up elsewhere, or when memberOf looks empty.

    The script is read-only.

.PARAMETER Identity
    sAMAccountName, distinguished name, GUID or SID of the user.

.PARAMETER DomainController
    Optional list of DC host names. Default: all DCs from Get-ADDomainController.

.EXAMPLE
    .\Get-UserGroupMembershipByDC.ps1 -Identity alex.example | Format-Table DC, GroupCount, Consistent

.NOTES
    Requires the ActiveDirectory module (RSAT) and network access to each DC.
#>
[CmdletBinding()]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Identity,

    [string[]]$DomainController
)

function Compare-MembershipAcrossDC {
    <#
    .SYNOPSIS
        Flags per-DC membership results that differ from the most common set. Pure function.
    .PARAMETER Result
        Objects with DC, Groups (string[]) and Error properties.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Result)

    $ok = @($Result | Where-Object { -not $_.Error })
    $reference = @()
    if ($ok.Count -gt 0) {
        $mostCommon = $ok |
            Group-Object -Property { (@($_.Groups | Sort-Object) -join "`n").ToLowerInvariant() } |
            Sort-Object -Property Count -Descending |
            Select-Object -First 1
        $reference = @($mostCommon.Group[0].Groups)
    }

    foreach ($r in $Result) {
        if ($r.Error) {
            [pscustomobject]@{ DC = $r.DC; GroupCount = $null; Consistent = $false; Missing = ''; Extra = ''; Error = $r.Error }
            continue
        }
        $groups = @($r.Groups)
        $missing = @($reference | Where-Object { $groups -notcontains $_ })
        $extra = @($groups | Where-Object { $reference -notcontains $_ })
        [pscustomobject]@{
            DC         = $r.DC
            GroupCount = $groups.Count
            Consistent = ($missing.Count -eq 0 -and $extra.Count -eq 0)
            Missing    = $missing -join '; '
            Extra      = $extra -join '; '
            Error      = ''
        }
    }
}

function Invoke-MembershipComparison {
    <#
    .SYNOPSIS
        Main entry point; see the script help for parameter descriptions.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Identity,
        [string[]]$DomainController
    )

    if (-not $DomainController) {
        $DomainController = @(Get-ADDomainController -Filter * | ForEach-Object { [string]$_.HostName })
    }

    $results = foreach ($dc in $DomainController) {
        try {
            $user = Get-ADUser -Identity $Identity -Server $dc -Properties MemberOf -ErrorAction Stop
            [pscustomobject]@{ DC = $dc; Groups = @($user.MemberOf | ForEach-Object { [string]$_ }); Error = '' }
        }
        catch {
            [pscustomobject]@{ DC = $dc; Groups = @(); Error = $_.Exception.Message }
        }
    }
    Compare-MembershipAcrossDC -Result @($results)
}

if ($MyInvocation.InvocationName -ne '.') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    try {
        if (-not (Get-Command -Name Get-ADUser -ErrorAction SilentlyContinue)) {
            Import-Module -Name ActiveDirectory -ErrorAction Stop
        }
        Invoke-MembershipComparison @PSBoundParameters
    }
    catch {
        throw "Membership comparison failed: $($_.Exception.Message)"
    }
}
