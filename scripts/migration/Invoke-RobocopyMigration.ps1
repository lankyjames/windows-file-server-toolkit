#Requires -Version 5.1
<#
.SYNOPSIS
    Parameterized robocopy wrapper for file server migrations: copy, incremental update,
    opt-in mirror, list-only dry runs, continuous one-way sync, multiple jobs, and an
    optional 'My Documents' to 'Documents' remap for user folders.

.DESCRIPTION
    Builds robocopy command lines from parameters, runs them one after another, logs to a
    file, and interprets robocopy exit codes (0-7 success, 8 and above failure).

    Modes:
      Copy    /E           copy all subfolders; changed files are overwritten.
      Update  /E /XO       (default) copy new files and files newer than the destination.
      Mirror  /MIR         make the destination identical to the source. DELETES files on
                           the destination that are not in the source. Requires
                           -AllowMirrorDeletes unless -ListOnly is used.

    Every job is validated before anything runs: a job whose source and destination are
    the same folder or contain each other is refused in every mode, and a Mirror job whose
    destination is a drive root, a share root or a file system root is refused unless
    -AllowRootDestination is given. Before a Mirror run the full job list is printed as a
    warning.

    -ListOnly adds /L: robocopy lists what it would copy (or delete) without changing
    anything. -WhatIf prints the command lines without running robocopy at all.

    -RemapMyDocuments (single source/destination only) splits the migration into:
      1. the source root, excluding the top-level Users folder;
      2. the Users folder, excluding each user's 'My Documents' folder;
      3. one job per user that copies '<user>\My Documents' into '<user>\Documents'.

    -Monitor keeps robocopy running and re-copies when changes are detected
    (/MON and /MOT), for a continuous one-way sync. It never deletes (Mirror is not
    allowed with -Monitor). Stop it with Ctrl+C.

    -SourceCredential connects to the source share with alternate credentials (for
    example an account in another domain) for the duration of the run, and disconnects
    afterwards. No password is stored or written anywhere.

.PARAMETER Source
    Source folder (UNC path or local path).

.PARAMETER Destination
    Destination folder.

.PARAMETER JobFile
    CSV with Source, Destination and optional Name and ExcludeDirectory columns
    (ExcludeDirectory: names or full paths separated by ';'). Jobs run in order.

.PARAMETER Mode
    Copy, Update (default) or Mirror.

.PARAMETER AllowMirrorDeletes
    Required to run Mirror mode without -ListOnly. Confirms that deletions on the
    destination are intended.

.PARAMETER AllowRootDestination
    Allow Mirror jobs whose destination is a drive root (E:\), a share root
    (\\server\share) or '/'. Without it such jobs are refused.

.PARAMETER ListOnly
    Dry run: add /L so robocopy only lists the actions.

.PARAMETER Threads
    Multithreaded copy (/MT). Default 8.

.PARAMETER RetryCount
    Retries per failed file (/R). Default 2.

.PARAMETER RetryWaitSeconds
    Wait between retries (/W). Default 5.

.PARAMETER ExcludeDirectory
    Folder names or full paths to exclude (/XD).

.PARAMETER ExcludeFile
    File names or wildcards to exclude (/XF).

.PARAMETER CopyFlags
    File properties to copy (/COPY). Default DAT. Use DATSOU to include security, owner
    and auditing information (requires backup rights).

.PARAMETER DirectoryCopyFlags
    Folder properties to copy (/DCOPY). Default DAT.

.PARAMETER Restartable
    Use restartable mode (/Z). Default $true.

.PARAMETER ShowProgress
    Show per-file percentage progress. Default $false (adds /NP).

.PARAMETER LogDirectory
    Folder for robocopy log files (/LOG+ with /TEE). One log per job and run.

.PARAMETER RemapMyDocuments
    Copy each user's 'My Documents' folder into 'Documents' (see description).

.PARAMETER UsersFolderName
    Name of the users folder under the source root. Default 'Users'.

.PARAMETER LegacyDocumentsFolderName
    Name of the legacy documents folder. Default 'My Documents'.

.PARAMETER DocumentsFolderName
    Name of the target documents folder. Default 'Documents'.

