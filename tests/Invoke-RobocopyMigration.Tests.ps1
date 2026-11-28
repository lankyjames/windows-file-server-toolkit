[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables set in Pester BeforeAll blocks are used in It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub functions declare parameters only so Pester can mock them.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Windows-only cmdlets are stubbed so they can be mocked on Linux.')]
param()

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/migration/Invoke-RobocopyMigration.ps1') -Source 'S' -Destination 'D'
    Set-StrictMode -Version Latest
}

Describe 'Format-RobocopyPath' {
    It 'turns drive roots into X:\.' {
        Format-RobocopyPath -Path 'E:\' | Should -Be 'E:\.'
        Format-RobocopyPath -Path 'E:' | Should -Be 'E:\.'
    }

    It 'removes trailing separators that would escape the closing quote' {
        Format-RobocopyPath -Path '\\fs01.corp.example.com\e$\' | Should -Be '\\fs01.corp.example.com\e$'
        Format-RobocopyPath -Path 'E:\Data\' | Should -Be 'E:\Data'
    }
}

Describe 'Get-RobocopyArgumentList (argument construction)' {
    It 'builds the default incremental update command' {
        $a = Get-RobocopyArgumentList -Source '\\fs01.corp.example.com\data\' -Destination 'E:\Data'
        $a | Should -Be @('\\fs01.corp.example.com\data', 'E:\Data', '/E', '/XO', '/COPY:DAT', '/DCOPY:DAT', '/Z', '/R:2', '/W:5', '/MT:8', '/NP')
    }

    It 'uses /E only for Copy mode and honours tuning parameters' {
        $a = Get-RobocopyArgumentList -Source 'S' -Destination 'D' -Mode Copy -Threads 16 -RetryCount 10 -RetryWaitSeconds 1 -Restartable $false -ShowProgress $true -CopyFlags 'DATSOU'
        $a | Should -Contain '/E'
        $a | Should -Not -Contain '/XO'
        $a | Should -Not -Contain '/Z'
        $a | Should -Not -Contain '/NP'
        $a | Should -Contain '/MT:16'
        $a | Should -Contain '/R:10'
        $a | Should -Contain '/W:1'
        $a | Should -Contain '/COPY:DATSOU'
    }

    It 'refuses Mirror mode without explicit opt-in' {
        { Get-RobocopyArgumentList -Source 'S' -Destination 'D' -Mode Mirror } | Should -Throw '*AllowMirrorDeletes*'
    }

    It 'allows a Mirror dry run with -ListOnly' {
        $a = Get-RobocopyArgumentList -Source 'S' -Destination 'D' -Mode Mirror -ListOnly
        $a | Should -Contain '/MIR'
        $a | Should -Contain '/L'
        $a | Should -Not -Contain '/E'
    }

    It 'allows Mirror with -AllowMirrorDeletes' {
        Get-RobocopyArgumentList -Source 'S' -Destination 'D' -Mode Mirror -AllowMirrorDeletes | Should -Contain '/MIR'
    }

    It 'adds exclusions as separate arguments' {
        $a = @(Get-RobocopyArgumentList -Source 'S' -Destination 'D' -ExcludeDirectory 'Users', '\\fs01.corp.example.com\e$\Temp Files\', '' -ExcludeFile '*.tmp', '~$*')
        $xd = [array]::IndexOf($a, '/XD')
        $a[$xd + 1] | Should -Be 'Users'
        $a[$xd + 2] | Should -Be '\\fs01.corp.example.com\e$\Temp Files'
        $a[$xd + 3] | Should -Be '/XF'
        $a[$xd + 4] | Should -Be '*.tmp'
        $a[$xd + 5] | Should -Be '~$*'
    }

    It 'adds logging with /TEE' {
        $a = Get-RobocopyArgumentList -Source 'S' -Destination 'D' -LogFile 'C:\Logs\robocopy_Main.log'
        $a | Should -Contain '/LOG+:C:\Logs\robocopy_Main.log'
        $a | Should -Contain '/TEE'
    }

    It 'adds monitoring switches and rejects unsafe combinations' {
        $a = Get-RobocopyArgumentList -Source 'S' -Destination 'D' -Monitor -MonitorChangeCount 5 -MonitorMinutes 10
        $a | Should -Contain '/MON:5'
        $a | Should -Contain '/MOT:10'
        { Get-RobocopyArgumentList -Source 'S' -Destination 'D' -Monitor -Mode Mirror -AllowMirrorDeletes } | Should -Throw '*Monitor*'
        { Get-RobocopyArgumentList -Source 'S' -Destination 'D' -Monitor -ListOnly } | Should -Throw '*Monitor*'
    }

    It 'quotes arguments with spaces when rendering the command line' {
        Format-CommandLine -Executable 'robocopy' -ArgumentList @('E:\My Data', 'F:\x', '/E') | Should -Be 'robocopy "E:\My Data" F:\x /E'
    }
}

Describe 'Get-RobocopyExitCodeInfo' {
    It 'treats codes below 8 as success' -ForEach @(
        @{ Code = 0; Success = $true; Text = 'No changes' },
        @{ Code = 1; Success = $true; Text = 'Files copied' },
        @{ Code = 3; Success = $true; Text = 'Extra files' },
        @{ Code = 7; Success = $true; Text = 'Mismatched' },
        @{ Code = 8; Success = $false; Text = 'could not be copied' },
        @{ Code = 16; Success = $false; Text = 'Fatal' }
    ) {
        $info = Get-RobocopyExitCodeInfo -ExitCode $Code
        $info.Success | Should -Be $Success
        $info.Message | Should -Match $Text
    }
}

Describe 'Get-UncShareRoot' {
    It 'extracts the share root of UNC paths only' {
        Get-UncShareRoot -Path '\\fs01.corp.example.com\e$\Users\alex' | Should -Be '\\fs01.corp.example.com\e$'
        Get-UncShareRoot -Path 'E:\Data' | Should -BeNullOrEmpty
    }
}

Describe 'Get-RobocopyJobPlan (synthetic temp tree)' {
    BeforeAll {
        $src = Join-Path -Path $TestDrive -ChildPath 'src'
        foreach ($p in @('Shared/Docs', 'Users/alex.example/My Documents', 'Users/sam.sample/Desktop', 'Users/taylor.test/My Documents')) {
            $null = New-Item -ItemType Directory -Path (Join-Path -Path $src -ChildPath $p) -Force
        }
        $dst = Join-Path -Path $TestDrive -ChildPath 'dst'
    }

    It 'returns a single job without remapping' {
        $jobs = @(Get-RobocopyJobPlan -Source $src -Destination $dst -ExcludeDirectory 'Temp')
        $jobs.Count | Should -Be 1
        $jobs[0].ExcludeDirectory | Should -Be @('Temp')
    }

    It 'splits users and remaps My Documents into Documents' {
        $jobs = @(Get-RobocopyJobPlan -Source $src -Destination $dst -RemapMyDocuments)
        $jobs.Count | Should -Be 4
        $jobs[0].Name | Should -Be 'Main'
        $jobs[0].ExcludeDirectory | Should -Contain (Join-Path -Path $src -ChildPath 'Users')
        $jobs[1].Source | Should -Be (Join-Path -Path $src -ChildPath 'Users')
        $jobs[1].ExcludeDirectory | Should -Contain (Join-Path -Path $src -ChildPath 'Users/alex.example/My Documents')
        $jobs[1].ExcludeDirectory.Count | Should -Be 2
        $jobs[2].Name | Should -Be 'Documents-alex.example'
        $jobs[2].Destination | Should -Be (Join-Path -Path $dst -ChildPath 'Users/alex.example/Documents')
        $jobs[3].Name | Should -Be 'Documents-taylor.test'
    }

    It 'falls back to one job when there is no users folder' {
        $jobs = @(Get-RobocopyJobPlan -Source (Join-Path -Path $src -ChildPath 'Shared') -Destination $dst -RemapMyDocuments -WarningAction SilentlyContinue)
        $jobs.Count | Should -Be 1
    }
}

Describe 'Import-RobocopyJobFile' {
    It 'reads jobs and splits exclusions' {
        $csv = Join-Path -Path $TestDrive -ChildPath 'jobs.csv'
        @(
            [pscustomobject]@{ Name = 'Projects'; Source = '\\fs01.corp.example.com\projects'; Destination = 'E:\Projects'; ExcludeDirectory = 'Temp; Cache' },
            [pscustomobject]@{ Name = ''; Source = '\\fs01.corp.example.com\finance'; Destination = 'E:\Finance'; ExcludeDirectory = '' }
        ) | Export-Csv -LiteralPath $csv -NoTypeInformation
        $jobs = @(Import-RobocopyJobFile -Path $csv)
        $jobs[0].ExcludeDirectory | Should -Be @('Temp', 'Cache')
        $jobs[1].Name | Should -Be 'Job2'
    }
}

Describe 'Invoke-RobocopyMigration (robocopy mocked)' {
    BeforeAll {
        $src = Join-Path -Path $TestDrive -ChildPath 'run-src'
        $null = New-Item -ItemType Directory -Path (Join-Path -Path $src -ChildPath 'Users/alex.example/My Documents') -Force
        $dst = Join-Path -Path $TestDrive -ChildPath 'run-dst'
    }

    BeforeEach {
        Mock Invoke-Robocopy { 1 }
        Mock New-PSDrive { }
        Mock Remove-PSDrive { }
    }

    It 'does not run robocopy under -WhatIf' {
        $results = @(Invoke-RobocopyMigration -Source $src -Destination $dst -WhatIf)
        $results[0].Message | Should -Match 'Not run'
        Should -Invoke Invoke-Robocopy -Times 0 -Exactly
    }

    It 'runs every planned job and interprets exit codes' {
        $logs = Join-Path -Path $TestDrive -ChildPath 'logs'
        $results = @(Invoke-RobocopyMigration -Source $src -Destination $dst -RemapMyDocuments -LogDirectory $logs)
        $results.Count | Should -Be 3
        $results.Success | Should -Be @($true, $true, $true)
        $results[0].CommandLine | Should -Match '/LOG\+:'
        Should -Invoke Invoke-Robocopy -Times 3 -Exactly
        Test-Path -LiteralPath $logs | Should -BeTrue
    }

    It 'passes /L for a dry run' {
        $null = Invoke-RobocopyMigration -Source $src -Destination $dst -ListOnly
        Should -Invoke Invoke-Robocopy -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '/L' }
    }

    It 'reports failures from exit codes 8 and above' {
        Mock Invoke-Robocopy { 8 }
        $results = @(Invoke-RobocopyMigration -Source $src -Destination $dst -WarningAction SilentlyContinue)
        $results[0].Success | Should -BeFalse
    }

    It 'refuses Mirror without opt-in and Mirror with remapping' {
        { Invoke-RobocopyMigration -Source $src -Destination $dst -Mode Mirror } | Should -Throw '*AllowMirrorDeletes*'
        { Invoke-RobocopyMigration -Source $src -Destination $dst -Mode Mirror -AllowMirrorDeletes -RemapMyDocuments } | Should -Throw '*RemapMyDocuments*'
        Should -Invoke Invoke-Robocopy -Times 0 -Exactly
    }

    It 'records an unreachable source without running robocopy' {
        $results = @(Invoke-RobocopyMigration -Source (Join-Path -Path $TestDrive -ChildPath 'nope') -Destination $dst -WarningAction SilentlyContinue)
        $results[0].ExitCode | Should -Be -1
        Should -Invoke Invoke-Robocopy -Times 0 -Exactly
    }

    It 'connects UNC sources with a credential and always disconnects' {
        $cred = [System.Management.Automation.PSCredential]::new('OTHER\svc-migrate', [securestring]::new())
        $null = Invoke-RobocopyMigration -Source '\\fs01.other.example\data' -Destination $dst -SourceCredential $cred -WarningAction SilentlyContinue
        Should -Invoke New-PSDrive -Times 1 -Exactly -ParameterFilter { $Root -eq '\\fs01.other.example\data' -and $Credential.UserName -eq 'OTHER\svc-migrate' }
        Should -Invoke Remove-PSDrive -Times 1 -Exactly
    }
}

