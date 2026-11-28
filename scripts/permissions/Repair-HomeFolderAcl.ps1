#Requires -Version 5.1
<#
.SYNOPSIS
    Locks down per-user home folders: removes broad principals, grants the matching user
    Full Control, resets child inheritance and sets the owner. Preview by default.

.DESCRIPTION
    For every first-level folder under -Path, the folder name is treated as the user's
    sAMAccountName (or mapped through -AccountMap) and resolved as DOMAIN\name. Then:

      1. Inheritance is disabled on the folder, copying inherited entries as explicit ones.
      2. Entries for each identity in -RemoveIdentity (for example BUILTIN\Users or a
         stale account) are removed. Matching uses both the account name and the SID.
      3. The user receives Full Control (this folder, subfolders and files).
      4. The result is verified. Entries that survive the .NET removal are removed with
         icacls /remove:g as a fallback.
      5. Child objects are reset to inherit from the folder (icacls /reset /T).
      6. The owner is set recursively to the user (icacls /setowner /T).

    Safety checks before any folder is touched:
      - Folders whose account does not resolve are SKIPPED, because removing the broad
        entry without granting the owner would lock the user out. Use -CleanUnresolved to
        run the cleanup steps (1, 2, 4 and 5, without grant or owner change) anyway.
      - The resolved account must be a user object in the directory. Folders whose name
        resolves to a group, a computer or a built-in or well-known account (for example
        'Domain Users') are skipped. -SkipAccountTypeCheck disables this check, for
        example for local accounts on a workgroup server.
      - -RemoveIdentity may not contain NT AUTHORITY\SYSTEM or BUILTIN\Administrators.

    The script runs in PREVIEW mode unless -Apply is given. Preview reads the current ACL
    of each folder and reports the planned actions without changing anything. With
    -Apply, -WhatIf and -Confirm are honored for each folder. Every result, including the
    SDDL before and after the change, can be written to a CSV log with -LogPath. Keep that
    log: the BeforeSddl column can restore a folder ACL with Set-Acl.

    Back up the ACLs first with Backup-FolderAcl.ps1.

.PARAMETER Path
    Root folder that contains one subfolder per user.

.PARAMETER Domain
    Domain used to build DOMAIN\username (NetBIOS or DNS name), for example CORP.

.PARAMETER RemoveIdentity
    Identities whose entries are removed from each user folder. Default: BUILTIN\Users.
    Add, for example, 'SERVER01\Users' or 'CORP\former.admin' as needed.

.PARAMETER FolderName
    Only process these folder names (default: all first-level folders).

.PARAMETER AccountMap
    Hashtable that maps folder names to account names when they differ,
    for example @{ 'alex' = 'alex.example' }. Values may include a domain (CORP\name).

.PARAMETER SkipChildReset
    Do not reset child objects to inherit from the user folder.

.PARAMETER SkipOwnerChange
    Do not change the owner.

.PARAMETER LogPath
    Optional CSV file that receives one row per folder with before and after values.

.PARAMETER CleanUnresolved
    Also clean up folders whose account cannot be resolved (no grant, no owner change).
    Users who only had access through a removed entry lose access to those folders.

.PARAMETER SkipAccountTypeCheck
    Do not require the resolved account to be a directory user object.

.PARAMETER Apply
    Make the changes. Without this switch the script only previews.

.EXAMPLE
    .\Repair-HomeFolderAcl.ps1 -Path 'D:\Shares\Users' -Domain CORP -LogPath .\preview.csv

    Previews the changes for every user folder and writes the plan to preview.csv.

.EXAMPLE
    .\Repair-HomeFolderAcl.ps1 -Path 'D:\Shares\Users' -Domain CORP -RemoveIdentity 'BUILTIN\Users','CORP\former.admin' -FolderName 'alex.example' -Apply -LogPath .\apply.csv

    Applies the changes to a single user folder and logs before and after SDDL.

.NOTES
    Requires an elevated session on the file server (Windows only: uses Get-Acl, Set-Acl
    and icacls.exe). Test against a copy or a single folder first.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Path,

    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9.-]*$')]
    [string]$Domain,

    [AllowEmptyCollection()]
    [string[]]$RemoveIdentity = @('BUILTIN\Users'),

    [ValidateNotNullOrEmpty()]
    [string[]]$FolderName,

    [hashtable]$AccountMap = @{},

    [switch]$SkipChildReset,

    [switch]$SkipOwnerChange,

    [string]$LogPath,

    [switch]$CleanUnresolved,

    [switch]$SkipAccountTypeCheck,

    [switch]$Apply
)