.PARAMETER Monitor
    Keep running and copy changes continuously (/MON and /MOT).

.PARAMETER MonitorChangeCount
    /MON value: rerun when more than this many changes are seen. Default 1.

.PARAMETER MonitorMinutes
    /MOT value: rerun at most every N minutes if changed. Default 1.

.PARAMETER SourceCredential
    Credential used to connect to the source share(s).

.PARAMETER ResetSourceConnection
    Remove existing connections to the source share first (avoids system error 1219,
    "multiple connections to a server by the same user, using more than one user name").

.EXAMPLE
    .\Invoke-RobocopyMigration.ps1 -Source '\\fs01.corp.example.com\data' -Destination 'E:\Data' -ListOnly -LogDirectory 'C:\Logs'

    Dry run of an incremental copy, with a log.

.EXAMPLE
    .\Invoke-RobocopyMigration.ps1 -Source '\\fs01.corp.example.com\e$' -Destination 'E:\Data' -RemapMyDocuments -LogDirectory 'C:\Logs'

    Migrates the whole volume and moves each user's 'My Documents' content into 'Documents'.

.EXAMPLE
    .\Invoke-RobocopyMigration.ps1 -Source '\\fs01.other.example\data' -Destination 'E:\Data' -SourceCredential (Get-Credential 'OTHER\svc-migrate') -Monitor -ExcludeDirectory 'Users'

    Continuous one-way sync from a share in another domain, never deleting anything.

.EXAMPLE
    .\Invoke-RobocopyMigration.ps1 -JobFile .\robocopy-jobs.csv -Mode Mirror -AllowMirrorDeletes -LogDirectory 'C:\Logs'

    Final cut-over pass that mirrors every job (deletes extra files on the destination).

.NOTES
    Windows only (robocopy.exe). Copying administrative shares needs administrative rights
    on the source. Always run a -ListOnly pass before a Mirror run.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium', DefaultParameterSetName = 'Single')]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Single')]
    [ValidateNotNullOrEmpty()]
    [string]$Source,

    [Parameter(Mandatory, Position = 1, ParameterSetName = 'Single')]
    [ValidateNotNullOrEmpty()]
    [string]$Destination,

    [Parameter(Mandatory, ParameterSetName = 'JobFile')]
    [ValidateNotNullOrEmpty()]
    [string]$JobFile,

    [ValidateSet('Copy', 'Update', 'Mirror')]
    [string]$Mode = 'Update',

    [switch]$AllowMirrorDeletes,

    [switch]$AllowRootDestination,

    [switch]$ListOnly,

    [ValidateRange(1, 128)]
    [int]$Threads = 8,

    [ValidateRange(0, 1000)]
    [int]$RetryCount = 2,

    [ValidateRange(0, 3600)]
    [int]$RetryWaitSeconds = 5,

    [AllowEmptyCollection()]
    [string[]]$ExcludeDirectory = @(),

    [AllowEmptyCollection()]
    [string[]]$ExcludeFile = @(),

    [ValidatePattern('^[DATSOUX]+$')]
    [string]$CopyFlags = 'DAT',

    [ValidatePattern('^[DATEX]+$')]
    [string]$DirectoryCopyFlags = 'DAT',

    [bool]$Restartable = $true,

    [bool]$ShowProgress = $false,

    [string]$LogDirectory,

    [Parameter(ParameterSetName = 'Single')]
    [switch]$RemapMyDocuments,

    [ValidateNotNullOrEmpty()]
    [string]$UsersFolderName = 'Users',

    [ValidateNotNullOrEmpty()]
    [string]$LegacyDocumentsFolderName = 'My Documents',

    [ValidateNotNullOrEmpty()]
    [string]$DocumentsFolderName = 'Documents',

    [Parameter(ParameterSetName = 'Single')]
    [switch]$Monitor,

    [ValidateRange(1, 1000000)]
    [int]$MonitorChangeCount = 1,

    [ValidateRange(1, 1440)]
    [int]$MonitorMinutes = 1,

    [System.Management.Automation.PSCredential]
    [System.Management.Automation.Credential()]
    $SourceCredential = [System.Management.Automation.PSCredential]::Empty,

    [switch]$ResetSourceConnection
)

