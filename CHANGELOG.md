# Changelog

All notable changes to this project are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-11-27

### Added

- `Get-FolderPermissionReport.ps1`: NTFS permission report (CSV and collapsible HTML tree)
  with configurable depth, identity and folder exclusions, inheritance flags, owner
  column, optional SMB share permissions (`-AllShares`, `-IncludeSharePermissions`).
- `Backup-FolderAcl.ps1`: ACL and owner backup to CSV (with SDDL) and one icacls save file
  per folder, plus a manifest with restore commands.
- `Repair-HomeFolderAcl.ps1`: home folder lockdown (disable inheritance, remove broad
  principals, grant the user Full Control, verify, reset children, set owner) with a
  preview default, `-Apply`, account mapping and before/after SDDL logging.
- `Restore-FolderOwner.ps1`: owner restore from a backup CSV.
- `New-FolderAccessGroup.ps1`: per-folder access group creation with unique 20-character
  sAMAccountNames.
- `Copy-UserGroupMembership.ps1`, `Add-GroupMemberWithExclusion.ps1`,
  `Get-UserGroupMembershipByDC.ps1`: membership mirroring, bulk add with exclusions,
  and a per-DC memberOf comparison.
- `Invoke-RobocopyMigration.ps1`: robocopy wrapper with Copy/Update/Mirror modes, `/L`
  dry runs, job files, logging, exit code interpretation, monitor mode, alternate
  credentials and a 'My Documents' to 'Documents' remap.
- `Rename-MyDocumentsFolder.ps1`: renames legacy 'My Documents' folders.
- Pester test suite (120 tests), PSScriptAnalyzer settings, CI workflow, guides and
  synthetic examples.

### Design notes

- Every script that changes ACLs, owners, group memberships or folder names previews by
  default and needs `-Apply`; `-WhatIf` and `-Confirm` work as well.
- Home folder repair commits the "disable inheritance" step before removing entries,
  matches removal targets by name and SID, verifies the result, skips folders whose
  account does not resolve or is not a directory user, and refuses to remove SYSTEM or
  Administrators.
- ACL backups write one uniquely named icacls file per folder and never overwrite.
- Access group names use a configurable prefix and access-level suffixes; sAMAccountNames
  are cleaned, kept within 20 characters and unique within the directory and the run.
- Membership mirroring uses an LDAP `member=<DN>` query and skips privileged
  (adminCount = 1) groups unless asked.
- Robocopy jobs are validated before running (no overlapping source and destination, no
  Mirror to a drive or share root without `-AllowRootDestination`), paths are normalized
  for robocopy quoting, and the My Documents remap excludes only the top-level users folder.
- Permission report CSVs neutralize values that spreadsheets would evaluate as formulas.
