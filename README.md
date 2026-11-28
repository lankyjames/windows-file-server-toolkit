# windows-file-server-toolkit

PowerShell tools for Windows file server administrators: NTFS and share permission
reports, home folder ACL remediation with backup and rollback, folder access group
provisioning, and robocopy-based migrations.

## Overview

The toolkit covers three jobs that come up on almost every file server:

- **Audit**: who has access to what, as a CSV and a collapsible HTML tree.
- **Fix**: lock down per-user home folders, provision consistent access groups, and copy
  folder access between users, always with a preview first.
- **Move**: migrate shares with robocopy, including dry runs, logging, continuous sync,
  alternate credentials and a 'My Documents' to 'Documents' remap.

Every script is standalone, has comment-based help (`Get-Help .\script.ps1 -Full`), and
writes objects to the pipeline so results can be filtered, exported or logged.

## Problem

File server permissions drift. Folders accumulate explicit entries, inheritance gets
broken, home folders end up readable by everyone, and access groups get created by hand
with inconsistent names. Before a migration nobody can say what the current permissions
are, and ad-hoc robocopy commands are easy to get wrong (a stray `/MIR` deletes data).
These scripts make the common tasks repeatable, reviewable and safe by default.

## Audience

File server and NTFS administrators, Active Directory administrators who manage share
access groups, and engineers planning or running file server migrations.

## Contents

| Script | Purpose | Testing status |
|---|---|---|
| [`scripts/permissions/Get-FolderPermissionReport.ps1`](scripts/permissions/Get-FolderPermissionReport.ps1) | NTFS (and optional SMB share) permission report: CSV plus a collapsible HTML tree | Tested (Pester, 27 tests, ACL and SMB cmdlets mocked, folder walk on real temp folders) |
| [`scripts/permissions/Backup-FolderAcl.ps1`](scripts/permissions/Backup-FolderAcl.ps1) | Back up folder ACLs and owners to CSV and one icacls save file per folder | Tested (8 tests, Get-Acl and icacls mocked) |
| [`scripts/permissions/Repair-HomeFolderAcl.ps1`](scripts/permissions/Repair-HomeFolderAcl.ps1) | Remove broad entries from user home folders, grant the user Full Control, reset children, set owner. Preview by default | Tested for planning, preview and safety checks (19 tests, mocked); the ACL write step is statically reviewed only |
| [`scripts/permissions/Restore-FolderOwner.ps1`](scripts/permissions/Restore-FolderOwner.ps1) | Restore owners from an owner backup CSV. Preview by default | Tested (4 tests, icacls mocked) |
| [`scripts/permissions/New-FolderAccessGroup.ps1`](scripts/permissions/New-FolderAccessGroup.ps1) | Create a set of access groups per folder (configurable prefix and access-level suffixes, default Read/Modify/Full) with unique 20-character sAMAccountNames. Preview by default | Tested (14 tests, AD cmdlets stubbed) |
| [`scripts/permissions/Copy-UserGroupMembership.ps1`](scripts/permissions/Copy-UserGroupMembership.ps1) | Mirror a user's folder access group memberships to another user. Preview by default | Tested (6 tests, AD cmdlets stubbed) |
| [`scripts/permissions/Add-GroupMemberWithExclusion.ps1`](scripts/permissions/Add-GroupMemberWithExclusion.ps1) | Add members of one group to another, skipping members of exclusion groups. Preview by default | Tested (3 tests, AD cmdlets stubbed) |
| [`scripts/permissions/Get-UserGroupMembershipByDC.ps1`](scripts/permissions/Get-UserGroupMembershipByDC.ps1) | Compare a user's memberOf across domain controllers | Tested (1 test, AD cmdlets stubbed) |
| [`scripts/migration/Invoke-RobocopyMigration.ps1`](scripts/migration/Invoke-RobocopyMigration.ps1) | Robocopy wrapper: copy/update/opt-in mirror, `/L` dry run, job files, logging, exit codes, monitor mode, alternate credentials, My Documents remap | Tested (35 tests, robocopy and drive mapping mocked, job planning on real temp folders) |
| [`scripts/migration/Rename-MyDocumentsFolder.ps1`](scripts/migration/Rename-MyDocumentsFolder.ps1) | Rename users' 'My Documents' folders to 'Documents'. Preview by default | Tested (3 tests on real temp folders) |

"Tested" means the automated Pester suite exercising the script logic passes. No script
has been run against a real file server or directory by these tests. Nothing here is production-ready without your own review and
testing.

