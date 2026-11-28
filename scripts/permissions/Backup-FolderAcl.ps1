#Requires -Version 5.1
<#
.SYNOPSIS
    Backs up the ACLs and owners of the first-level folders under a root, as CSV and/or
    one icacls save file per folder.

.DESCRIPTION
    Creates a new, timestamped backup folder under -BackupDirectory and writes:

      folder-acl.csv     One row per access control entry (folder, owner, identity, rights,
                         inheritance details).
      folder-owner.csv   One row per folder with the owner and the full SDDL string.
      icacls\NNNN_<folder>.icacls.txt
                         One icacls /save file per folder. Every folder gets its own file,
                         so no backup overwrites another.
      manifest.csv       Folder, backup file and the matching icacls /restore command.

    By default only the ACL of each first-level folder is saved. Use -Recurse to include
    every file and subfolder in the icacls save files (much larger).

    The source folders are only read. The backup folder is the only thing written.

.PARAMETER Path
    Root folder whose first-level subfolders are backed up.

.PARAMETER BackupDirectory
    Folder under which the timestamped backup set is created.

.PARAMETER Format
    Csv, Icacls, or both (default both).

.PARAMETER IncludeRoot
    Also back up the root folder itself.

.PARAMETER Recurse
    icacls saves the whole subtree of each folder (/T) instead of the folder only.

.EXAMPLE
    .\Backup-FolderAcl.ps1 -Path 'D:\Shares\Users' -BackupDirectory 'D:\AclBackups'

.EXAMPLE
    .\Backup-FolderAcl.ps1 -Path 'D:\Shares\Users' -BackupDirectory 'D:\AclBackups' -Format Csv

.NOTES
    icacls save files are only produced on Windows. To restore one folder, run the command
    listed in manifest.csv, for example:
        icacls "D:\Shares\Users" /restore "D:\AclBackups\...\icacls\0001_alex.icacls.txt"
    (icacls /restore is run against the PARENT folder of the saved folder.)
#>
[CmdletBinding(SupportsShouldProcess)]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Path,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$BackupDirectory,

    [ValidateSet('Csv', 'Icacls')]
    [string[]]$Format = @('Csv', 'Icacls'),

    [switch]$IncludeRoot,

    [switch]$Recurse
)

function ConvertTo-SafeFileName {
    <#
    .SYNOPSIS
        Replaces characters that are not safe in file names with underscores.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Name)

    $safe = $Name -replace '[\\/:*?"<>|\x00-\x1F]', '_'
    $safe = $safe.Trim().TrimEnd('.')
    if ([string]::IsNullOrEmpty($safe)) { $safe = 'folder' }
    if ($safe.Length -gt 80) { $safe = $safe.Substring(0, 80) }
    return $safe
}

function Get-AclBackupFileName {
    <#
    .SYNOPSIS
        Returns a unique icacls backup file path for one folder.
    .DESCRIPTION
        The name is NNNN_<safe folder name>.icacls.txt. If that file already exists (or the
        name is already reserved in this run), a -2, -3, ... suffix is added, so a backup
        never overwrites another one.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][AllowEmptyString()][string]$FolderName,
        [Parameter(Mandatory)][ValidateRange(0, 999999)][int]$Index,
        [System.Collections.Generic.HashSet[string]]$Reserved
    )

    $base = '{0:D4}_{1}' -f $Index, (ConvertTo-SafeFileName -Name $FolderName)
    $candidate = Join-Path -Path $Directory -ChildPath "$base.icacls.txt"
    $counter = 2
    while ((Test-Path -LiteralPath $candidate) -or ($null -ne $Reserved -and $Reserved.Contains($candidate))) {
        $candidate = Join-Path -Path $Directory -ChildPath ('{0}-{1}.icacls.txt' -f $base, $counter)
        $counter++
    }
    if ($null -ne $Reserved) { [void]$Reserved.Add($candidate) }
    return $candidate
}

function Get-BackupSetDirectory {
    <#
    .SYNOPSIS
        Returns a new, not yet existing backup set folder path with a timestamp.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$BackupDirectory,
        [datetime]$Timestamp = (Get-Date)
    )

    $base = 'FolderAclBackup_{0}' -f $Timestamp.ToString('yyyyMMdd-HHmmss')
    $candidate = Join-Path -Path $BackupDirectory -ChildPath $base
    $counter = 2
    while (Test-Path -LiteralPath $candidate) {
        $candidate = Join-Path -Path $BackupDirectory -ChildPath ('{0}-{1}' -f $base, $counter)
        $counter++
    }
    return $candidate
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

