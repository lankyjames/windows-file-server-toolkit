[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables set in Pester BeforeAll blocks are used in It blocks.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub functions declare parameters only so Pester can mock them.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Windows-only cmdlets are stubbed so they can be mocked on Linux.')]
param()

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'TestHelpers.ps1')
    $script:ScriptPath = Join-Path -Path $PSScriptRoot -ChildPath '../scripts/permissions/Get-FolderPermissionReport.ps1'
    . $script:ScriptPath -Path $PSScriptRoot
    Set-StrictMode -Version Latest

    if (-not (Get-Command -Name Get-Acl -ErrorAction SilentlyContinue)) {
        function Get-Acl { [CmdletBinding()] param([string]$LiteralPath) }
    }
    function Get-SmbShare { [CmdletBinding()] param() }
    function Get-SmbShareAccess { [CmdletBinding()] param([string]$Name) }

    function ConvertTo-XmlDocument {
        param([string]$Html)
        [xml]($Html -replace '^<!DOCTYPE html>\s*', '')
    }
}

Describe 'Path helpers' {
    It 'computes depth below a Windows root' {
        Get-PathDepth -Path 'E:\Data\Projects' -RootPath 'E:\' | Should -Be 2
        Get-PathDepth -Path 'E:\Data' -RootPath 'E:' | Should -Be 1
        Get-PathDepth -Path 'E:\' -RootPath 'E:\' | Should -Be 0
    }

    It 'computes depth below a POSIX root' {
        Get-PathDepth -Path '/srv/share/a/b' -RootPath '/srv/share/' | Should -Be 2
    }

    It 'returns parent paths for both separators' {
        Get-ParentPath -Path 'E:\Data\Projects' | Should -Be 'E:\Data'
        Get-ParentPath -Path 'E:\Data' | Should -Be 'E:'
        Get-ParentPath -Path '/srv' | Should -Be '/'
    }

    It 'returns the leaf, or the root itself' {
        Get-PathLeaf -Path 'E:\Data\Projects\' | Should -Be 'Projects'
        Get-PathLeaf -Path 'E:\' | Should -Be 'E:'
    }

    It 'detects paths inside a root without prefix false positives' {
        Test-PathWithinRoot -Path 'D:\Shares\Data\Sub' -RootPath 'D:\Shares' | Should -BeTrue
        Test-PathWithinRoot -Path 'd:\shares' -RootPath 'D:\Shares\' | Should -BeTrue
        Test-PathWithinRoot -Path 'D:\SharesOld' -RootPath 'D:\Shares' | Should -BeFalse
    }
}

Describe 'Get-FolderInventory (synthetic temp tree)' {
    BeforeAll {
        $root = Join-Path -Path $TestDrive -ChildPath 'root'
        foreach ($p in @('Alpha/Alpha1/Alpha1x', 'Beta', '$RECYCLE.BIN/hidden')) {
            $null = New-Item -ItemType Directory -Path (Join-Path -Path $root -ChildPath $p) -Force
        }
    }

    It 'returns only the root at depth 0' {
        $result = @(Get-FolderInventory -RootPath $root -MaxDepth 0)
        $result.Count | Should -Be 1
        $result[0].Depth | Should -Be 0
    }

    It 'limits the walk to MaxDepth and skips excluded folders' {
        $result = @(Get-FolderInventory -RootPath $root -MaxDepth 2 -ExcludeFolderName '$RECYCLE.BIN')
        $names = $result | ForEach-Object { Split-Path -Path $_.Path -Leaf }
        $names | Should -Contain 'Alpha1'
        $names | Should -Not -Contain 'Alpha1x'
        $names | Should -Not -Contain '$RECYCLE.BIN'
        $result.Count | Should -Be 4
        ($result | Where-Object { $_.Path -like '*Alpha1' }).Depth | Should -Be 2
    }
}

