#Requires -Version 5.1
<#
.SYNOPSIS
    Reports NTFS folder permissions (and optionally SMB share permissions) as CSV and a
    collapsible HTML tree.

.DESCRIPTION
    Walks one or more folder trees to a configurable depth, reads the NTFS access control
    list of every folder, records whether the folder inherits from its parent, and filters
    out noisy principals (by default NT AUTHORITY\SYSTEM and BUILTIN\Administrators).

    The results are written to:
      - a flat CSV file (one row per access control entry),
      - a self-contained HTML report with a collapsible folder tree and
        expand/collapse controls,
      - an optional share permission CSV when share permissions are collected.

    Use -AllShares to discover every non-administrative SMB share on the local server and
    use each share path as a scan root. Use -IncludeSharePermissions with -Path to add the
    share permissions of any share that lives inside the scanned roots.

    The script is read-only. It never changes permissions.

.PARAMETER Path
    One or more root folders to scan.

.PARAMETER AllShares
    Scan the path of every SMB share on the local server instead of -Path. Requires the
    SmbShare module (Windows Server 2012 or later).

.PARAMETER IncludeAdministrativeShares
    With -AllShares, also include administrative shares (C$, ADMIN$, IPC$ and similar).

.PARAMETER IncludeSharePermissions
    Collect SMB share permissions for shares located inside the scanned roots.

.PARAMETER MaxDepth
    Number of folder levels below each root to scan. 0 scans the root only. Default 2.

.PARAMETER ExcludeRoot
    Do not read the ACL of the root folder itself (the tree still shows its children).

.PARAMETER ExcludeIdentity
    Identities whose access control entries are left out of the report.

.PARAMETER ExcludeFolderName
    Folder names that are skipped (with their subtrees) during the walk.

.PARAMETER OutputDirectory
    Folder for the report files. Defaults to the current directory. Choose a location that
    is not synchronized to cloud storage; the reports describe your permission layout.

.PARAMETER ReportName
    Prefix for the report file names and the HTML heading. Defaults to the computer name.

.EXAMPLE
    .\Get-FolderPermissionReport.ps1 -Path 'D:\Shares' -MaxDepth 3

    Scans D:\Shares three levels deep and writes CSV and HTML reports to the current directory.

.EXAMPLE
    .\Get-FolderPermissionReport.ps1 -AllShares -MaxDepth 2 -OutputDirectory 'C:\Reports'

    Scans every non-administrative share two levels deep, including share permissions.

.NOTES
    Run elevated, or with an account that can read the ACLs of the target folders.
    The reports reveal the permission layout of the server; store them accordingly.
#>
[CmdletBinding(DefaultParameterSetName = 'Path')]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')]
    [ValidateNotNullOrEmpty()]
    [string[]]$Path,

    [Parameter(Mandatory, ParameterSetName = 'AllShares')]
    [switch]$AllShares,

    [Parameter(ParameterSetName = 'AllShares')]
    [switch]$IncludeAdministrativeShares,

    [Parameter(ParameterSetName = 'Path')]
    [switch]$IncludeSharePermissions,

    [ValidateRange(0, 32)]
    [int]$MaxDepth = 2,

    [switch]$ExcludeRoot,

    [AllowEmptyCollection()]
    [string[]]$ExcludeIdentity = @('NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators'),

    [AllowEmptyCollection()]
    [string[]]$ExcludeFolderName = @('$RECYCLE.BIN', 'System Volume Information'),

    [string]$OutputDirectory,

    [ValidatePattern('^[\w.-]*$')]
    [string]$ReportName
)