function Format-RobocopyPath {
    <#
    .SYNOPSIS
        Normalizes a path for robocopy: removes trailing separators (a trailing backslash
        inside quotes escapes the quote) and turns a drive root into 'X:\.'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    if ($Path -match '^[A-Za-z]:\\?$') { return ($Path.Substring(0, 2) + '\.') }
    $trimmed = $Path.TrimEnd('\', '/')
    if ([string]::IsNullOrEmpty($trimmed)) { return $Path }
    return $trimmed
}

function Get-RobocopyArgumentList {
    <#
    .SYNOPSIS
        Builds the robocopy argument array for one job.
    .DESCRIPTION
        Throws when Mirror mode is requested without -AllowMirrorDeletes (unless -ListOnly),
        or when monitoring is combined with Mirror or -ListOnly.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [ValidateSet('Copy', 'Update', 'Mirror')][string]$Mode = 'Update',
        [switch]$AllowMirrorDeletes,
        [switch]$ListOnly,
        [ValidateRange(1, 128)][int]$Threads = 8,
        [ValidateRange(0, 1000)][int]$RetryCount = 2,
        [ValidateRange(0, 3600)][int]$RetryWaitSeconds = 5,
        [AllowEmptyCollection()][string[]]$ExcludeDirectory = @(),
        [AllowEmptyCollection()][string[]]$ExcludeFile = @(),
        [string]$CopyFlags = 'DAT',
        [string]$DirectoryCopyFlags = 'DAT',
        [bool]$Restartable = $true,
        [bool]$ShowProgress = $false,
        [string]$LogFile,
        [switch]$Monitor,
        [int]$MonitorChangeCount = 1,
        [int]$MonitorMinutes = 1
    )

    if ($Mode -eq 'Mirror' -and -not $ListOnly -and -not $AllowMirrorDeletes) {
        throw 'Mirror mode deletes files on the destination. Add -AllowMirrorDeletes to confirm, or use -ListOnly to preview.'
    }
    if ($Monitor -and $Mode -eq 'Mirror') { throw 'Monitor mode cannot be combined with Mirror mode.' }
    if ($Monitor -and $ListOnly) { throw 'Monitor mode cannot be combined with -ListOnly.' }

    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.Add((Format-RobocopyPath -Path $Source))
    $arguments.Add((Format-RobocopyPath -Path $Destination))

    switch ($Mode) {
        'Copy' { $arguments.Add('/E') }
        'Update' { $arguments.Add('/E'); $arguments.Add('/XO') }
        'Mirror' { $arguments.Add('/MIR') }
    }
    $arguments.Add("/COPY:$CopyFlags")
    $arguments.Add("/DCOPY:$DirectoryCopyFlags")
    if ($Restartable) { $arguments.Add('/Z') }
    $arguments.Add("/R:$RetryCount")
    $arguments.Add("/W:$RetryWaitSeconds")
    $arguments.Add("/MT:$Threads")

    $dirs = @($ExcludeDirectory | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($dirs.Count -gt 0) {
        $arguments.Add('/XD')
        foreach ($d in $dirs) { $arguments.Add((Format-RobocopyPath -Path $d)) }
    }
    $files = @($ExcludeFile | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($files.Count -gt 0) {
        $arguments.Add('/XF')
        foreach ($f in $files) { $arguments.Add($f) }
    }

    if ($ListOnly) { $arguments.Add('/L') }
    if (-not $ShowProgress) { $arguments.Add('/NP') }
    if ($LogFile) {
        $arguments.Add("/LOG+:$LogFile")
        $arguments.Add('/TEE')
    }
    if ($Monitor) {
        $arguments.Add("/MON:$MonitorChangeCount")
        $arguments.Add("/MOT:$MonitorMinutes")
    }
    return $arguments.ToArray()
}

function Format-CommandLine {
    <#
    .SYNOPSIS
        Renders an executable and arguments as a readable command line (quotes as needed).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Executable,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ArgumentList
    )

    $parts = foreach ($a in $ArgumentList) {
        if ($a -match '\s') { '"{0}"' -f $a } else { $a }
    }
    return (@($Executable) + @($parts)) -join ' '
}

function Get-RobocopyExitCodeInfo {
    <#
    .SYNOPSIS
        Interprets a robocopy exit code (a bit field). Codes below 8 are success.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][int]$ExitCode)

    $messages = [System.Collections.Generic.List[string]]::new()
    if ($ExitCode -eq 0) { $messages.Add('No changes: source and destination are in sync') }
    if ($ExitCode -band 1) { $messages.Add('Files copied') }
    if ($ExitCode -band 2) { $messages.Add('Extra files or folders found on the destination') }
    if ($ExitCode -band 4) { $messages.Add('Mismatched files or folders found') }
    if ($ExitCode -band 8) { $messages.Add('Some files or folders could not be copied') }
    if ($ExitCode -band 16) { $messages.Add('Fatal error: no files copied (check paths and permissions)') }
    if ($ExitCode -lt 0) { $messages.Add('Robocopy did not run') }
    [pscustomobject]@{
        ExitCode = $ExitCode
        Success  = ($ExitCode -ge 0 -and $ExitCode -lt 8)
        Message  = $messages -join '; '
    }
}