Describe 'Job safety validation' {
    It 'detects identical and nested paths in either direction' {
        Test-PathOverlap -PathA 'E:\Data' -PathB 'e:\data\' | Should -BeTrue
        Test-PathOverlap -PathA 'E:\Data' -PathB 'E:\Data\Projects' | Should -BeTrue
        Test-PathOverlap -PathA 'E:\Data\Projects' -PathB 'E:\.' | Should -BeTrue
        Test-PathOverlap -PathA 'E:\Data' -PathB 'E:\DataOld' | Should -BeFalse
        Test-PathOverlap -PathA '\\fs01.corp.example.com\data' -PathB 'E:\Data' | Should -BeFalse
    }

    It 'recognises drive, share and file system roots' {
        foreach ($root in @('E:', 'E:\', 'E:\.', '\\fs01.corp.example.com\data', '\\fs01.corp.example.com\data\', '/')) {
            Test-RootPath -Path $root | Should -BeTrue -Because $root
        }
        Test-RootPath -Path 'E:\Data' | Should -BeFalse
        Test-RootPath -Path '\\fs01.corp.example.com\data\Projects' | Should -BeFalse
    }

    It 'refuses Mirror to a root unless allowed, but allows a dry run' {
        $job = [pscustomobject]@{ Name = 'Bad'; Source = '\\fs01.corp.example.com\data'; Destination = 'E:\' }
        @(Get-RobocopyJobProblem -Job $job -Mode Mirror).Count | Should -Be 1
        @(Get-RobocopyJobProblem -Job $job -Mode Mirror -AllowRootDestination).Count | Should -Be 0
        @(Get-RobocopyJobProblem -Job $job -Mode Mirror -ListOnly).Count | Should -Be 0
        @(Get-RobocopyJobProblem -Job $job -Mode Update).Count | Should -Be 0
    }

    It 'refuses overlapping source and destination in every mode' {
        $job = [pscustomobject]@{ Name = 'Loop'; Source = 'E:\Data'; Destination = 'E:\Data\Copy' }
        @(Get-RobocopyJobProblem -Job $job -Mode Update) | Should -Match 'contain each other'
    }
}

Describe 'Invoke-RobocopyMigration job file validation (robocopy mocked)' {
    BeforeEach { Mock Invoke-Robocopy { 1 } }

    It 'stops before running any job when one job file row is unsafe' {
        $csv = Join-Path -Path $TestDrive -ChildPath 'unsafe-jobs.csv'
        @(
            [pscustomobject]@{ Name = 'Good'; Source = (Join-Path -Path $TestDrive -ChildPath 'a'); Destination = (Join-Path -Path $TestDrive -ChildPath 'b') },
            [pscustomobject]@{ Name = 'Typo'; Source = '\\fs01.corp.example.com\data'; Destination = 'E:\' }
        ) | Export-Csv -LiteralPath $csv -NoTypeInformation
        { Invoke-RobocopyMigration -JobFile $csv -Mode Mirror -AllowMirrorDeletes } | Should -Throw "*Job 'Typo'*root*"
        Should -Invoke Invoke-Robocopy -Times 0 -Exactly
    }

    It 'prints the job list before a Mirror run' {
        $src = Join-Path -Path $TestDrive -ChildPath 'mirror-src'
        $null = New-Item -ItemType Directory -Path $src -Force
        $null = Invoke-RobocopyMigration -Source $src -Destination (Join-Path -Path $TestDrive -ChildPath 'mirror-dst') -Mode Mirror -AllowMirrorDeletes -WarningVariable warnings -WarningAction SilentlyContinue
        ($warnings -join "`n") | Should -Match 'DELETED'
        Should -Invoke Invoke-Robocopy -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains '/MIR' }
    }
}
