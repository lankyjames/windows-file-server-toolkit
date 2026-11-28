#Requires -Version 5.1
<#
.SYNOPSIS
    Restores folder owners from an owner backup CSV. Preview by default.

.DESCRIPTION
    Reads a CSV produced by Backup-FolderAcl.ps1 (folder-owner.csv) and sets each folder's
    owner back to the recorded value with icacls /setowner. Rows whose path no longer
    exists, or whose owner was not captured (ERROR rows), are skipped.

    Both the FolderPath column (Backup-FolderAcl.ps1) and a Path column (older backups)
    are accepted.

    Without -Apply the script only reports what it would do.

.PARAMETER BackupFile
    Owner backup CSV with FolderPath (or Path) and Owner columns.

.PARAMETER Recurse
    Apply the owner to the whole subtree (/T) instead of the folder only.

.PARAMETER Apply
    Make the changes. Without this switch the script only previews.

.EXAMPLE
    .\Restore-FolderOwner.ps1 -BackupFile 'D:\AclBackups\FolderAclBackup_20260101-120000\folder-owner.csv'

.EXAMPLE
    .\Restore-FolderOwner.ps1 -BackupFile .\folder-owner.csv -Apply -Confirm:$false

.NOTES
    Requires an elevated session (Windows only: uses icacls.exe).
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$BackupFile,

    [switch]$Recurse,

    [switch]$Apply
)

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

function Get-OwnerBackupEntry {
    <#
    .SYNOPSIS
        Normalizes owner backup rows to objects with Path and Owner.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)

    foreach ($r in $Row) {
        $entryPath = if ($r.PSObject.Properties['FolderPath']) { [string]$r.FolderPath }
        elseif ($r.PSObject.Properties['Path']) { [string]$r.Path }
        else { throw 'Backup CSV needs a FolderPath or Path column.' }
        if (-not $r.PSObject.Properties['Owner']) { throw 'Backup CSV needs an Owner column.' }
        [pscustomobject]@{ Path = $entryPath; Owner = [string]$r.Owner }
    }
}

function Invoke-FolderOwnerRestore {
    <#
    .SYNOPSIS
        Main entry point; see the script help for parameter descriptions.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$BackupFile,
        [switch]$Recurse,
        [switch]$Apply
    )

    if (-not (Test-Path -LiteralPath $BackupFile -PathType Leaf)) { throw "Backup file not found: $BackupFile" }
    if (-not $Apply) { Write-Warning 'Preview mode: no owners will be changed. Re-run with -Apply.' }

    $entries = @(Get-OwnerBackupEntry -Row @(Import-Csv -LiteralPath $BackupFile))
    foreach ($entry in $entries) {
        $status = ''
        $message = ''
        if ([string]::IsNullOrWhiteSpace($entry.Owner) -or $entry.Owner -like 'ERROR*') {
            $status = 'Skipped'
            $message = 'Owner was not captured in the backup'
        }
        elseif (-not (Test-Path -LiteralPath $entry.Path)) {
            $status = 'Skipped'
            $message = 'Path no longer exists'
        }
        elseif (-not $Apply) {
            $status = 'Preview'
            $message = "Would set owner to $($entry.Owner)"
        }
        elseif ($PSCmdlet.ShouldProcess($entry.Path, "Set owner to $($entry.Owner)")) {
            $arguments = @($entry.Path, '/setowner', $entry.Owner, '/C')
            if ($Recurse) { $arguments += '/T' }
            $result = Invoke-IcaclsCommand -ArgumentList $arguments
            if ($result.ExitCode -eq 0) { $status = 'Restored' }
            else {
                $status = 'Failed'
                $message = "icacls exited with $($result.ExitCode): $($result.Output)"
                Write-Warning "$($entry.Path): $message"
            }
        }
        else {
            $status = 'Skipped'
            $message = 'Declined by -WhatIf or -Confirm'
        }
        [pscustomobject]@{ Path = $entry.Path; Owner = $entry.Owner; Status = $status; Message = $message }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    try {
        Invoke-FolderOwnerRestore @PSBoundParameters
    }
    catch {
        throw "Owner restore failed: $($_.Exception.Message)"
    }
}