function Get-UncShareRoot {
    <#
    .SYNOPSIS
        Returns '\\server\share' for a UNC path, or $null for a local path.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    if ($Path -match '^\\\\([^\\]+)\\([^\\]+)') { return ('\\{0}\{1}' -f $Matches[1], $Matches[2]) }
    return $null
}

function Test-PathOverlap {
    <#
    .SYNOPSIS
        Returns $true when two paths are the same folder or one contains the other
        (case-insensitive, either separator).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$PathA,
        [Parameter(Mandatory)][string]$PathB
    )

    $a = $PathA.TrimEnd('\', '/')
    $b = $PathB.TrimEnd('\', '/')
    if ($a.EndsWith('\.')) { $a = $a.Substring(0, $a.Length - 2) }
    if ($b.EndsWith('\.')) { $b = $b.Substring(0, $b.Length - 2) }
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    if ($a.Equals($b, $comparison)) { return $true }
    foreach ($separator in @('\', '/')) {
        if ($b.StartsWith($a + $separator, $comparison) -or $a.StartsWith($b + $separator, $comparison)) { return $true }
    }
    return $false
}

function Test-RootPath {
    <#
    .SYNOPSIS
        Returns $true for a drive root (E:, E:\, E:\.), a share root (\\server\share) or '/'.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Path)

    if ($Path -match '^[A-Za-z]:(\\\.?)?\\?$') { return $true }
    if ($Path.Trim() -eq '/') { return $true }
    $trimmed = $Path.TrimEnd('\', '/')
    if ($trimmed.EndsWith('\.')) { $trimmed = $trimmed.Substring(0, $trimmed.Length - 2) }
    $shareRoot = Get-UncShareRoot -Path $trimmed
    return ($null -ne $shareRoot -and $shareRoot.Equals($trimmed, [System.StringComparison]::OrdinalIgnoreCase))
}

function Get-RobocopyJobProblem {
    <#
    .SYNOPSIS
        Returns the reasons a job must not run (empty when the job is safe).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][object]$Job,
        [ValidateSet('Copy', 'Update', 'Mirror')][string]$Mode = 'Update',
        [switch]$ListOnly,
        [switch]$AllowRootDestination
    )

    if (Test-PathOverlap -PathA $Job.Source -PathB $Job.Destination) {
        "Job '$($Job.Name)': source and destination are the same folder or contain each other"
    }
    if ($Mode -eq 'Mirror' -and -not $ListOnly -and -not $AllowRootDestination -and (Test-RootPath -Path $Job.Destination)) {
        "Job '$($Job.Name)': Mirror destination '$($Job.Destination)' is a drive or share root (use -AllowRootDestination if this is intended)"
    }
}

