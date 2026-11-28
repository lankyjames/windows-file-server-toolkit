# Home folder ACL remediation

A common finding on older file servers: user home folders inherit a broad entry such as
`BUILTIN\Users` (Read & Execute) from the parent, so every user can browse every other
user's files. This runbook uses three scripts:

| Step | Script | Changes anything? |
|---|---|---|
| 1. Back up | `Backup-FolderAcl.ps1` | Writes backup files only |
| 2. Preview | `Repair-HomeFolderAcl.ps1` (no `-Apply`) | No |
| 3. Apply | `Repair-HomeFolderAcl.ps1 -Apply` | Yes |
| 4. Verify | `Get-FolderPermissionReport.ps1` | No |
| Roll back owners | `Restore-FolderOwner.ps1 -Apply` | Yes |

## 1. Back up

```powershell
.\Backup-FolderAcl.ps1 -Path 'D:\Shares\Users' -BackupDirectory 'D:\AclBackups'
```

The backup set contains `folder-acl.csv`, `folder-owner.csv` (owner plus the full SDDL),
one icacls save file per folder under `icacls\`, and `manifest.csv` with the matching
restore command for each folder. Add `-Recurse` to include every file and subfolder in
the icacls save files.

## 2. Preview

```powershell
.\Repair-HomeFolderAcl.ps1 -Path 'D:\Shares\Users' -Domain CORP `
    -RemoveIdentity 'BUILTIN\Users', 'CORP\former.admin' -LogPath .\preview.csv
```

Each folder name is resolved as `CORP\<folder name>`. If names differ from account names,
pass a map:

```powershell
-AccountMap (Import-PowerShellDataFile .\examples\account-map.example.psd1)
```

Review `preview.csv`. The `Actions` column lists what would happen, for example:

```
Disable inheritance (copy inherited entries); Remove 1 entry for BUILTIN\Users;
Grant FullControl to CORP\alex.example; Set owner recursively to CORP\alex.example;
Reset child objects to inherit from this folder
```

Folders are reported as `Skipped` (and never changed) when:

- the account does not resolve. Removing the broad entry without granting the owner would
  lock the user out of their own folder. Fix the name or add it to the account map. If you
  really want the cleanup without a grant (for example for orphaned folders of deleted
  accounts), add `-CleanUnresolved`;
- the name resolves to something other than a directory user: a group (for example a
  folder called `Domain Users`), a computer, or a built-in or well-known account. Use
  `-SkipAccountTypeCheck` only for local accounts on a server without a domain.

`-RemoveIdentity` refuses `NT AUTHORITY\SYSTEM` and `BUILTIN\Administrators`.

## 3. Apply

Start with one folder:

```powershell
.\Repair-HomeFolderAcl.ps1 -Path 'D:\Shares\Users' -Domain CORP `
    -RemoveIdentity 'BUILTIN\Users', 'CORP\former.admin' `
    -FolderName 'alex.example' -Apply -LogPath .\apply-alex.csv
```

Then run without `-FolderName`. `-Confirm` prompts per folder; `-WhatIf` shows what would
run without changing anything.

Order of operations per folder:

1. Disable inheritance, copying inherited entries, and write the ACL. (Copied entries
   only become explicit, and therefore removable, after this write.)
2. Remove all entries for each `-RemoveIdentity` (matched by name and SID).
3. Grant the user Full Control (this folder, subfolders and files).
4. Verify. Surviving entries are removed with `icacls /remove:g` as a fallback.
5. `icacls <folder>\* /reset /T /C /Q`: children inherit from the cleaned folder.
6. `icacls <folder> /setowner <user> /T /C /Q`.

Skip steps 5 or 6 with `-SkipChildReset` / `-SkipOwnerChange`.

## 4. Verify

```powershell
.\Get-FolderPermissionReport.ps1 -Path 'D:\Shares\Users' -MaxDepth 1
```

Every user folder should show `Inherits: No` with the user, SYSTEM, Administrators and any
intended admin groups.

## Rolling back

- Whole ACL of one folder: run the `RestoreCommand` for that folder from `manifest.csv`
  (`icacls "<parent>" /restore "<save file>" /C`), or use the `BeforeSddl` column of the
  apply log:

  ```powershell
  $acl = Get-Acl -LiteralPath 'D:\Shares\Users\alex.example'
  $acl.SetSecurityDescriptorSddlForm('<BeforeSddl value>')
  Set-Acl -LiteralPath 'D:\Shares\Users\alex.example' -AclObject $acl
  ```

- Owners only: `Restore-FolderOwner.ps1 -BackupFile <set>\folder-owner.csv -Apply`.

Child objects reset in step 5 are not covered by a folder-only backup. Use
`Backup-FolderAcl.ps1 -Recurse` if child-level explicit permissions must be recoverable.