Describe 'ConvertTo-PermissionRow (permission flattening)' {
    It 'drops excluded identities case-insensitively and keeps one row per entry' {
        $acl = New-TestAcl -Ace @(
            (New-TestAce -Identity 'NT AUTHORITY\SYSTEM' -Rights 'FullControl'),
            (New-TestAce -Identity 'builtin\administrators' -Rights 'FullControl'),
            (New-TestAce -Identity 'CORP\ACL-Projects-Modify' -Inherited $true),
            (New-TestAce -Identity 'CORP\alex.example' -Rights 'FullControl')
        )
        $rows = @(ConvertTo-PermissionRow -FolderPath 'D:\Shares\Projects' -Depth 1 -Acl $acl -ExcludeIdentity 'NT AUTHORITY\SYSTEM', 'BUILTIN\Administrators')
        $rows.Count | Should -Be 2
        $rows[0].Identity | Should -Be 'CORP\ACL-Projects-Modify'
        $rows[1].Identity | Should -Be 'CORP\alex.example'
        $rows[0].IsInheritedAce | Should -Be 'Yes'
        $rows[1].IsInheritedAce | Should -Be 'No'
        $rows[0].InheritsFromParent | Should -Be 'Yes'
        $rows[0].Owner | Should -Be 'CORP\owner.example'
        $rows[0].Depth | Should -Be 1
    }

    It 'marks protected folders as not inheriting' {
        $acl = New-TestAcl -Protected $true -Ace @(New-TestAce -Identity 'CORP\alex.example')
        (ConvertTo-PermissionRow -FolderPath 'X' -Acl $acl).InheritsFromParent | Should -Be 'No'
    }

    It 'emits a note row when every entry is excluded' {
        $acl = New-TestAcl -Ace @(New-TestAce -Identity 'NT AUTHORITY\SYSTEM')
        $rows = @(ConvertTo-PermissionRow -FolderPath 'X' -Acl $acl -ExcludeIdentity 'NT AUTHORITY\SYSTEM')
        $rows.Count | Should -Be 1
        $rows[0].Note | Should -Be 'All entries excluded by identity filter'
        $rows[0].Identity | Should -BeNullOrEmpty
    }

    It 'emits a note row when no access rules exist' {
        (ConvertTo-PermissionRow -FolderPath 'X' -Acl (New-TestAcl)).Note | Should -Be 'No access rules returned'
    }
}

Describe 'Get-FolderPermissionRow (Get-Acl mocked)' {
    It 'records an ERROR row when an ACL cannot be read' {
        Mock Get-Acl { throw 'Access is denied' } -ParameterFilter { $LiteralPath -like '*Locked' }
        Mock Get-Acl { New-TestAcl -Ace @(New-TestAce -Identity 'CORP\alex.example') }
        $folders = @(
            [pscustomobject]@{ Path = 'D:\Shares'; Depth = 0 },
            [pscustomobject]@{ Path = 'D:\Shares\Locked'; Depth = 1 }
        )
        $rows = @(Get-FolderPermissionRow -Folder $folders -WarningAction SilentlyContinue)
        $rows.Count | Should -Be 2
        $rows[1].Note | Should -BeLike 'ERROR: *Access is denied*'
    }

    It 'skips the root ACL with -ExcludeRoot' {
        Mock Get-Acl { New-TestAcl -Ace @(New-TestAce -Identity 'CORP\alex.example') }
        $folders = @([pscustomobject]@{ Path = 'D:\Shares'; Depth = 0 }, [pscustomobject]@{ Path = 'D:\Shares\A'; Depth = 1 })
        $rows = @(Get-FolderPermissionRow -Folder $folders -ExcludeRoot)
        $rows[0].Note | Should -Match 'ExcludeRoot'
        Should -Invoke Get-Acl -Times 1 -Exactly
    }
}