function Get-RobocopyJobPlan {
    <#
    .SYNOPSIS
        Returns the list of robocopy jobs for one source/destination pair, optionally
        splitting out each user's legacy documents folder.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [AllowEmptyCollection()][string[]]$ExcludeDirectory = @(),
        [switch]$RemapMyDocuments,
        [string]$UsersFolderName = 'Users',
        [string]$LegacyDocumentsFolderName = 'My Documents',
        [string]$DocumentsFolderName = 'Documents'
    )

    $mainJob = [pscustomobject]@{ Name = 'Main'; Source = $Source; Destination = $Destination; ExcludeDirectory = @($ExcludeDirectory) }
    if (-not $RemapMyDocuments) { return $mainJob }

    $sourceUsers = Join-Path -Path $Source -ChildPath $UsersFolderName
    if (-not (Test-Path -LiteralPath $sourceUsers -PathType Container)) {
        Write-Warning "No '$UsersFolderName' folder under '$Source'; running a single job without remapping."
        return $mainJob
    }
    $destinationUsers = Join-Path -Path $Destination -ChildPath $UsersFolderName

    $remaps = @(foreach ($user in @(Get-ChildItem -LiteralPath $sourceUsers -Directory | Sort-Object -Property Name)) {
            $legacy = Join-Path -Path $user.FullName -ChildPath $LegacyDocumentsFolderName
            if (Test-Path -LiteralPath $legacy -PathType Container) {
                [pscustomobject]@{
                    User        = $user.Name
                    Source      = $legacy
                    Destination = Join-Path -Path (Join-Path -Path $destinationUsers -ChildPath $user.Name) -ChildPath $DocumentsFolderName
                }
            }
        })

    # 1) Everything except the top-level users folder (full path, so other folders that
    #    happen to be called 'Users' deeper in the tree are still copied).
    [pscustomobject]@{ Name = 'Main'; Source = $Source; Destination = $Destination; ExcludeDirectory = @($ExcludeDirectory) + @($sourceUsers) }
    # 2) The users tree without each user's legacy documents folder.
    [pscustomobject]@{ Name = $UsersFolderName; Source = $sourceUsers; Destination = $destinationUsers; ExcludeDirectory = @($ExcludeDirectory) + @($remaps | ForEach-Object { $_.Source }) }
    # 3) Each legacy documents folder into the new documents folder.
    foreach ($remap in $remaps) {
        [pscustomobject]@{ Name = "$DocumentsFolderName-$($remap.User)"; Source = $remap.Source; Destination = $remap.Destination; ExcludeDirectory = @($ExcludeDirectory) }
    }
}

function Import-RobocopyJobFile {
    <#
    .SYNOPSIS
        Reads jobs from a CSV file (Source, Destination, optional Name and ExcludeDirectory).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Job file not found: $Path" }
    $index = 0
    foreach ($row in @(Import-Csv -LiteralPath $Path)) {
        $index++
        if (-not $row.PSObject.Properties['Source'] -or -not $row.PSObject.Properties['Destination'] -or
            [string]::IsNullOrWhiteSpace($row.Source) -or [string]::IsNullOrWhiteSpace($row.Destination)) {
            throw "Job file row $index needs Source and Destination values."
        }
        $name = if ($row.PSObject.Properties['Name'] -and $row.Name) { [string]$row.Name } else { "Job$index" }
        $excludes = @()
        if ($row.PSObject.Properties['ExcludeDirectory'] -and $row.ExcludeDirectory) {
            $excludes = @(([string]$row.ExcludeDirectory).Split(';') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        [pscustomobject]@{ Name = $name; Source = [string]$row.Source; Destination = [string]$row.Destination; ExcludeDirectory = $excludes }
    }
}

function Invoke-Robocopy {
    <#
    .SYNOPSIS
        Runs robocopy.exe, streams its console output to the host, and returns the exit code.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][string[]]$ArgumentList)

    & robocopy.exe @ArgumentList | Out-Host
    return $LASTEXITCODE
}

function Remove-ShareConnection {
    <#
    .SYNOPSIS
        Removes an existing SMB connection to a share (net use /delete).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$ShareRoot)

    if ($PSCmdlet.ShouldProcess($ShareRoot, 'Remove existing SMB connection')) {
        $null = & net.exe use $ShareRoot /delete /y 2>&1
        Write-Verbose "net use /delete for $ShareRoot exited with $LASTEXITCODE"
    }
}

