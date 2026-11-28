# Folder permission report

`scripts/permissions/Get-FolderPermissionReport.ps1` produces a read-only audit of NTFS
permissions (and, optionally, SMB share permissions) for one or more folder trees.

## What it collects

For every folder down to `-MaxDepth` levels below each root:

| Column | Meaning |
|---|---|
| ShareName | Share the root belongs to (with `-AllShares`) |
| FolderPath, Depth | Folder and its level below the root (root = 0) |
| Owner | Folder owner |
| InheritsFromParent | `No` when inheritance is disabled on the folder (protected ACL) |
| Identity, AccessType, Rights | One access control entry |
| IsInheritedAce | Whether this entry came from a parent |
| InheritanceFlags, PropagationFlags | How the entry applies to children |
| Note | Errors (access denied) and notes ("All entries excluded by identity filter") |

Entries for `NT AUTHORITY\SYSTEM` and `BUILTIN\Administrators` are left out by default
because they appear on nearly every folder. Change this with `-ExcludeIdentity` (pass
`@()` to include everything).

`$RECYCLE.BIN` and `System Volume Information` are skipped with their subtrees.
Junctions and symbolic links are listed but not followed.

## Outputs

Files are written to `-OutputDirectory` (default: the current directory; avoid folders that
sync to cloud storage) and are named
`<ReportName>_FolderPermissions_<yyyy-MM-dd_HH-mm>.csv` / `.html`. `ReportName` defaults
to the computer name. Existing files are never overwritten; a `_2`, `_3` suffix is added.

In the CSV files, values that start with `=`, `+`, `-` or `@` are prefixed with `'` so a
spreadsheet does not evaluate folder or account names as formulas. The HTML report shows
the original values (HTML-encoded).

The HTML report is a single self-contained file:

- a heading with the report name, the scanned roots, depth and time;
- a note listing the excluded identities;
- **Expand all** / **Collapse all** buttons;
- an optional share permission table;
- a collapsible tree (one `<details>` element per folder) with an inheritance badge and
  an entry table per folder.

## Share permissions

- `-AllShares` enumerates local SMB shares (administrative shares such as `C$`, `ADMIN$`
  and `IPC$` are skipped unless `-IncludeAdministrativeShares`), uses each share path as a
  scan root, and writes a separate `<ReportName>_SharePermissions_<timestamp>.csv`.
- `-Path ... -IncludeSharePermissions` adds share permissions for shares located inside the
  scanned roots.

Both require the `SmbShare` module (Windows Server 2012 or later).

## Examples

```powershell
# Two levels below a data volume
.\Get-FolderPermissionReport.ps1 -Path 'D:\Shares' -MaxDepth 2

# Every share, three levels, reports in a dedicated folder
.\Get-FolderPermissionReport.ps1 -AllShares -MaxDepth 3 -OutputDirectory 'C:\Reports'

# One department folder, no exclusions
.\Get-FolderPermissionReport.ps1 -Path 'D:\Shares\Projects' -MaxDepth 5 -ExcludeIdentity @()
```

## Tips

- Run elevated so folders that deny administrators by ACL still show up as error rows
  instead of being silently missing.
- Large trees: keep `-MaxDepth` small; permissions below the third level are usually
  inherited. Folders with `InheritsFromParent = No` are the ones worth reviewing.
- To scan a deep tree but only the first level of a users folder, run the script twice:
  once with `-ExcludeFolderName 'Users'` and once with `-Path <root>\Users -MaxDepth 1`.
- The report reveals who can access what. Store it like any other sensitive document.