function Get-FolderAclRecord {
    <#
    .SYNOPSIS
        Reads one folder ACL and returns ACE rows plus an owner/SDDL row.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Folder)

    $aceRows = [System.Collections.Generic.List[object]]::new()
    try {
        $acl = Get-Acl -LiteralPath $Folder.FullName -ErrorAction Stop
        $sddl = if ($acl.PSObject.Properties['Sddl']) { [string]$acl.Sddl } else { '' }
        foreach ($rule in @($acl.Access | Where-Object { $null -ne $_ })) {
            $aceRows.Add([pscustomobject][ordered]@{
                    FolderPath        = $Folder.FullName
                    FolderName        = $Folder.Name
                    Owner             = [string]$acl.Owner
                    IdentityReference = [string]$rule.IdentityReference
                    FileSystemRights  = [string]$rule.FileSystemRights
                    AccessControlType = [string]$rule.AccessControlType
                    IsInherited       = [bool]$rule.IsInherited
                    InheritanceFlags  = [string]$rule.InheritanceFlags
                    PropagationFlags  = [string]$rule.PropagationFlags
                })
        }
        $owner = [pscustomobject][ordered]@{ FolderPath = $Folder.FullName; FolderName = $Folder.Name; Owner = [string]$acl.Owner; Sddl = $sddl }
    }
    catch {
        Write-Warning "Cannot read ACL of '$($Folder.FullName)': $($_.Exception.Message)"
        $owner = [pscustomobject][ordered]@{ FolderPath = $Folder.FullName; FolderName = $Folder.Name; Owner = "ERROR: $($_.Exception.Message)"; Sddl = '' }
    }
    [pscustomobject]@{ AceRows = @($aceRows); OwnerRow = $owner }
}

function Invoke-FolderAclBackup {
    <#
    .SYNOPSIS
        Main entry point; see the script help for parameter descriptions.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$BackupDirectory,
        [string[]]$Format = @('Csv', 'Icacls'),
        [switch]$IncludeRoot,
        [switch]$Recurse
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "Path not found or not a folder: $Path"
    }

    $folders = [System.Collections.Generic.List[object]]::new()
    if ($IncludeRoot) { $folders.Add((Get-Item -LiteralPath $Path)) }
    foreach ($f in @(Get-ChildItem -LiteralPath $Path -Directory -ErrorAction Stop | Sort-Object -Property Name)) { $folders.Add($f) }

    $setDirectory = Get-BackupSetDirectory -BackupDirectory $BackupDirectory
    if (-not $PSCmdlet.ShouldProcess($setDirectory, "Back up ACLs of $($folders.Count) folder(s)")) { return }
    $null = New-Item -Path $setDirectory -ItemType Directory -Force

    $aclCsv = $null
    $ownerCsv = $null
    if ($Format -contains 'Csv') {
        $aceRows = [System.Collections.Generic.List[object]]::new()
        $ownerRows = [System.Collections.Generic.List[object]]::new()
        foreach ($folder in $folders) {
            $record = Get-FolderAclRecord -Folder $folder
            foreach ($row in $record.AceRows) { $aceRows.Add($row) }
            $ownerRows.Add($record.OwnerRow)
        }
        $aclCsv = Join-Path -Path $setDirectory -ChildPath 'folder-acl.csv'
        $ownerCsv = Join-Path -Path $setDirectory -ChildPath 'folder-owner.csv'
        $aceRows | Export-Csv -LiteralPath $aclCsv -NoTypeInformation -Encoding UTF8
        $ownerRows | Export-Csv -LiteralPath $ownerCsv -NoTypeInformation -Encoding UTF8
    }

    $manifestPath = $null
    $failures = 0
    if ($Format -contains 'Icacls') {
        $icaclsDirectory = Join-Path -Path $setDirectory -ChildPath 'icacls'
        $null = New-Item -Path $icaclsDirectory -ItemType Directory -Force
        $reserved = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $manifest = [System.Collections.Generic.List[object]]::new()
        $index = 0
        foreach ($folder in $folders) {
            $index++
            $saveFile = Get-AclBackupFileName -Directory $icaclsDirectory -FolderName $folder.Name -Index $index -Reserved $reserved
            $arguments = @($folder.FullName, '/save', $saveFile, '/C')
            if ($Recurse) { $arguments += '/T' }
            $result = Invoke-IcaclsCommand -ArgumentList $arguments
            if ($result.ExitCode -ne 0) {
                $failures++
                Write-Warning "icacls /save failed for '$($folder.FullName)' (exit $($result.ExitCode)): $($result.Output)"
            }
            $parent = Split-Path -Path $folder.FullName -Parent
            $manifest.Add([pscustomobject][ordered]@{
                    FolderPath     = $folder.FullName
                    BackupFile     = $saveFile
                    ExitCode       = $result.ExitCode
                    RestoreCommand = ('icacls "{0}" /restore "{1}" /C' -f $parent, $saveFile)
                })
        }
        $manifestPath = Join-Path -Path $setDirectory -ChildPath 'manifest.csv'
        $manifest | Export-Csv -LiteralPath $manifestPath -NoTypeInformation -Encoding UTF8
    }

    [pscustomobject]@{
        BackupPath     = $setDirectory
        FolderCount    = $folders.Count
        AclCsv         = $aclCsv
        OwnerCsv       = $ownerCsv
        Manifest       = $manifestPath
        IcaclsFailures = $failures
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    try {
        Invoke-FolderAclBackup @PSBoundParameters
    }
    catch {
        throw "Folder ACL backup failed: $($_.Exception.Message)"
    }
}
