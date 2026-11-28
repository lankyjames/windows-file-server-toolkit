#Requires -Version 5.1
<#
.SYNOPSIS
    Creates a standard set of access security groups (by default Read, Modify and Full)
    for each file share folder. Preview by default.

.DESCRIPTION
    For each folder name and each suffix, builds a group name such as
    '<Prefix>-<Folder>-<Suffix>' and creates the group in the target OU. Existing groups
    (matched by name) are skipped, so the script is safe to re-run.

    sAMAccountName values are limited to 20 characters. The script removes characters that
    are not allowed, truncates the name, and, if the result is already used in the domain
    or earlier in the same run, appends -01 ... -99 while staying within 20 characters.

    Without -Apply the script reports the planned groups (including their computed
    sAMAccountName) and creates nothing.

    The prefix and the access-level suffixes are parameters, so any naming convention can
    be used. The defaults produce names such as 'ACL-Projects-Read', 'ACL-Projects-Modify'
    and 'ACL-Projects-Full'.

.PARAMETER FolderName
    Folder names to create groups for. Accepts pipeline input.

.PARAMETER OrganizationalUnit
    Distinguished name of the OU for the new groups,
    for example 'OU=File Share Groups,OU=Groups,DC=corp,DC=example,DC=com'.

.PARAMETER Prefix
    Prefix for every group name. Default 'ACL'. Pass '' for no prefix.

.PARAMETER Suffix
    Access-level suffixes to create for each folder. Default: Read, Modify, Full.

.PARAMETER Separator
    Separator between name parts. Default '-'.

.PARAMETER GroupScope
    DomainLocal (default, AGDLP resource groups), Global or Universal.

.PARAMETER Server
    Optional domain controller to target.

.PARAMETER Apply
    Create the groups. Without this switch the script only previews.

.EXAMPLE
    .\New-FolderAccessGroup.ps1 -FolderName 'Projects','Finance' -OrganizationalUnit 'OU=File Share Groups,DC=corp,DC=example,DC=com'

    Previews ACL-Projects-Read, ACL-Projects-Modify, ... ACL-Finance-Full.

.EXAMPLE
    Get-Content .\folders.txt | .\New-FolderAccessGroup.ps1 -OrganizationalUnit 'OU=File Share Groups,DC=corp,DC=example,DC=com' -Prefix 'Share' -Suffix 'ReadOnly','Change' -Apply

    Creates Share-<folder>-ReadOnly and Share-<folder>-Change for every folder listed in the file.

.NOTES
    Requires the ActiveDirectory module (RSAT) and rights to create groups in the OU.
    The module is imported at run time rather than with #Requires so the helper functions
    can be tested on systems without RSAT.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory, ValueFromPipeline)]
    [ValidateNotNullOrEmpty()]
    [string[]]$FolderName,

    [Parameter(Mandatory)]
    [ValidatePattern('^(OU|CN)=.+,DC=.+$')]
    [string]$OrganizationalUnit,

    [ValidatePattern('^[^"\[\]:;|=+*?<>/\\,]*$')]
    [string]$Prefix = 'ACL',

    [ValidateNotNullOrEmpty()]
    [string[]]$Suffix = @('Read', 'Modify', 'Full'),

    [ValidateLength(0, 3)]
    [string]$Separator = '-',

    [ValidateSet('DomainLocal', 'Global', 'Universal')]
    [string]$GroupScope = 'DomainLocal',

    [string]$Server,

    [switch]$Apply
)