function Resolve-AccountSid {
    <#
    .SYNOPSIS
        Translates an account name to a SID string; returns $null when it cannot be resolved.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Identity)

    try {
        $account = [System.Security.Principal.NTAccount]::new($Identity)
        return $account.Translate([System.Security.Principal.SecurityIdentifier]).Value
    }
    catch {
        Write-Verbose "Could not resolve '$Identity': $($_.Exception.Message)"
        return $null
    }
}

function Get-AccountType {
    <#
    .SYNOPSIS
        Classifies a SID as User, Group, Computer, WellKnown or Unknown.
    .DESCRIPTION
        SIDs outside the domain account range (not S-1-5-21-...) and domain RIDs below 1000
        (built-in accounts and groups such as Administrator or Domain Users) are WellKnown.
        Other SIDs are looked up in the directory through LDAP <SID=...> binding.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Sid)

    if ($Sid -notmatch '^S-1-5-21-\d+-\d+-\d+-(\d+)$') { return 'WellKnown' }
    if ([int64]$Matches[1] -lt 1000) { return 'WellKnown' }
    try {
        $entry = [adsi]"LDAP://<SID=$Sid>"
        $classes = @($entry.Properties['objectClass'] | ForEach-Object { [string]$_ })
        if ($classes -contains 'computer') { return 'Computer' }
        if ($classes -contains 'group') { return 'Group' }
        if ($classes -contains 'user') { return 'User' }
        return 'Unknown'
    }
    catch {
        Write-Verbose "Directory lookup failed for ${Sid}: $($_.Exception.Message)"
        return 'Unknown'
    }
}

function Test-ProtectedIdentity {
    <#
    .SYNOPSIS
        Returns $true for identities that must never be removed (SYSTEM, Administrators).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()][AllowEmptyString()][string]$Sid
    )

    if ($Sid -in @('S-1-5-18', 'S-1-5-32-544')) { return $true }
    return ($Name -in @('NT AUTHORITY\SYSTEM', 'SYSTEM', 'BUILTIN\Administrators', 'Administrators'))
}

function Get-FolderEligibility {
    <#
    .SYNOPSIS
        Decides whether a folder is processed, cleaned up only, or skipped. Pure function.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$UserPrincipal,
        [bool]$UserResolved,
        [AllowEmptyString()][string]$AccountType = '',
        [switch]$CleanUnresolved,
        [switch]$SkipAccountTypeCheck
    )

    if (-not $UserResolved) {
        if ($CleanUnresolved) {
            return [pscustomobject]@{ Process = $true; CleanupOnly = $true; Reason = "$UserPrincipal did not resolve; cleanup only (-CleanUnresolved)" }
        }
        return [pscustomobject]@{ Process = $false; CleanupOnly = $false; Reason = "$UserPrincipal did not resolve; skipped (use -AccountMap or -CleanUnresolved)" }
    }
    if (-not $SkipAccountTypeCheck -and $AccountType -ne 'User') {
        return [pscustomobject]@{ Process = $false; CleanupOnly = $false; Reason = "$UserPrincipal is a $AccountType account, not a user; skipped" }
    }
    return [pscustomobject]@{ Process = $true; CleanupOnly = $false; Reason = '' }
}

function Get-AceEntry {
    <#
    .SYNOPSIS
        Converts the access rules of an ACL into simple entries with name and SID.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Acl)

    foreach ($ace in @($Acl.Access | Where-Object { $null -ne $_ })) {
        $reference = $ace.IdentityReference
        $sid = $null
        if ($reference -is [System.Security.Principal.SecurityIdentifier]) {
            $sid = $reference.Value
        }
        elseif ($reference -is [System.Security.Principal.IdentityReference]) {
            try { $sid = $reference.Translate([System.Security.Principal.SecurityIdentifier]).Value }
            catch { $sid = $null }
        }
        [pscustomobject]@{
            Identity    = [string]$reference
            Sid         = $sid
            Rights      = [string]$ace.FileSystemRights
            AccessType  = [string]$ace.AccessControlType
            IsInherited = [bool]$ace.IsInherited
        }
    }
}

function Test-AceEntryMatch {
    <#
    .SYNOPSIS
        Returns $true when an entry refers to the given account name or SID.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][object]$Entry,
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()][AllowEmptyString()][string]$Sid
    )

    if ($Entry.Identity -ieq $Name) { return $true }
    if ($Sid -and $Entry.Sid -and ($Entry.Sid -eq $Sid)) { return $true }
    return $false
}