Guides: [permission report](docs/permission-report.md),
[home folder remediation](docs/home-folder-remediation.md),
[access groups](docs/access-groups.md), [robocopy migration](docs/robocopy-migration.md).

See also the companion `active-directory-admin-toolkit` repository for general AD
administration (identity, reporting and health scripts).

## Requirements

- Windows PowerShell 5.1 or PowerShell 7.x on Windows Server 2012 R2 or later (or a
  Windows client with RSAT for the AD scripts).
- Permission report and ACL scripts: an elevated session with read (report, backup) or
  full (repair, restore) rights on the target folders. Share permissions need the
  `SmbShare` module.
- Access group scripts: the `ActiveDirectory` module (RSAT) and rights to create groups or
  change membership in the target OU.
- Migration: `robocopy.exe` (built in), read access to the source and write access to the
  destination. Copying administrative shares (`e$`) needs administrative rights on the
  source.

## Installation

Clone or download the repository, then unblock the scripts if they came from a download:

```powershell
Get-ChildItem -Path .\scripts -Recurse -Filter *.ps1 | Unblock-File
```

No module installation is needed. Run each script from its folder or by full path.

## Configuration

All settings are parameters; nothing environment-specific is hard-coded. Optional input
files live in [`examples/`](examples):

| File | Used by |
|---|---|
| `robocopy-jobs.example.csv` | `Invoke-RobocopyMigration.ps1 -JobFile` |
| `access-group-folders.example.txt` | Pipeline input for `New-FolderAccessGroup.ps1` |
| `account-map.example.psd1` | `Repair-HomeFolderAcl.ps1 -AccountMap (Import-PowerShellDataFile ...)` |
| `folder-owner.example.csv` | Format reference for `Restore-FolderOwner.ps1` |

Copy an example, edit it, and keep your copy out of version control (the `.gitignore`
already excludes the usual names).

## Usage

```powershell
# Permission report, three levels deep, including share permissions of shares inside D:\Shares
.\scripts\permissions\Get-FolderPermissionReport.ps1 -Path 'D:\Shares' -MaxDepth 3 -IncludeSharePermissions

# Back up, preview and then apply home folder remediation
.\scripts\permissions\Backup-FolderAcl.ps1 -Path 'D:\Shares\Users' -BackupDirectory 'D:\AclBackups'
.\scripts\permissions\Repair-HomeFolderAcl.ps1 -Path 'D:\Shares\Users' -Domain CORP -LogPath .\preview.csv
.\scripts\permissions\Repair-HomeFolderAcl.ps1 -Path 'D:\Shares\Users' -Domain CORP -Apply -LogPath .\apply.csv

# Plan, then create, access groups for two folders
.\scripts\permissions\New-FolderAccessGroup.ps1 -FolderName 'Projects','Finance' -OrganizationalUnit 'OU=File Share Groups,DC=corp,DC=example,DC=com'
.\scripts\permissions\New-FolderAccessGroup.ps1 -FolderName 'Projects','Finance' -OrganizationalUnit 'OU=File Share Groups,DC=corp,DC=example,DC=com' -Apply

# Give a new starter the same folder access as a colleague (preview, then apply)
.\scripts\permissions\Copy-UserGroupMembership.ps1 -SourceUser alex.example -TargetUser sam.sample
.\scripts\permissions\Copy-UserGroupMembership.ps1 -SourceUser alex.example -TargetUser sam.sample -Apply

# Migration dry run, then the real incremental copy with logs
.\scripts\migration\Invoke-RobocopyMigration.ps1 -Source '\\fs01.corp.example.com\data' -Destination 'E:\Data' -ListOnly
.\scripts\migration\Invoke-RobocopyMigration.ps1 -Source '\\fs01.corp.example.com\data' -Destination 'E:\Data' -LogDirectory 'C:\Logs'
```

## Examples

Example output of the access group preview:

```text
Name                          SamAccountName       Folder             Suffix Status
----                          --------------       ------             ------ ------
ACL-Projects-Read             ACL-Projects-Read    Projects           Read   Planned
ACL-EngineeringArchive-Read   ACL-EngineeringArchi EngineeringArchive Read   Planned
ACL-EngineeringArchive-Modify ACL-EngineeringAr-01 EngineeringArchive Modify Planned
```

Example result object from a migration job:

```text
Job         : Main
Source      : \\fs01.corp.example.com\data\Projects
Destination : E:\Data\Projects
Mode        : Update
ExitCode    : 1
Success     : True
Message     : Files copied
LogFile     : C:\Logs\robocopy_Main_20260102-030405.log
CommandLine : robocopy \\fs01.corp.example.com\data\Projects E:\Data\Projects /E /XO /COPY:DAT /DCOPY:DAT /Z /R:2 /W:5 /MT:8 /NP /LOG+:C:\Logs\robocopy_Main_20260102-030405.log /TEE
```

## Safety

- **Preview by default.** Every script that changes ACLs, owners, groups or folder names
  only reports its plan unless you add `-Apply`. With `-Apply`, `-WhatIf` and `-Confirm`
  still work.
- **Mirror is opt-in.** `Invoke-RobocopyMigration.ps1 -Mode Mirror` (robocopy `/MIR`)
  deletes destination files that are not in the source. It refuses to run without
  `-AllowMirrorDeletes`, except as a `-ListOnly` dry run, and is never allowed with
  `-Monitor` or `-RemapMyDocuments`. Every job is validated before anything runs: jobs
  whose source and destination overlap are refused, Mirror jobs that target a drive or
  share root are refused unless `-AllowRootDestination`, and the job list is printed
  before a Mirror run. `-WhatIf` prints the command lines without running robocopy.
- **Copy mode overwrites.** `-Mode Copy` (`/E` without `/XO`) replaces destination files
  that differ from the source, including newer ones. The default `Update` mode never
  replaces a newer destination file.
- **Back up before changing ACLs.** `Backup-FolderAcl.ps1` writes one icacls save file per
  folder (never overwriting) plus a manifest with restore commands. `Repair-HomeFolderAcl.ps1`
  also logs the SDDL before and after each change when `-LogPath` is used.
- **Recursive changes.** `Repair-HomeFolderAcl.ps1 -Apply` resets child permissions and
  ownership recursively. Test on one folder with `-FolderName` first. Folders whose
  account does not resolve, or resolves to a group, computer or built-in account, are
  skipped (`-CleanUnresolved` and `-SkipAccountTypeCheck` change this explicitly).
- **Group membership grants access.** Review previews of `Copy-UserGroupMembership.ps1`
  and `Add-GroupMemberWithExclusion.ps1` before applying, especially when the source is a
  broad group. Privileged groups (adminCount = 1) are not copied unless
  `-IncludeProtectedGroups`.
- **Credentials.** No script stores or accepts plaintext passwords. Alternate source
  credentials are passed as a `PSCredential` (`Get-Credential`).
- **Reports are sensitive.** Permission reports and ACL backups describe your access
  model; store them accordingly. The report is written to the current directory unless
  `-OutputDirectory` is given, and CSV values that a spreadsheet would run as formulas are
  neutralized.

## Limitations

- The ACL, icacls, SMB, AD and robocopy calls are Windows-only. Tests replace them with
  mocks, so behaviour against real NTFS, real domains and real robocopy has not been
  verified by this repository's test suite.
- `Repair-HomeFolderAcl.ps1` assumes each first-level folder name is (or maps to) one
  account. It does not handle folder redirection subfolders with their own explicit
  permissions beyond resetting them to inherit.
- `Backup-FolderAcl.ps1` saves first-level folders only unless `-Recurse` is used.
- The permission report reads folder ACLs, not file ACLs.
- `Invoke-RobocopyMigration.ps1 -SourceCredential` relies on `New-PSDrive` establishing
  the SMB session; see the [migration guide](docs/robocopy-migration.md) for the manual
  `net use` alternative.
- `Get-UserGroupMembershipByDC.ps1` compares direct `memberOf` values only.

## Testing

```powershell
# From the repository root, in PowerShell 7 with Pester 5+ and PSScriptAnalyzer installed
Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
Invoke-Pester -Path ./tests -Output Detailed
```

Current status:

- **Pester**: 120 tests, all passing. Windows-only cmdlets (`Get-Acl`, `Set-Acl`, `icacls`,
  `robocopy`, SMB and AD cmdlets) are stubbed and mocked. Folder walks, job planning and
  folder renames run against synthetic temporary folders.
- **PSScriptAnalyzer**: 0 errors and 0 warnings with `PSScriptAnalyzerSettings.psd1`. Test
  files carry documented suppressions for Pester-specific false positives (stub
  parameters, stubbed Windows cmdlets, variables set in BeforeAll blocks).
- CI runs both on every push and pull request.

## AI-assisted development

These tools were developed with AI assistance: initial implementations were generated
iteratively with an AI assistant from the maintainer's requirements, then consolidated,
refactored, sanitized, and tested by the maintainer. Review every script before use in
your environment.

## License

[MIT](LICENSE)