begin {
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

    function Get-AccessGroupName {
        <#
        .SYNOPSIS
            Builds a group name from prefix, folder name and suffix.
        #>
        [CmdletBinding()]
        [OutputType([string])]
        param(
            [AllowEmptyString()][string]$Prefix = '',
            [Parameter(Mandatory)][string]$FolderName,
            [Parameter(Mandatory)][string]$Suffix,
            [AllowEmptyString()][string]$Separator = '-'
        )

        $parts = @($Prefix, $FolderName.Trim(), $Suffix) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        return ($parts -join $Separator)
    }

    function ConvertTo-SamAccountNameBase {
        <#
        .SYNOPSIS
            Removes characters that are not allowed in a sAMAccountName.
        #>
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Name)

        $clean = $Name -replace '["\[\]:;|=+*?<>/\\,@\s]', ''
        return $clean.TrimEnd('.')
    }

    function Get-TruncatedSamAccountName {
        <#
        .SYNOPSIS
            Truncates a name so that name + suffix fits into MaxLength characters.
        #>
        [CmdletBinding()]
        [OutputType([string])]
        param(
            [Parameter(Mandatory)][string]$Name,
            [AllowEmptyString()][string]$Suffix = '',
            [ValidateRange(4, 256)][int]$MaxLength = 20
        )

        $room = $MaxLength - $Suffix.Length
        $base = if ($Name.Length -le $room) { $Name } else { $Name.Substring(0, $room) }
        return ($base.TrimEnd('.', '-', ' ') + $Suffix)
    }

    function Test-SamAccountNameInUse {
        <#
        .SYNOPSIS
            Returns $true when any directory object already uses the sAMAccountName.
        #>
        [CmdletBinding()]
        [OutputType([bool])]
        param(
            [Parameter(Mandatory)][string]$SamAccountName,
            [string]$Server
        )

        $filter = '(sAMAccountName={0})' -f (ConvertTo-LdapFilterValue -Value $SamAccountName)
        $params = @{ LDAPFilter = $filter; ErrorAction = 'Stop' }
        if ($Server) { $params.Server = $Server }
        return [bool](Get-ADObject @params)
    }

    function Get-UniqueSamAccountName {
        <#
        .SYNOPSIS
            Returns a sAMAccountName of at most MaxLength characters that is not in use in
            the directory and not already reserved in this run.
        #>
        [CmdletBinding()]
        [OutputType([string])]
        param(
            [Parameter(Mandatory)][string]$Name,
            [ValidateRange(4, 256)][int]$MaxLength = 20,
            [System.Collections.Generic.HashSet[string]]$Reserved,
            [string]$Server
        )

        $base = ConvertTo-SamAccountNameBase -Name $Name
        if ([string]::IsNullOrEmpty($base)) { throw "Cannot derive a sAMAccountName from '$Name'." }

        $candidates = @(Get-TruncatedSamAccountName -Name $base -MaxLength $MaxLength)
        $candidates += foreach ($i in 1..99) { Get-TruncatedSamAccountName -Name $base -Suffix ('-{0:00}' -f $i) -MaxLength $MaxLength }

        foreach ($candidate in $candidates) {
            if ($null -ne $Reserved -and $Reserved.Contains($candidate)) { continue }
            if (Test-SamAccountNameInUse -SamAccountName $candidate -Server $Server) { continue }
            if ($null -ne $Reserved) { [void]$Reserved.Add($candidate) }
            return $candidate
        }
        throw "Could not generate a unique sAMAccountName for '$Name' after 99 attempts."
    }

    function Invoke-FolderAccessGroupCreation {
        <#
        .SYNOPSIS
            Plans and (with -Apply) creates the groups for a set of folder names.
        #>
        [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
        [OutputType([pscustomobject])]
        param(
            [Parameter(Mandatory)][string[]]$FolderName,
            [Parameter(Mandatory)][string]$OrganizationalUnit,
            [AllowEmptyString()][string]$Prefix = 'ACL',
            [string[]]$Suffix = @('Read', 'Modify', 'Full'),
            [AllowEmptyString()][string]$Separator = '-',
            [string]$GroupScope = 'DomainLocal',
            [string]$Server,
            [switch]$Apply,
            [System.Collections.Generic.HashSet[string]]$Reserved
        )

        if ($null -eq $Reserved) {
            $Reserved = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        }
        $serverParam = @{}
        if ($Server) { $serverParam.Server = $Server }

        foreach ($folder in $FolderName) {
            foreach ($s in $Suffix) {
                $name = Get-AccessGroupName -Prefix $Prefix -FolderName $folder -Suffix $s -Separator $Separator
                $record = [ordered]@{
                    Name               = $name
                    SamAccountName     = ''
                    Folder             = $folder
                    Suffix             = $s
                    OrganizationalUnit = $OrganizationalUnit
                    Status             = ''
                    Message            = ''
                }
                try {
                    if ($name.Length -gt 64) { throw "Group name exceeds 64 characters: $name" }
                    $existing = Get-ADGroup -LDAPFilter ('(name={0})' -f (ConvertTo-LdapFilterValue -Value $name)) @serverParam
                    if ($existing) {
                        $record.Status = 'Exists'
                        $record.SamAccountName = [string]@($existing)[0].SamAccountName
                    }
                    else {
                        $sam = Get-UniqueSamAccountName -Name $name -Reserved $Reserved -Server $Server
                        $record.SamAccountName = $sam
                        if (-not $Apply) {
                            $record.Status = 'Planned'
                        }
                        elseif ($PSCmdlet.ShouldProcess("$name ($sam) in $OrganizationalUnit", 'Create security group')) {
                            New-ADGroup -Name $name -SamAccountName $sam -GroupCategory Security -GroupScope $GroupScope `
                                -Path $OrganizationalUnit -DisplayName $name `
                                -Description ("File share access: {0} ({1})" -f $folder, $s) -ErrorAction Stop @serverParam
                            $record.Status = 'Created'
                        }
                        else {
                            $record.Status = 'Skipped'
                            $record.Message = 'Declined by -WhatIf or -Confirm'
                        }
                    }
                }
                catch {
                    $record.Status = 'Failed'
                    $record.Message = $_.Exception.Message
                    Write-Warning "Failed to create '$name': $($_.Exception.Message)"
                }
                [pscustomobject]$record
            }
        }
    }

    $isMain = $MyInvocation.InvocationName -ne '.'
    if ($isMain) {
        Set-StrictMode -Version Latest
        $ErrorActionPreference = 'Stop'
        if (-not (Get-Command -Name New-ADGroup -ErrorAction SilentlyContinue)) {
            Import-Module -Name ActiveDirectory -ErrorAction Stop
        }
        if (-not $Apply) { Write-Warning 'Preview mode: no groups will be created. Re-run with -Apply.' }
        $runReserved = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    }
}

process {
    if ($isMain) {
        $runParams = @{
            FolderName         = $FolderName
            OrganizationalUnit = $OrganizationalUnit
            Prefix             = $Prefix
            Suffix             = $Suffix
            Separator          = $Separator
            GroupScope         = $GroupScope
            Server             = $Server
            Apply              = $Apply
            Reserved           = $runReserved
        }
        Invoke-FolderAccessGroupCreation @runParams
    }
}