function Get-HomeFolderAclPlan {
    <#
    .SYNOPSIS
        Decides which changes a user folder needs. Pure function: reads nothing, changes nothing.
    .PARAMETER AceEntry
        Entries from Get-AceEntry for the folder's current ACL.
    .PARAMETER RemoveTarget
        Objects with Name and Sid properties for each identity to remove.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$FolderPath,
        [Parameter(Mandatory)][string]$UserPrincipal,
        [AllowNull()][AllowEmptyString()][string]$UserSid,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$AceEntry,
        [bool]$AccessRulesProtected = $false,
        [AllowEmptyCollection()][object[]]$RemoveTarget = @(),
        [switch]$SkipChildReset,
        [switch]$SkipOwnerChange
    )

    $userResolved = -not [string]::IsNullOrEmpty($UserSid)
    $actions = [System.Collections.Generic.List[string]]::new()

    $disableInheritance = -not $AccessRulesProtected
    if ($disableInheritance) { $actions.Add('Disable inheritance (copy inherited entries)') }

    $toRemove = [System.Collections.Generic.List[string]]::new()
    foreach ($target in $RemoveTarget) {
        $targetSid = if ($target.PSObject.Properties['Sid']) { [string]$target.Sid } else { '' }
        if ($userResolved -and $targetSid -and $targetSid -eq $UserSid) {
            Write-Warning "Refusing to remove the folder owner '$UserPrincipal' from '$FolderPath'."
            continue
        }
        $matched = @($AceEntry | Where-Object { Test-AceEntryMatch -Entry $_ -Name $target.Name -Sid $targetSid })
        if ($matched.Count -gt 0 -and -not $toRemove.Contains([string]$target.Name)) {
            $toRemove.Add([string]$target.Name)
            $actions.Add("Remove $($matched.Count) entr$(if ($matched.Count -eq 1) { 'y' } else { 'ies' }) for $($target.Name)")
        }
    }

    $grantFullControl = $false
    $setOwner = $false
    if ($userResolved) {
        $hasFullControl = @($AceEntry | Where-Object {
                (Test-AceEntryMatch -Entry $_ -Name $UserPrincipal -Sid $UserSid) -and
                $_.AccessType -eq 'Allow' -and
                $_.Rights -match 'FullControl'
            }).Count -gt 0
        $grantFullControl = -not $hasFullControl
        if ($grantFullControl) { $actions.Add("Grant FullControl to $UserPrincipal") }
        $setOwner = -not $SkipOwnerChange
        if ($setOwner) { $actions.Add("Set owner recursively to $UserPrincipal") }
    }
    else {
        $actions.Add("Skip FullControl grant and owner change: $UserPrincipal did not resolve")
    }

    $resetChildren = -not $SkipChildReset
    if ($resetChildren) { $actions.Add('Reset child objects to inherit from this folder') }

    [pscustomobject]@{
        FolderPath            = $FolderPath
        UserPrincipal         = $UserPrincipal
        UserSid               = $UserSid
        UserResolved          = $userResolved
        DisableInheritance    = $disableInheritance
        RemoveIdentity        = @($toRemove)
        GrantFullControl      = $grantFullControl
        ResetChildInheritance = $resetChildren
        SetOwner              = $setOwner
        HasChanges            = ($disableInheritance -or $toRemove.Count -gt 0 -or $grantFullControl -or $resetChildren -or $setOwner)
        Actions               = @($actions)
    }
}

function Invoke-IcaclsCommand {
    <#
    .SYNOPSIS
        Runs icacls.exe with the given arguments and returns its exit code and output.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string[]]$ArgumentList)

    Write-Verbose ('icacls ' + ($ArgumentList -join ' '))
    $output = & icacls.exe @ArgumentList 2>&1
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String).Trim() }
}

function Get-SddlText {
    <#
    .SYNOPSIS
        Returns the SDDL string of an ACL object, or an empty string.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Acl)

    if ($null -ne $Acl -and $Acl.PSObject.Properties['Sddl']) { return [string]$Acl.Sddl }
    return ''
}