Describe 'ConvertTo-PermissionTree (report tree building)' {
    BeforeAll {
        $folders = @(
            [pscustomobject]@{ Path = 'D:\Shares'; Depth = 0 },
            [pscustomobject]@{ Path = 'D:\Shares\Zeta'; Depth = 1 },
            [pscustomobject]@{ Path = 'D:\Shares\Alpha'; Depth = 1 },
            [pscustomobject]@{ Path = 'D:\Shares\Alpha\Sub'; Depth = 2 }
        )
        $rows = @(
            (ConvertTo-PermissionRow -FolderPath 'D:\Shares' -Acl (New-TestAcl -Ace @(New-TestAce -Identity 'CORP\ACL-All-Read'))),
            (ConvertTo-PermissionRow -FolderPath 'd:\shares\alpha' -Depth 1 -Acl (New-TestAcl -Protected $true -Ace @(New-TestAce -Identity 'CORP\ACL-Alpha-Modify'))),
            (ConvertTo-PermissionRow -FolderPath 'D:\Shares\Alpha\Sub' -Depth 2 -Acl (New-TestAcl -Ace @(New-TestAce -Identity 'CORP\ACL-Alpha-Modify' -Inherited $true)))
        )
        $tree = ConvertTo-PermissionTree -RootPath 'D:\Shares\' -Folder $folders -PermissionRow $rows
    }

    It 'nests children under their parents, sorted by name' {
        $tree.Path | Should -Be 'D:\Shares'
        @($tree.Children).Count | Should -Be 2
        $tree.Children[0].Name | Should -Be 'Alpha'
        $tree.Children[1].Name | Should -Be 'Zeta'
        $tree.Children[0].Children[0].Name | Should -Be 'Sub'
        $tree.Children[0].Children[0].Depth | Should -Be 2
    }

    It 'attaches rows case-insensitively and maps inheritance' {
        $alpha = $tree.Children[0]
        @($alpha.Aces).Count | Should -Be 1
        $alpha.Inherits | Should -BeFalse
        $tree.Inherits | Should -BeTrue
        $tree.Children[1].Inherits | Should -BeNullOrEmpty
    }
}

Describe 'ConvertTo-PermissionReportHtml (HTML structure)' {
    BeforeAll {
        $folders = @(
            [pscustomobject]@{ Path = 'D:\Shares'; Depth = 0 },
            [pscustomobject]@{ Path = 'D:\Shares\Alpha'; Depth = 1 },
            [pscustomobject]@{ Path = 'D:\Shares\Alpha\Sub'; Depth = 2 },
            [pscustomobject]@{ Path = 'D:\Shares\R&D <test>'; Depth = 1 }
        )
        $rows = @(
            (ConvertTo-PermissionRow -FolderPath 'D:\Shares\Alpha' -Depth 1 -Acl (New-TestAcl -Ace @(New-TestAce -Identity 'CORP\<script>alert(1)</script>'))),
            (ConvertTo-PermissionRow -FolderPath 'D:\Shares' -Acl (New-TestAcl -Ace @(New-TestAce -Identity 'CORP\ACL-All-Read')))
        )
        $tree = ConvertTo-PermissionTree -RootPath 'D:\Shares' -Folder $folders -PermissionRow $rows
        $shareRows = @([pscustomobject]@{ ShareName = 'Data'; SharePath = 'D:\Shares'; AccountName = 'Everyone'; AccessControlType = 'Allow'; AccessRight = 'Read'; Note = '' })
        $script:html = ConvertTo-PermissionReportHtml -ReportName 'TESTHOST' -Tree @($tree) -MaxDepth 2 -ExcludeIdentity 'NT AUTHORITY\SYSTEM' -SharePermissionRow $shareRows -GeneratedAt ([datetime]'2026-01-02T03:04:00')
        $script:doc = ConvertTo-XmlDocument -Html $script:html
    }

    It 'is well-formed and has the report title' {
        $script:html | Should -BeLike '<!DOCTYPE html>*'
        $script:doc.html.head.title | Should -Be 'TESTHOST - Folder Permissions Report'
        $script:doc.SelectSingleNode('//h1').InnerText | Should -Be 'TESTHOST - Folder Permissions Report'
    }

    It 'renders one details element per folder, nested like the tree' {
        $script:doc.SelectNodes('//details').Count | Should -Be 4
        $root = $script:doc.SelectSingleNode("//section[@id='tree']/details")
        $root.GetAttribute('data-path') | Should -Be 'D:\Shares'
        $root.GetAttribute('open') | Should -Be 'open'
        $root.SelectNodes('./details').Count | Should -Be 2
        $sub = $script:doc.SelectSingleNode("//details[@data-path='D:\Shares\Alpha']/details")
        $sub.GetAttribute('data-path') | Should -Be 'D:\Shares\Alpha\Sub'
        $sub.GetAttribute('data-depth') | Should -Be '2'
    }

    It 'shows inheritance badges and entry tables' {
        $script:doc.SelectNodes("//span[contains(@class,'badge-yes')]").Count | Should -BeGreaterThan 0
        $script:doc.SelectNodes("//details[@data-path='D:\Shares\Alpha']/table[@class='aces']/tbody/tr").Count | Should -Be 1
    }

    It 'encodes untrusted names instead of emitting markup' {
        $script:html | Should -Not -Match '<script>alert'
        $script:html | Should -Match '&lt;script&gt;alert'
        $script:doc.SelectNodes("//details[@data-path='D:\Shares\R&D <test>']").Count | Should -Be 1
    }

    It 'includes the exclusion note, controls and share table' {
        $script:doc.SelectSingleNode("//div[@class='note']").InnerText | Should -Match 'NT AUTHORITY\\SYSTEM'
        $script:doc.SelectNodes('//button').Count | Should -Be 2
        $script:doc.SelectNodes("//section[@id='shares']/table/tbody/tr").Count | Should -Be 1
    }

    It 'omits the share section when there are no share rows' {
        $plain = ConvertTo-XmlDocument -Html (ConvertTo-PermissionReportHtml -ReportName 'H' -Tree @($tree))
        $plain.SelectNodes("//section[@id='shares']").Count | Should -Be 0
    }
}

