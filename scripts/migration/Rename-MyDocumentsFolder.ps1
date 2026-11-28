#Requires -Version 5.1
<#
.SYNOPSIS
    Renames each user's legacy 'My Documents' folder to 'Documents'. Preview by default.

.DESCRIPTION
    Looks for '<Path>\<user>\My Documents' (one level below -Path by default) and renames
    it to 'Documents'. When a 'Documents' folder already exists for that user the folder
    is skipped and reported, so nothing is merged or overwritten. Run this on the
    destination before a migration pass that copies into 'Documents'.

    Without -Apply the script only lists the planned renames.

.PARAMETER Path
    Folder that contains one subfolder per user.

.PARAMETER LegacyName
    Name of the legacy folder. Default 'My Documents'.

.PARAMETER NewName
    New folder name. Default 'Documents'.

.PARAMETER Apply
    Rename the folders. Without this switch the script only previews.

.EXAMPLE
    .\Rename-MyDocumentsFolder.ps1 -Path 'E:\Data\Users'

.EXAMPLE
    .\Rename-MyDocumentsFolder.ps1 -Path 'E:\Data\Users' -Apply

.NOTES
    Needs modify rights on the user folders.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Path,

    [ValidateNotNullOrEmpty()]
    [string]$LegacyName = 'My Documents',

    [ValidateNotNullOrEmpty()]
    [ValidatePattern('^[^\\/:*?"<>|]+$')]
    [string]$NewName = 'Documents',

    [switch]$Apply
)

function Invoke-MyDocumentsRename {
    <#
    .SYNOPSIS
        Main entry point; see the script help for parameter descriptions.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$LegacyName = 'My Documents',
        [string]$NewName = 'Documents',
        [switch]$Apply
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { throw "Path not found or not a folder: $Path" }
    if (-not $Apply) { Write-Warning 'Preview mode: nothing will be renamed. Re-run with -Apply.' }

    foreach ($user in @(Get-ChildItem -LiteralPath $Path -Directory | Sort-Object -Property Name)) {
        $legacy = Join-Path -Path $user.FullName -ChildPath $LegacyName
        if (-not (Test-Path -LiteralPath $legacy -PathType Container)) { continue }
        $target = Join-Path -Path $user.FullName -ChildPath $NewName

        $status = ''
        $message = ''
        if (Test-Path -LiteralPath $target) {
            $status = 'Skipped'
            $message = "'$NewName' already exists"
        }
        elseif (-not $Apply) {
            $status = 'Planned'
        }
        elseif ($PSCmdlet.ShouldProcess($legacy, "Rename to $NewName")) {
            try {
                Rename-Item -LiteralPath $legacy -NewName $NewName -ErrorAction Stop
                $status = 'Renamed'
            }
            catch {
                $status = 'Failed'
                $message = $_.Exception.Message
                Write-Warning "Failed to rename '$legacy': $message"
            }
        }
        else {
            $status = 'Skipped'
            $message = 'Declined by -WhatIf or -Confirm'
        }
        [pscustomobject]@{ User = $user.Name; From = $legacy; To = $target; Status = $status; Message = $message }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    try {
        Invoke-MyDocumentsRename @PSBoundParameters
    }
    catch {
        throw "Rename failed: $($_.Exception.Message)"
    }
}