function Get-NormalizedPath {
    <#
    .SYNOPSIS
        Removes trailing path separators (keeps a bare root such as '/' intact).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    $trimmed = $Path.TrimEnd('\', '/')
    if ([string]::IsNullOrEmpty($trimmed)) { return $Path }
    return $trimmed
}

function Get-ParentPath {
    <#
    .SYNOPSIS
        Returns the normalized parent of a path using either separator, or $null at the top.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    $normalized = Get-NormalizedPath -Path $Path
    $index = $normalized.LastIndexOfAny([char[]]@('\', '/'))
    if ($index -lt 0) { return $null }
    if ($index -eq 0) {
        if ($normalized.Length -gt 1) { return $normalized.Substring(0, 1) }
        return $null
    }
    return Get-NormalizedPath -Path $normalized.Substring(0, $index)
}

function Get-PathLeaf {
    <#
    .SYNOPSIS
        Returns the last path segment, or the path itself for a root.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    $normalized = Get-NormalizedPath -Path $Path
    $index = $normalized.LastIndexOfAny([char[]]@('\', '/'))
    if ($index -lt 0 -or $index -eq $normalized.Length - 1) { return $normalized }
    return $normalized.Substring($index + 1)
}

function Get-PathDepth {
    <#
    .SYNOPSIS
        Returns how many levels a path is below a root path.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$RootPath
    )

    $child = Get-NormalizedPath -Path $Path
    $root = Get-NormalizedPath -Path $RootPath
    if ($child.Length -le $root.Length) { return 0 }
    $relative = $child.Substring($root.Length).Trim('\', '/')
    if (-not $relative) { return 0 }
    return @($relative -split '[\\/]+').Count
}

function Test-PathWithinRoot {
    <#
    .SYNOPSIS
        Returns $true when a path equals, or is below, a root path (case-insensitive).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$RootPath
    )

    $child = Get-NormalizedPath -Path $Path
    $root = Get-NormalizedPath -Path $RootPath
    if ($child.Equals($root, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    $base = $root.TrimEnd('\', '/')
    foreach ($separator in @('\', '/')) {
        if ($child.StartsWith($base + $separator, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-FolderInventory {
    <#
    .SYNOPSIS
        Lists a root folder and its subfolders breadth-first, down to MaxDepth levels.
    .DESCRIPTION
        Only enumerates as deep as needed. Folders whose name is in ExcludeFolderName are
        skipped with their subtrees. Reparse points (junctions, symbolic links) are listed
        but not followed, which prevents loops.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [ValidateRange(0, 32)][int]$MaxDepth = 2,
        [AllowEmptyCollection()][string[]]$ExcludeFolderName = @()
    )

    $root = Get-NormalizedPath -Path $RootPath
    $rootNode = [pscustomobject]@{ Path = $root; Depth = 0 }
    $rootNode

    $queue = [System.Collections.Generic.Queue[object]]::new()
    $queue.Enqueue($rootNode)

    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        if ($current.Depth -ge $MaxDepth) { continue }

        # A bare drive ('E:') would enumerate the current directory of that drive.
        $enumPath = if ($current.Path -match '^[A-Za-z]:$') { "$($current.Path)\" } else { $current.Path }
        $enumErrors = $null
        $children = @(Get-ChildItem -LiteralPath $enumPath -Directory -Force -ErrorAction SilentlyContinue -ErrorVariable enumErrors)
        foreach ($enumError in @($enumErrors)) {
            if ($null -ne $enumError) {
                Write-Warning "Cannot enumerate '$($current.Path)': $($enumError.Exception.Message)"
            }
        }

        foreach ($child in ($children | Sort-Object -Property Name)) {
            if ($ExcludeFolderName -contains $child.Name) {
                Write-Verbose "Skipping excluded folder: $($child.FullName)"
                continue
            }
            $node = [pscustomobject]@{ Path = (Get-NormalizedPath -Path $child.FullName); Depth = $current.Depth + 1 }
            $node
            $isReparsePoint = ($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
            if ($isReparsePoint) {
                Write-Verbose "Not following reparse point: $($child.FullName)"
                continue
            }
            $queue.Enqueue($node)
        }
    }
}

function ConvertTo-PermissionRow {
    <#
    .SYNOPSIS
        Flattens one folder ACL into report rows (one per access control entry).
    .DESCRIPTION
        Excluded identities are dropped. When nothing remains, a single row with a note is
        emitted so the folder still appears in the report.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$FolderPath,
        [int]$Depth = 0,
        [Parameter(Mandatory)][AllowNull()][object]$Acl,
        [AllowEmptyCollection()][string[]]$ExcludeIdentity = @(),
        [AllowEmptyString()][string]$ShareName = ''
    )

    $inherits = ''
    $owner = ''
    $allAces = @()
    if ($null -ne $Acl) {
        $inherits = if ($Acl.AreAccessRulesProtected) { 'No' } else { 'Yes' }
        if ($Acl.PSObject.Properties['Owner']) { $owner = [string]$Acl.Owner }
        $allAces = @($Acl.Access | Where-Object { $null -ne $_ })
    }

    $kept = @($allAces | Where-Object { $ExcludeIdentity -notcontains [string]$_.IdentityReference })

    if ($kept.Count -eq 0) {
        $note = if ($allAces.Count -gt 0) { 'All entries excluded by identity filter' } else { 'No access rules returned' }
        [pscustomobject][ordered]@{
            ShareName          = $ShareName
            FolderPath         = $FolderPath
            Depth              = $Depth
            Owner              = $owner
            InheritsFromParent = $inherits
            Identity           = ''
            AccessType         = ''
            Rights             = ''
            IsInheritedAce     = ''
            InheritanceFlags   = ''
            PropagationFlags   = ''
            Note               = $note
        }
        return
    }

    $sorted = $kept | Sort-Object -Property @{ Expression = { [string]$_.IdentityReference } }, @{ Expression = { [string]$_.FileSystemRights } }, @{ Expression = { [string]$_.AccessControlType } }
    foreach ($ace in $sorted) {
        [pscustomobject][ordered]@{
            ShareName          = $ShareName
            FolderPath         = $FolderPath
            Depth              = $Depth
            Owner              = $owner
            InheritsFromParent = $inherits
            Identity           = [string]$ace.IdentityReference
            AccessType         = [string]$ace.AccessControlType
            Rights             = [string]$ace.FileSystemRights
            IsInheritedAce     = if ($ace.IsInherited) { 'Yes' } else { 'No' }
            InheritanceFlags   = [string]$ace.InheritanceFlags
            PropagationFlags   = [string]$ace.PropagationFlags
            Note               = ''
        }
    }
}

function New-ErrorPermissionRow {
    <#
    .SYNOPSIS
        Builds a report row that records an error or informational note for a folder.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates an in-memory object only.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$FolderPath,
        [int]$Depth = 0,
        [Parameter(Mandatory)][string]$Note,
        [AllowEmptyString()][string]$ShareName = ''
    )

    [pscustomobject][ordered]@{
        ShareName          = $ShareName
        FolderPath         = $FolderPath
        Depth              = $Depth
        Owner              = ''
        InheritsFromParent = ''
        Identity           = ''
        AccessType         = ''
        Rights             = ''
        IsInheritedAce     = ''
        InheritanceFlags   = ''
        PropagationFlags   = ''
        Note               = $Note
    }
}

function Get-FolderPermissionRow {
    <#
    .SYNOPSIS
        Reads the ACL of each inventoried folder and returns flattened report rows.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Folder,
        [AllowEmptyCollection()][string[]]$ExcludeIdentity = @(),
        [switch]$ExcludeRoot,
        [AllowEmptyString()][string]$ShareName = ''
    )

    $total = $Folder.Count
    $index = 0
    foreach ($item in $Folder) {
        $index++
        if ($total -gt 0) {
            Write-Progress -Activity 'Reading folder ACLs' -Status $item.Path -PercentComplete ([math]::Min(100, [int](($index / $total) * 100)))
        }
        if ($ExcludeRoot -and $item.Depth -eq 0) {
            New-ErrorPermissionRow -FolderPath $item.Path -Depth 0 -Note 'Root ACL not collected (-ExcludeRoot)' -ShareName $ShareName
            continue
        }
        $aclPath = if ($item.Path -match '^[A-Za-z]:$') { "$($item.Path)\" } else { $item.Path }
        try {
            $acl = Get-Acl -LiteralPath $aclPath -ErrorAction Stop
            ConvertTo-PermissionRow -FolderPath $item.Path -Depth $item.Depth -Acl $acl -ExcludeIdentity $ExcludeIdentity -ShareName $ShareName
        }
        catch {
            Write-Warning "Cannot read ACL of '$($item.Path)': $($_.Exception.Message)"
            New-ErrorPermissionRow -FolderPath $item.Path -Depth $item.Depth -Note "ERROR: $($_.Exception.Message)" -ShareName $ShareName
        }
    }
    Write-Progress -Activity 'Reading folder ACLs' -Completed
}

function Get-ShareInventory {
    <#
    .SYNOPSIS
        Returns local SMB shares that have a file system path.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([switch]$IncludeAdministrativeShares)

    foreach ($share in @(Get-SmbShare -ErrorAction Stop)) {
        if ([string]::IsNullOrWhiteSpace([string]$share.Path)) { continue }
        $isSpecial = $false
        if ($share.PSObject.Properties['Special'] -and $share.Special) { $isSpecial = $true }
        if ($share.Name -match '^([A-Za-z]|ADMIN|IPC|PRINT)\$$') { $isSpecial = $true }
        if ($isSpecial -and -not $IncludeAdministrativeShares) {
            Write-Verbose "Skipping administrative share: $($share.Name)"
            continue
        }
        [pscustomobject]@{ Name = [string]$share.Name; Path = (Get-NormalizedPath -Path ([string]$share.Path)) }
    }
}

function Get-SharePermissionRow {
    <#
    .SYNOPSIS
        Returns the SMB share permissions of the given shares as report rows.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Share)

    foreach ($item in $Share) {
        try {
            foreach ($access in @(Get-SmbShareAccess -Name $item.Name -ErrorAction Stop)) {
                [pscustomobject][ordered]@{
                    ShareName         = $item.Name
                    SharePath         = $item.Path
                    AccountName       = [string]$access.AccountName
                    AccessControlType = [string]$access.AccessControlType
                    AccessRight       = [string]$access.AccessRight
                    Note              = ''
                }
            }
        }
        catch {
            Write-Warning "Cannot read share permissions of '$($item.Name)': $($_.Exception.Message)"
            [pscustomobject][ordered]@{
                ShareName         = $item.Name
                SharePath         = $item.Path
                AccountName       = ''
                AccessControlType = ''
                AccessRight       = ''
                Note              = "ERROR: $($_.Exception.Message)"
            }
        }
    }
}

function ConvertTo-PermissionTree {
    <#
    .SYNOPSIS
        Builds a folder tree (nested nodes) from an inventory and its permission rows.
    .OUTPUTS
        The root node. Each node has Name, Path, Depth, Inherits ($true, $false or $null),
        Aces (report rows) and Children (child nodes, sorted by name).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RootPath,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Folder,
        [AllowEmptyCollection()][object[]]$PermissionRow = @()
    )

    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $rowsByPath = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new($comparer)
    foreach ($row in $PermissionRow) {
        $key = Get-NormalizedPath -Path $row.FolderPath
        if (-not $rowsByPath.ContainsKey($key)) {
            $rowsByPath[$key] = [System.Collections.Generic.List[object]]::new()
        }
        $rowsByPath[$key].Add($row)
    }

    $root = Get-NormalizedPath -Path $RootPath
    $nodes = [System.Collections.Generic.Dictionary[string, object]]::new($comparer)
    $order = [System.Collections.Generic.List[string]]::new()

    $allFolders = @($Folder)
    if (-not ($allFolders | Where-Object { (Get-NormalizedPath -Path $_.Path) -eq $root })) {
        $allFolders = @([pscustomobject]@{ Path = $root; Depth = 0 }) + $allFolders
    }

    foreach ($item in $allFolders) {
        $nodePath = Get-NormalizedPath -Path $item.Path
        if ($nodes.ContainsKey($nodePath)) { continue }
        $aces = if ($rowsByPath.ContainsKey($nodePath)) { @($rowsByPath[$nodePath]) } else { @() }
        $inherits = $null
        $firstWithFlag = $aces | Where-Object { $_.InheritsFromParent -in @('Yes', 'No') } | Select-Object -First 1
        if ($firstWithFlag) { $inherits = ($firstWithFlag.InheritsFromParent -eq 'Yes') }
        $nodes[$nodePath] = [pscustomobject]@{
            Name     = Get-PathLeaf -Path $nodePath
            Path     = $nodePath
            Depth    = Get-PathDepth -Path $nodePath -RootPath $root
            Inherits = $inherits
            Aces     = $aces
            Children = [System.Collections.Generic.List[object]]::new()
        }
        $order.Add($nodePath)
    }

    foreach ($nodePath in $order) {
        if ($comparer.Equals($nodePath, $root)) { continue }
        $parent = Get-ParentPath -Path $nodePath
        if ($null -ne $parent -and $nodes.ContainsKey($parent)) {
            $nodes[$parent].Children.Add($nodes[$nodePath])
        }
        else {
            Write-Verbose "No parent node in inventory for '$nodePath'; attaching to root."
            $nodes[$root].Children.Add($nodes[$nodePath])
        }
    }

    foreach ($node in $nodes.Values) {
        if ($node.Children.Count -gt 1) {
            $sortedChildren = @($node.Children | Sort-Object -Property Name)
            $node.Children.Clear()
            foreach ($c in $sortedChildren) { $node.Children.Add($c) }
        }
    }

    return $nodes[$root]
}

function ConvertTo-HtmlText {
    <#
    .SYNOPSIS
        HTML-encodes a value; $null becomes an empty string.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return '' }
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function ConvertTo-AceTableHtml {
    <#
    .SYNOPSIS
        Renders permission rows as an HTML table.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append('<table class="aces"><thead><tr><th>Identity</th><th>Access type</th><th>Rights</th><th>Inherited ACE</th><th>Inheritance flags</th><th>Propagation flags</th><th>Note</th></tr></thead><tbody>')
    foreach ($r in $Row) {
        [void]$sb.Append('<tr>')
        foreach ($value in @($r.Identity, $r.AccessType, $r.Rights, $r.IsInheritedAce, $r.InheritanceFlags, $r.PropagationFlags, $r.Note)) {
            [void]$sb.Append('<td>').Append((ConvertTo-HtmlText -Value $value)).Append('</td>')
        }
        [void]$sb.Append('</tr>')
    }
    [void]$sb.Append('</tbody></table>')
    return $sb.ToString()
}

function ConvertTo-PermissionNodeHtml {
    <#
    .SYNOPSIS
        Renders one tree node and its children as nested details elements.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][object]$Node,
        [switch]$IsRoot
    )

    $badge = switch ($Node.Inherits) {
        $true { '<span class="badge badge-yes">Inherits: Yes</span>' }
        $false { '<span class="badge badge-no">Inherits: No</span>' }
        default { '<span class="badge badge-null">Inherits: n/a</span>' }
    }
    $class = if ($IsRoot) { 'node root' } else { 'node' }
    $open = if ($IsRoot) { ' open="open"' } else { '' }

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendFormat('<details class="{0}" data-path="{1}" data-depth="{2}"{3}>', $class, (ConvertTo-HtmlText -Value $Node.Path), $Node.Depth, $open)
    [void]$sb.AppendFormat('<summary><span class="name">{0}</span> <span class="small">(Depth: {1})</span>{2}<span class="small folderpath">{3}</span></summary>',
        (ConvertTo-HtmlText -Value $Node.Name), $Node.Depth, $badge, (ConvertTo-HtmlText -Value $Node.Path))

    if (@($Node.Aces).Count -gt 0) {
        [void]$sb.Append((ConvertTo-AceTableHtml -Row @($Node.Aces)))
    }
    else {
        [void]$sb.Append('<div class="small">No access rules returned.</div>')
    }

    foreach ($child in $Node.Children) {
        [void]$sb.Append((ConvertTo-PermissionNodeHtml -Node $child))
    }
    [void]$sb.Append("</details>`n")
    return $sb.ToString()
}

function ConvertTo-PermissionReportHtml {
    <#
    .SYNOPSIS
        Builds the complete, self-contained HTML report document.
    .DESCRIPTION
        The output is well-formed XHTML-style markup (no named entities other than the XML
        ones), so it can be parsed as XML for automated checks.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Tree,
        [int]$MaxDepth = 2,
        [AllowEmptyCollection()][string[]]$ExcludeIdentity = @(),
        [AllowEmptyCollection()][object[]]$SharePermissionRow = @(),
        [datetime]$GeneratedAt = (Get-Date)
    )

    $title = ConvertTo-HtmlText -Value "$ReportName - Folder Permissions Report"
    $style = @'
<style>
body{font-family:Segoe UI,Arial,sans-serif;margin:16px;color:#222;background:#fff}
h1{font-size:20px;margin-bottom:8px}
h2{font-size:16px;margin:18px 0 6px}
.controls{margin:8px 0 16px}
button{padding:6px 10px;border-radius:8px;border:1px solid #ccc;background:#f8f8f8;cursor:pointer}
.info{margin:6px 0;color:#444}
.note{margin:0 0 14px;color:#666;font-size:12px}
summary{cursor:pointer;padding:4px 2px;font-weight:600}
.badge{display:inline-block;padding:2px 6px;border-radius:6px;font-size:12px;margin-left:8px}
.badge-yes{background:#e6f4ea;border:1px solid #b7e0c1}
.badge-no{background:#fdecea;border:1px solid #f5c2c0}
.badge-null{background:#eee;border:1px solid #ddd}
.folderpath{font-family:Consolas,'Courier New',monospace;font-weight:400;display:block}
table{border-collapse:collapse;width:100%;margin:8px 0 12px}
th,td{border:1px solid #ddd;padding:6px 8px;vertical-align:top;text-align:left}
th{background:#f4f4f4}
details.node{margin:6px 0 6px 8px;border-left:2px dotted #ddd;padding-left:12px}
details.root{margin-left:0;border-left:none;padding-left:0}
.small{color:#666;font-size:12px;margin-left:6px}
</style>
<script>
function setAll(state){document.querySelectorAll('details').forEach(function(d){d.open=state;});}
</script>
'@

    $excluded = if ($ExcludeIdentity.Count -gt 0) {
        'Entries for ' + (($ExcludeIdentity | ForEach-Object { '<code>' + (ConvertTo-HtmlText -Value $_) + '</code>' }) -join ', ') + ' are excluded from this report.'
    }
    else {
        'No identities are excluded from this report.'
    }

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append('<!DOCTYPE html>').Append("`n")
    [void]$sb.Append('<html lang="en"><head><meta charset="utf-8" /><title>').Append($title).Append('</title>').Append($style).Append('</head><body>')
    [void]$sb.Append('<h1>').Append($title).Append('</h1>')
    $roots = ($Tree | ForEach-Object { '<span class="folderpath-inline">' + (ConvertTo-HtmlText -Value $_.Path) + '</span>' }) -join ', '
    [void]$sb.AppendFormat('<div class="info"><strong>Roots:</strong> {0} | <strong>Max depth:</strong> {1} | <strong>Generated:</strong> {2}</div>',
        $roots, $MaxDepth, (ConvertTo-HtmlText -Value $GeneratedAt.ToString('yyyy-MM-dd HH:mm')))
    [void]$sb.Append('<div class="note">').Append($excluded).Append('</div>')
    [void]$sb.Append('<div class="controls"><button type="button" onclick="setAll(true)">Expand all</button> <button type="button" onclick="setAll(false)">Collapse all</button></div>')

    if ($SharePermissionRow.Count -gt 0) {
        [void]$sb.Append('<section id="shares"><h2>Share permissions</h2><table class="shares"><thead><tr><th>Share</th><th>Path</th><th>Account</th><th>Type</th><th>Right</th><th>Note</th></tr></thead><tbody>')
        foreach ($r in $SharePermissionRow) {
            [void]$sb.Append('<tr>')
            foreach ($value in @($r.ShareName, $r.SharePath, $r.AccountName, $r.AccessControlType, $r.AccessRight, $r.Note)) {
                [void]$sb.Append('<td>').Append((ConvertTo-HtmlText -Value $value)).Append('</td>')
            }
            [void]$sb.Append('</tr>')
        }
        [void]$sb.Append('</tbody></table></section>')
    }

    [void]$sb.Append('<section id="tree"><h2>NTFS permissions</h2>')
    foreach ($rootNode in $Tree) {
        [void]$sb.Append((ConvertTo-PermissionNodeHtml -Node $rootNode -IsRoot))
    }
    [void]$sb.Append('</section></body></html>')
    return $sb.ToString()
}

function ConvertTo-CsvSafeRow {
    <#
    .SYNOPSIS
        Copies report rows for CSV export, prefixing values that a spreadsheet would treat
        as a formula (starting with =, +, -, @, tab or carriage return) with a quote.
    .DESCRIPTION
        Folder names and identities are not trusted input: a folder named '=HYPERLINK(...)'
        would otherwise become a live formula when the CSV is opened in a spreadsheet.
        The in-memory rows (used for the HTML report) are not modified.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory, ValueFromPipeline)][AllowNull()][object]$InputObject)

    process {
        if ($null -eq $InputObject) { return }
        $copy = [ordered]@{}
        foreach ($property in $InputObject.PSObject.Properties) {
            $value = $property.Value
            if ($value -is [string] -and $value.Length -gt 0 -and "=+-@`t`r".Contains([string]$value[0])) {
                $value = "'" + $value
            }
            $copy[$property.Name] = $value
        }
        [pscustomobject]$copy
    }
}

function Get-UniqueFilePath {
    <#
    .SYNOPSIS
        Returns a file path that does not exist yet by appending _2, _3, ... when needed.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$BaseName,
        [Parameter(Mandatory)][string]$Extension
    )

    $candidate = Join-Path -Path $Directory -ChildPath ($BaseName + $Extension)
    $counter = 2
    while (Test-Path -LiteralPath $candidate) {
        $candidate = Join-Path -Path $Directory -ChildPath ('{0}_{1}{2}' -f $BaseName, $counter, $Extension)
        $counter++
    }
    return $candidate
}

function Invoke-FolderPermissionReport {
    <#
    .SYNOPSIS
        Main entry point; see the script help for parameter descriptions.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Path')][string[]]$Path,
        [Parameter(Mandatory, ParameterSetName = 'AllShares')][switch]$AllShares,
        [Parameter(ParameterSetName = 'AllShares')][switch]$IncludeAdministrativeShares,
        [Parameter(ParameterSetName = 'Path')][switch]$IncludeSharePermissions,
        [ValidateRange(0, 32)][int]$MaxDepth = 2,
        [switch]$ExcludeRoot,
        [AllowEmptyCollection()][string[]]$ExcludeIdentity = @('NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators'),
        [AllowEmptyCollection()][string[]]$ExcludeFolderName = @('$RECYCLE.BIN', 'System Volume Information'),
        [string]$OutputDirectory,
        [string]$ReportName
    )

    if (-not $ReportName) { $ReportName = [System.Environment]::MachineName }
    if (-not $OutputDirectory) {
        $OutputDirectory = (Get-Location).ProviderPath
    }
    if (-not (Test-Path -LiteralPath $OutputDirectory -PathType Container)) {
        $null = New-Item -Path $OutputDirectory -ItemType Directory -Force
    }

    # Build the list of scan roots: @{ Path; ShareName }
    $scanRoots = [System.Collections.Generic.List[object]]::new()
    $shares = @()
    if ($AllShares -or $IncludeSharePermissions) {
        if (-not (Get-Command -Name Get-SmbShare -ErrorAction SilentlyContinue)) {
            Import-Module -Name SmbShare -ErrorAction Stop
        }
        $shares = @(Get-ShareInventory -IncludeAdministrativeShares:$IncludeAdministrativeShares)
    }

    if ($AllShares) {
        foreach ($share in $shares) {
            if (Test-Path -LiteralPath $share.Path -PathType Container) {
                $scanRoots.Add([pscustomobject]@{ Path = $share.Path; ShareName = $share.Name })
            }
            else {
                Write-Warning "Share '$($share.Name)' path is not reachable: $($share.Path)"
            }
        }
    }
    else {
        foreach ($p in $Path) {
            if (-not (Test-Path -LiteralPath $p -PathType Container)) {
                throw "Path not found or not a folder: $p"
            }
            $resolved = Get-NormalizedPath -Path ((Resolve-Path -LiteralPath $p).ProviderPath)
            $scanRoots.Add([pscustomobject]@{ Path = $resolved; ShareName = '' })
        }
        $shares = @($shares | Where-Object {
                $sharePath = $_.Path
                @($scanRoots | Where-Object { Test-PathWithinRoot -Path $sharePath -RootPath $_.Path }).Count -gt 0
            })
    }

    $allRows = [System.Collections.Generic.List[object]]::new()
    $trees = [System.Collections.Generic.List[object]]::new()
    foreach ($scanRoot in $scanRoots) {
        Write-Verbose "Scanning '$($scanRoot.Path)' (MaxDepth $MaxDepth)"
        $inventory = @(Get-FolderInventory -RootPath $scanRoot.Path -MaxDepth $MaxDepth -ExcludeFolderName $ExcludeFolderName)
        $rows = @(Get-FolderPermissionRow -Folder $inventory -ExcludeIdentity $ExcludeIdentity -ExcludeRoot:$ExcludeRoot -ShareName $scanRoot.ShareName)
        foreach ($r in $rows) { $allRows.Add($r) }
        $trees.Add((ConvertTo-PermissionTree -RootPath $scanRoot.Path -Folder $inventory -PermissionRow $rows))
    }

    $shareRows = @()
    if ($shares.Count -gt 0) { $shareRows = @(Get-SharePermissionRow -Share $shares) }

    $timestamp = Get-Date -Format 'yyyy-MM-dd_HH-mm'
    $baseName = '{0}_FolderPermissions_{1}' -f $ReportName, $timestamp
    $csvPath = Get-UniqueFilePath -Directory $OutputDirectory -BaseName $baseName -Extension '.csv'
    $htmlPath = Get-UniqueFilePath -Directory $OutputDirectory -BaseName $baseName -Extension '.html'
    $shareCsvPath = $null

    $allRows | Sort-Object -Property FolderPath, Identity, Rights | ConvertTo-CsvSafeRow |
        Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
    if ($shareRows.Count -gt 0) {
        $shareCsvPath = Get-UniqueFilePath -Directory $OutputDirectory -BaseName ('{0}_SharePermissions_{1}' -f $ReportName, $timestamp) -Extension '.csv'
        $shareRows | ConvertTo-CsvSafeRow | Export-Csv -LiteralPath $shareCsvPath -NoTypeInformation -Encoding UTF8
    }

    $html = ConvertTo-PermissionReportHtml -ReportName $ReportName -Tree @($trees) -MaxDepth $MaxDepth -ExcludeIdentity $ExcludeIdentity -SharePermissionRow $shareRows
    [System.IO.File]::WriteAllText($htmlPath, $html, [System.Text.UTF8Encoding]::new($false))

    Write-Verbose "CSV : $csvPath"
    Write-Verbose "HTML: $htmlPath"
    [pscustomobject]@{
        CsvPath           = $csvPath
        HtmlPath          = $htmlPath
        ShareCsvPath      = $shareCsvPath
        RootCount         = $scanRoots.Count
        FolderCount       = @($allRows | Select-Object -ExpandProperty FolderPath -Unique).Count
        EntryCount        = $allRows.Count
        SharePermissionCount = $shareRows.Count
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    try {
        Invoke-FolderPermissionReport @PSBoundParameters
    }
    catch {
        throw "Folder permission report failed: $($_.Exception.Message)"
    }
}