Describe 'Share inventory and permissions (SmbShare cmdlets mocked)' {
    BeforeEach {
        Mock Get-SmbShare {
            @(
                [pscustomobject]@{ Name = 'ADMIN$'; Path = 'C:\Windows'; Special = $true },
                [pscustomobject]@{ Name = 'IPC$'; Path = ''; Special = $true },
                [pscustomobject]@{ Name = 'E$'; Path = 'E:\'; Special = $true },
                [pscustomobject]@{ Name = 'Data'; Path = 'E:\Data\'; Special = $false },
                [pscustomobject]@{ Name = 'Users$'; Path = 'E:\Users'; Special = $false }
            )
        }
    }

    It 'skips administrative shares by default but keeps hidden user shares' {
        $shares = @(Get-ShareInventory)
        $shares.Name | Should -Be @('Data', 'Users$')
        $shares[0].Path | Should -Be 'E:\Data'
    }

    It 'includes administrative shares when asked (never pathless ones)' {
        (@(Get-ShareInventory -IncludeAdministrativeShares)).Name | Should -Be @('ADMIN$', 'E$', 'Data', 'Users$')
    }

    It 'flattens share permissions and records errors' {
        Mock Get-SmbShareAccess { @([pscustomobject]@{ AccountName = 'CORP\ACL-Data-Modify'; AccessControlType = 'Allow'; AccessRight = 'Change' }) } -ParameterFilter { $Name -eq 'Data' }
        Mock Get-SmbShareAccess { throw 'not found' } -ParameterFilter { $Name -eq 'Gone' }
        $rows = @(Get-SharePermissionRow -Share @([pscustomobject]@{ Name = 'Data'; Path = 'E:\Data' }, [pscustomobject]@{ Name = 'Gone'; Path = 'E:\Gone' }) -WarningAction SilentlyContinue)
        $rows.Count | Should -Be 2
        $rows[0].AccessRight | Should -Be 'Change'
        $rows[1].Note | Should -BeLike 'ERROR:*'
    }
}

Describe 'Invoke-FolderPermissionReport (end to end with mocked ACLs)' {
    BeforeAll {
        $root = Join-Path -Path $TestDrive -ChildPath 'scan'
        foreach ($p in @('Projects/Alpha', 'Finance')) { $null = New-Item -ItemType Directory -Path (Join-Path -Path $root -ChildPath $p) -Force }
        $out = Join-Path -Path $TestDrive -ChildPath 'out'
    }

    It 'writes CSV and HTML named after the report and never overwrites' {
        Mock Get-Acl { New-TestAcl -Ace @((New-TestAce -Identity 'NT AUTHORITY\SYSTEM'), (New-TestAce -Identity 'CORP\ACL-Projects-Modify')) }
        $first = Invoke-FolderPermissionReport -Path $root -MaxDepth 2 -OutputDirectory $out -ReportName 'TESTHOST'
        $second = Invoke-FolderPermissionReport -Path $root -MaxDepth 2 -OutputDirectory $out -ReportName 'TESTHOST'

        Split-Path -Path $first.CsvPath -Leaf | Should -Match '^TESTHOST_FolderPermissions_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}(_\d+)?\.csv$'
        $first.CsvPath | Should -Not -Be $second.CsvPath
        $first.HtmlPath | Should -Not -Be $second.HtmlPath
        Test-Path -LiteralPath $first.HtmlPath | Should -BeTrue

        $csv = @(Import-Csv -LiteralPath $first.CsvPath)
        $csv.Count | Should -Be 4
        $csv.Identity | Should -Not -Contain 'NT AUTHORITY\SYSTEM'
        $first.FolderCount | Should -Be 4
        $first.ShareCsvPath | Should -BeNullOrEmpty

        $doc = ConvertTo-XmlDocument -Html (Get-Content -LiteralPath $first.HtmlPath -Raw)
        $doc.SelectNodes('//details').Count | Should -Be 4
    }
}

Describe 'ConvertTo-CsvSafeRow (CSV formula neutralization)' {
    It 'prefixes values a spreadsheet would evaluate and leaves others alone' {
        $row = [pscustomobject]@{ FolderPath = '=HYPERLINK("http://198.51.100.1","x")'; Identity = '+cmd'; Rights = '-1610612736'; Note = '@SUM(A1)'; Owner = 'CORP\alex.example'; Depth = 1 }
        $safe = $row | ConvertTo-CsvSafeRow
        $safe.FolderPath | Should -BeLike "'=HYPERLINK*"
        $safe.Identity | Should -Be "'+cmd"
        $safe.Rights | Should -Be "'-1610612736"
        $safe.Note | Should -Be "'@SUM(A1)"
        $safe.Owner | Should -Be 'CORP\alex.example'
        $safe.Depth | Should -Be 1
        $row.FolderPath | Should -BeLike '=HYPERLINK*'
    }

    It 'writes neutralized values to the report CSV and defaults to the current directory' {
        $root = Join-Path -Path $TestDrive -ChildPath 'csvsafe'
        $null = New-Item -ItemType Directory -Path (Join-Path -Path $root -ChildPath '=cmd') -Force
        $out = Join-Path -Path $TestDrive -ChildPath 'cwd'
        $null = New-Item -ItemType Directory -Path $out -Force
        Mock Get-Acl { New-TestAcl -Ace @(New-TestAce -Identity 'CORP\alex.example') }
        Push-Location -LiteralPath $out
        try { $result = Invoke-FolderPermissionReport -Path $root -MaxDepth 1 -ReportName 'TESTHOST' }
        finally { Pop-Location }
        Split-Path -Path $result.CsvPath -Parent | Should -Be (Resolve-Path -LiteralPath $out).ProviderPath
        $csv = @(Import-Csv -LiteralPath $result.CsvPath)
        ($csv | Where-Object FolderPath -Like '*cmd').FolderPath | Should -Not -BeLike '=*'
    }
}