function Set-HomeFolderAcl {
    <#
    .SYNOPSIS
        Applies a plan from Get-HomeFolderAclPlan to one folder.
    .OUTPUTS
        An object with BeforeSddl, AfterSddl and Warnings, or nothing when ShouldProcess
        declines.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Plan,
        [AllowEmptyCollection()][object[]]$RemoveTarget = @()
    )

    $folder = $Plan.FolderPath
    if (-not $PSCmdlet.ShouldProcess($folder, ($Plan.Actions -join '; '))) { return }

    $warnings = [System.Collections.Generic.List[string]]::new()
    $acl = Get-Acl -LiteralPath $folder
    $beforeSddl = Get-SddlText -Acl $acl

    if ($Plan.DisableInheritance) {
        # Copied entries only become explicit (and removable) after the ACL is written
        # and read back, so commit this step on its own.
        $acl.SetAccessRuleProtection($true, $true)
        Set-Acl -LiteralPath $folder -AclObject $acl
        $acl = Get-Acl -LiteralPath $folder
    }

    $targets = @($RemoveTarget | Where-Object { $Plan.RemoveIdentity -contains $_.Name })
    foreach ($target in $targets) {
        $references = @{}
        foreach ($rule in @($acl.Access)) {
            $entry = @(Get-AceEntry -Acl ([pscustomobject]@{ Access = @($rule) }))[0]
            if (Test-AceEntryMatch -Entry $entry -Name $target.Name -Sid $target.Sid) {
                $references[[string]$rule.IdentityReference] = $rule.IdentityReference
            }
        }
        foreach ($reference in $references.Values) {
            Write-Verbose "Removing entries for $reference from $folder"
            $acl.PurgeAccessRules($reference)
        }
    }

    if ($Plan.GrantFullControl) {
        $account = [System.Security.Principal.NTAccount]::new($Plan.UserPrincipal)
        $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
            $account,
            [System.Security.AccessControl.FileSystemRights]::FullControl,
            ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit),
            [System.Security.AccessControl.PropagationFlags]::None,
            [System.Security.AccessControl.AccessControlType]::Allow)
        $acl.SetAccessRule($rule)
    }

    Set-Acl -LiteralPath $folder -AclObject $acl

    # Verify, and fall back to icacls for entries that survived.
    $verifyEntries = @(Get-AceEntry -Acl (Get-Acl -LiteralPath $folder))
    foreach ($target in $targets) {
        $remaining = @($verifyEntries | Where-Object { Test-AceEntryMatch -Entry $_ -Name $target.Name -Sid $target.Sid })
        if ($remaining.Count -gt 0) {
            foreach ($identity in @($remaining.Identity | Select-Object -Unique)) {
                $result = Invoke-IcaclsCommand -ArgumentList @($folder, '/remove:g', $identity, '/C')
                if ($result.ExitCode -ne 0) { $warnings.Add("icacls /remove:g $identity exited with $($result.ExitCode)") }
            }
        }
    }

    $verifyEntries = @(Get-AceEntry -Acl (Get-Acl -LiteralPath $folder))
    foreach ($target in $targets) {
        if (@($verifyEntries | Where-Object { Test-AceEntryMatch -Entry $_ -Name $target.Name -Sid $target.Sid }).Count -gt 0) {
            $warnings.Add("$($target.Name) is still present after cleanup")
        }
    }
    if ($Plan.UserResolved) {
        $hasFullControl = @($verifyEntries | Where-Object {
                (Test-AceEntryMatch -Entry $_ -Name $Plan.UserPrincipal -Sid $Plan.UserSid) -and $_.AccessType -eq 'Allow' -and $_.Rights -match 'FullControl'
            }).Count -gt 0
        if (-not $hasFullControl) { $warnings.Add("$($Plan.UserPrincipal) does not have FullControl after the change") }
    }

    if ($Plan.ResetChildInheritance) {
        $result = Invoke-IcaclsCommand -ArgumentList @((Join-Path -Path $folder -ChildPath '*'), '/reset', '/T', '/C', '/Q')
        if ($result.ExitCode -ne 0) { $warnings.Add("icacls /reset exited with $($result.ExitCode)") }
    }
    if ($Plan.SetOwner) {
        $result = Invoke-IcaclsCommand -ArgumentList @($folder, '/setowner', $Plan.UserPrincipal, '/T', '/C', '/Q')
        if ($result.ExitCode -ne 0) { $warnings.Add("icacls /setowner exited with $($result.ExitCode)") }
    }

    foreach ($w in $warnings) { Write-Warning "${folder}: $w" }
    [pscustomobject]@{
        BeforeSddl = $beforeSddl
        AfterSddl  = Get-SddlText -Acl (Get-Acl -LiteralPath $folder)
        Warnings   = @($warnings)
    }
}

