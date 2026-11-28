# Robocopy migration

`scripts/migration/Invoke-RobocopyMigration.ps1` wraps robocopy for file server
migrations. `scripts/migration/Rename-MyDocumentsFolder.ps1` prepares user folders on the
destination.

## Typical sequence

1. **Dry run**: `-ListOnly` (robocopy `/L`) to see what would be copied.
2. **Seed copy**: the default `Update` mode (`/E /XO`), during business hours, as often as
   needed. Nothing is ever deleted.
3. **Continuous sync** (optional): `-Monitor` keeps copying new and changed files.
4. **Cut-over**: stop access to the source, run a final `Update` pass. If the
   destination must match the source exactly, preview with `-Mode Mirror -ListOnly`, then
   run `-Mode Mirror -AllowMirrorDeletes`.

## Modes

| Mode | Switches | Deletes on destination? |
|---|---|---|
| Copy | `/E` | No (overwrites changed files, including newer destination files) |
| Update (default) | `/E /XO` | No (never replaces a newer destination file) |
| Mirror | `/MIR` | **Yes**, requires `-AllowMirrorDeletes` unless `-ListOnly` |

Before anything runs, every job is checked. A job whose source and destination are the
same folder, or where one contains the other, is refused in every mode. A Mirror job whose
destination is a drive root (`E:\`), a share root (`\\server\share`) or `/` is refused
unless `-AllowRootDestination` is given, and the full job list is printed as a warning
before any Mirror run. One bad row in a job file therefore stops the whole run before any
copy starts.

Common switches added to every job: `/COPY:DAT /DCOPY:DAT /Z /R:2 /W:5 /MT:8 /NP`.
Change them with `-CopyFlags`, `-DirectoryCopyFlags`, `-Restartable`, `-RetryCount`,
`-RetryWaitSeconds`, `-Threads` and `-ShowProgress`. Use `-CopyFlags DATSOU` to carry NTFS
permissions and owners (needs backup rights on both sides).

With `-LogDirectory`, each job logs to `robocopy_<job>_<timestamp>.log` (`/LOG+` plus
`/TEE`, so output still shows on screen).

## Exit codes

Robocopy exit codes are bit flags. The script reports every job with `Success` and a
readable `Message`, and the script exits with code 1 if any job failed.

| Bit | Meaning | Success? |
|---|---|---|
| 0 | Nothing to do | Yes |
| 1 | Files copied | Yes |
| 2 | Extra files on destination | Yes |
| 4 | Mismatches | Yes |
| 8 | Some copies failed | No |
| 16 | Fatal error | No |

## Several shares

Put one job per line in a CSV (see `examples/robocopy-jobs.example.csv`) and run:

```powershell
.\Invoke-RobocopyMigration.ps1 -JobFile .\robocopy-jobs.csv -LogDirectory 'C:\Logs'
```

`ExcludeDirectory` in the CSV takes names or full paths separated by `;`. Global
`-ExcludeDirectory` values are added to every job.

## 'My Documents' to 'Documents'

Older roaming setups store `Users\<name>\My Documents`; newer ones expect `Documents`.

- If the destination already contains `My Documents` folders from an earlier copy, rename
  them first:

  ```powershell
  .\Rename-MyDocumentsFolder.ps1 -Path 'E:\Data\Users'          # preview
  .\Rename-MyDocumentsFolder.ps1 -Path 'E:\Data\Users' -Apply   # rename
  ```

  A user that already has `Documents` is skipped, never merged.

- Then migrate with the remap:

  ```powershell
  .\Invoke-RobocopyMigration.ps1 -Source '\\fs01.corp.example.com\e$' -Destination 'E:\Data' `
      -RemapMyDocuments -LogDirectory 'C:\Logs'
  ```

  This runs: the root without the top-level `Users` folder; the `Users` tree without each
  user's `My Documents`; then one job per user from `My Documents` into `Documents`.
  Mirror mode is refused with `-RemapMyDocuments`, because mirroring the users tree would
  delete the remapped `Documents` folders.

## Alternate credentials

When the source is in another domain or needs a different account:

```powershell
$cred = Get-Credential 'OTHER\svc-migrate'
.\Invoke-RobocopyMigration.ps1 -Source '\\fs01.other.example\data' -Destination 'E:\Data' `
    -SourceCredential $cred -ResetSourceConnection
```

The script connects to `\\server\share` with `New-PSDrive -Credential` for the duration of
the run and removes the connection afterwards. `-ResetSourceConnection` first removes an
existing connection to the same share, which avoids system error 1219 (multiple
connections to a server with different user names). The password is never written to
disk or logs.

If your environment does not establish the SMB session this way, connect manually
before running the script and let `net use` prompt for the password:

```cmd
net use "\\fs01.other.example\data" /user:OTHER\svc-migrate * /persistent:no
```

## Continuous one-way sync

```powershell
.\Invoke-RobocopyMigration.ps1 -Source '\\fs01.corp.example.com\data' -Destination 'E:\Data' `
    -Monitor -MonitorChangeCount 1 -MonitorMinutes 5 -ExcludeDirectory 'Users'
```

Robocopy stays running (`/MON` and `/MOT`) and copies new and changed files. Deletions on
the source are not replicated. Stop with Ctrl+C. `-Monitor` cannot be combined with
Mirror, `-ListOnly`, `-RemapMyDocuments` or a job file.