function Invoke-RobocopyMigration {
    <#
    .SYNOPSIS
        Main entry point; see the script help for parameter descriptions.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium', DefaultParameterSetName = 'Single')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Single')][string]$Source,
        [Parameter(Mandatory, ParameterSetName = 'Single')][string]$Destination,
        [Parameter(Mandatory, ParameterSetName = 'JobFile')][string]$JobFile,
        [ValidateSet('Copy', 'Update', 'Mirror')][string]$Mode = 'Update',
        [switch]$AllowMirrorDeletes,
        [switch]$AllowRootDestination,
        [switch]$ListOnly,
        [int]$Threads = 8,
        [int]$RetryCount = 2,
        [int]$RetryWaitSeconds = 5,
        [AllowEmptyCollection()][string[]]$ExcludeDirectory = @(),
        [AllowEmptyCollection()][string[]]$ExcludeFile = @(),
        [string]$CopyFlags = 'DAT',
        [string]$DirectoryCopyFlags = 'DAT',
        [bool]$Restartable = $true,
        [bool]$ShowProgress = $false,
        [string]$LogDirectory,
        [Parameter(ParameterSetName = 'Single')][switch]$RemapMyDocuments,
        [string]$UsersFolderName = 'Users',
        [string]$LegacyDocumentsFolderName = 'My Documents',
        [string]$DocumentsFolderName = 'Documents',
        [Parameter(ParameterSetName = 'Single')][switch]$Monitor,
        [int]$MonitorChangeCount = 1,
        [int]$MonitorMinutes = 1,
        [System.Management.Automation.PSCredential]
        [System.Management.Automation.Credential()]
        $SourceCredential = [System.Management.Automation.PSCredential]::Empty,
        [switch]$ResetSourceConnection
    )

    if ($Mode -eq 'Mirror' -and -not $ListOnly -and -not $AllowMirrorDeletes) {
        throw 'Mirror mode deletes files on the destination. Add -AllowMirrorDeletes to confirm, or use -ListOnly to preview.'
    }
    if ($RemapMyDocuments -and $Mode -eq 'Mirror') {
        throw 'Mirror mode cannot be combined with -RemapMyDocuments: mirroring the users tree would delete the remapped Documents folders.'
    }
    if ($RemapMyDocuments -and $Monitor) { throw '-Monitor cannot be combined with -RemapMyDocuments.' }

    $useCredential = $null -ne $SourceCredential -and $SourceCredential -ne [System.Management.Automation.PSCredential]::Empty
    $connectedDrives = [System.Collections.Generic.List[string]]::new()
    $jobSources = if ($PSCmdlet.ParameterSetName -eq 'JobFile') { @(Import-RobocopyJobFile -Path $JobFile) } else { @([pscustomobject]@{ Source = $Source }) }
    $shareRoots = @($jobSources | ForEach-Object { Get-UncShareRoot -Path $_.Source } | Where-Object { $_ } | Sort-Object -Unique)

    try {
        foreach ($root in $shareRoots) {
            if ($ResetSourceConnection) { Remove-ShareConnection -ShareRoot $root }
            if ($useCredential -and $PSCmdlet.ShouldProcess($root, "Connect as $($SourceCredential.UserName)")) {
                $driveName = 'RoboSrc' + [guid]::NewGuid().ToString('N').Substring(0, 8)
                $null = New-PSDrive -Name $driveName -PSProvider FileSystem -Root $root -Credential $SourceCredential -ErrorAction Stop
                $connectedDrives.Add($driveName)
                Write-Verbose "Connected to $root as $($SourceCredential.UserName)"
            }
        }

        $jobs = if ($PSCmdlet.ParameterSetName -eq 'JobFile') {
            $jobSources
        }
        else {
            @(Get-RobocopyJobPlan -Source $Source -Destination $Destination -ExcludeDirectory $ExcludeDirectory -RemapMyDocuments:$RemapMyDocuments `
                    -UsersFolderName $UsersFolderName -LegacyDocumentsFolderName $LegacyDocumentsFolderName -DocumentsFolderName $DocumentsFolderName)
        }

        $problems = @(foreach ($job in $jobs) {
                Get-RobocopyJobProblem -Job $job -Mode $Mode -ListOnly:$ListOnly -AllowRootDestination:$AllowRootDestination
            })
        if ($problems.Count -gt 0) {
            throw ("Refusing to run. " + ($problems -join '; '))
        }
        if ($Mode -eq 'Mirror' -and -not $ListOnly) {
            $jobList = ($jobs | ForEach-Object { "  $($_.Name): $($_.Source) -> $($_.Destination)" }) -join [System.Environment]::NewLine
            Write-Warning ("Mirror run: files on these destinations that are not in the source will be DELETED:" + [System.Environment]::NewLine + $jobList)
        }

        if ($LogDirectory -and -not (Test-Path -LiteralPath $LogDirectory -PathType Container)) {
            $null = New-Item -Path $LogDirectory -ItemType Directory -Force
        }
        $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'

        foreach ($job in $jobs) {
            $logFile = $null
            if ($LogDirectory) {
                $safeName = $job.Name -replace '[^\w.-]', '_'
                $logFile = Join-Path -Path $LogDirectory -ChildPath ('robocopy_{0}_{1}.log' -f $safeName, $timestamp)
            }
            $excludes = @($job.ExcludeDirectory)
            if ($PSCmdlet.ParameterSetName -eq 'JobFile') { $excludes += $ExcludeDirectory }

            $argumentParams = @{
                Source             = $job.Source
                Destination        = $job.Destination
                Mode               = $Mode
                AllowMirrorDeletes = $AllowMirrorDeletes
                ListOnly           = $ListOnly
                Threads            = $Threads
                RetryCount         = $RetryCount
                RetryWaitSeconds   = $RetryWaitSeconds
                ExcludeDirectory   = $excludes
                ExcludeFile        = $ExcludeFile
                CopyFlags          = $CopyFlags
                DirectoryCopyFlags = $DirectoryCopyFlags
                Restartable        = $Restartable
                ShowProgress       = $ShowProgress
                LogFile            = $logFile
                Monitor            = $Monitor
                MonitorChangeCount = $MonitorChangeCount
                MonitorMinutes     = $MonitorMinutes
            }
            $arguments = Get-RobocopyArgumentList @argumentParams
            $commandLine = Format-CommandLine -Executable 'robocopy' -ArgumentList $arguments

            $record = [ordered]@{
                Job         = $job.Name
                Source      = $job.Source
                Destination = $job.Destination
                Mode        = if ($ListOnly) { "$Mode (list only)" } else { $Mode }
                ExitCode    = $null
                Success     = $false
                Message     = ''
                LogFile     = $logFile
                CommandLine = $commandLine
            }

            if (-not $PSCmdlet.ShouldProcess($job.Destination, $commandLine)) {
                $record.Message = 'Not run (-WhatIf or declined)'
                [pscustomobject]$record
                continue
            }
            if (-not (Test-Path -LiteralPath $job.Source -PathType Container)) {
                $record.ExitCode = -1
                $record.Message = "Source not reachable: $($job.Source)"
                Write-Warning $record.Message
                [pscustomobject]$record
                continue
            }

            Write-Verbose "Running: $commandLine"
            $exitCode = Invoke-Robocopy -ArgumentList $arguments
            $info = Get-RobocopyExitCodeInfo -ExitCode $exitCode
            $record.ExitCode = $info.ExitCode
            $record.Success = $info.Success
            $record.Message = $info.Message
            if (-not $info.Success) { Write-Warning "Job '$($job.Name)' failed: $($info.Message) (exit $exitCode)" }
            [pscustomobject]$record
        }
    }
    finally {
        foreach ($drive in $connectedDrives) {
            Remove-PSDrive -Name $drive -Force -ErrorAction SilentlyContinue
            Write-Verbose "Disconnected drive $drive"
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    try {
        $results = @(Invoke-RobocopyMigration @PSBoundParameters)
        $results
        if (@($results | Where-Object { $null -ne $_.ExitCode -and -not $_.Success }).Count -gt 0) { exit 1 }
    }
    catch {
        throw "Robocopy migration failed: $($_.Exception.Message)"
    }
}