function Invoke-HomeFolderAclRepair {
    <#
    .SYNOPSIS
        Main entry point; see the script help for parameter descriptions.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Domain,
        [AllowEmptyCollection()][string[]]$RemoveIdentity = @('BUILTIN\Users'),
        [string[]]$FolderName,
        [hashtable]$AccountMap = @{},
        [switch]$SkipChildReset,
        [switch]$SkipOwnerChange,
        [string]$LogPath,
        [switch]$CleanUnresolved,
        [switch]$SkipAccountTypeCheck,
        [switch]$Apply
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "Path not found or not a folder: $Path"
    }
    if (-not $Apply) {
        Write-Warning 'Preview mode: no changes will be made. Re-run with -Apply to change ACLs.'
    }

    $targets = @(foreach ($identity in $RemoveIdentity) {
            [pscustomobject]@{ Name = $identity; Sid = (Resolve-AccountSid -Identity $identity) }
        })
    foreach ($target in $targets) {
        if (Test-ProtectedIdentity -Name $target.Name -Sid $target.Sid) {
            throw "Refusing to remove '$($target.Name)': SYSTEM and Administrators entries must stay on home folders."
        }
    }

    $folders = @(Get-ChildItem -LiteralPath $Path -Directory -ErrorAction Stop | Sort-Object -Property Name)
    if ($FolderName) { $folders = @($folders | Where-Object { $FolderName -contains $_.Name }) }
    Write-Verbose "Folders to process: $($folders.Count)"

    $log = [System.Collections.Generic.List[object]]::new()
    foreach ($folder in $folders) {
        $account = if ($AccountMap.ContainsKey($folder.Name)) { [string]$AccountMap[$folder.Name] } else { $folder.Name }
        $userPrincipal = if ($account.Contains('\')) { $account } else { "$Domain\$account" }
        $userSid = Resolve-AccountSid -Identity $userPrincipal

        $record = [ordered]@{
            FolderPath    = $folder.FullName
            UserPrincipal = $userPrincipal
            UserResolved  = -not [string]::IsNullOrEmpty($userSid)
            Mode          = if ($Apply) { 'Apply' } else { 'Preview' }
            Status        = ''
            Actions       = ''
            BeforeSddl    = ''
            AfterSddl     = ''
            Message       = ''
        }
        try {
            $accountType = ''
            if ($record.UserResolved -and -not $SkipAccountTypeCheck) { $accountType = Get-AccountType -Sid $userSid }
            $eligibility = Get-FolderEligibility -UserPrincipal $userPrincipal -UserResolved $record.UserResolved -AccountType $accountType `
                -CleanUnresolved:$CleanUnresolved -SkipAccountTypeCheck:$SkipAccountTypeCheck
            if (-not $eligibility.Process) {
                $record.Status = 'Skipped'
                $record.Message = $eligibility.Reason
                Write-Warning "$($folder.FullName): $($eligibility.Reason)"
                $item = [pscustomobject]$record
                $log.Add($item)
                $item
                continue
            }
            $record.Message = $eligibility.Reason

            $acl = Get-Acl -LiteralPath $folder.FullName
            $record.BeforeSddl = Get-SddlText -Acl $acl
            $plan = Get-HomeFolderAclPlan -FolderPath $folder.FullName -UserPrincipal $userPrincipal -UserSid $userSid `
                -AceEntry @(Get-AceEntry -Acl $acl) -AccessRulesProtected ([bool]$acl.AreAccessRulesProtected) `
                -RemoveTarget $targets -SkipChildReset:$SkipChildReset -SkipOwnerChange:$SkipOwnerChange
            $record.Actions = $plan.Actions -join '; '

            if (-not $plan.HasChanges) {
                $record.Status = 'NoChange'
            }
            elseif (-not $Apply) {
                $record.Status = 'Preview'
            }
            else {
                $applied = Set-HomeFolderAcl -Plan $plan -RemoveTarget $targets
                if ($null -eq $applied) {
                    $record.Status = 'Skipped'
                    $record.Message = 'Declined by -WhatIf or -Confirm'
                }
                else {
                    $record.BeforeSddl = $applied.BeforeSddl
                    $record.AfterSddl = $applied.AfterSddl
                    $record.Status = if ($applied.Warnings.Count -gt 0) { 'AppliedWithWarnings' } else { 'Applied' }
                    $record.Message = $applied.Warnings -join '; '
                }
            }
        }
        catch {
            $record.Status = 'Failed'
            $record.Message = $_.Exception.Message
            Write-Warning "Failed processing '$($folder.FullName)': $($_.Exception.Message)"
        }
        $item = [pscustomobject]$record
        $log.Add($item)
        $item
    }

    if ($LogPath) {
        $log | Export-Csv -LiteralPath $LogPath -NoTypeInformation -Encoding UTF8
        Write-Verbose "Log written to $LogPath"
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    try {
        Invoke-HomeFolderAclRepair @PSBoundParameters
    }
    catch {
        throw "Home folder ACL repair failed: $($_.Exception.Message)"
    }
}
