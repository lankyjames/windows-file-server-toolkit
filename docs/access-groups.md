# Folder access groups

These scripts support an AGDLP-style model: each share folder gets a small set of
resource groups (by default Read, Modify and Full), NTFS permissions are granted to those
groups only, and people get access through membership.

| Script | Purpose | Changes anything? |
|---|---|---|
| `New-FolderAccessGroup.ps1` | Create the group set for each folder | With `-Apply` |
| `Copy-UserGroupMembership.ps1` | Give a new user the same folder access as an existing user | With `-Apply` |
| `Add-GroupMemberWithExclusion.ps1` | Add the members of one group to another, minus exclusions | With `-Apply` |
| `Get-UserGroupMembershipByDC.ps1` | Check whether all DCs agree on a user's memberships | No |

All of them need the ActiveDirectory module (RSAT).

## Naming

`New-FolderAccessGroup.ps1` builds `<Prefix><Separator><Folder><Separator><Suffix>`. The
prefix (default `ACL`), the access-level suffixes (default `Read`, `Modify`, `Full`) and
the separator (default `-`) are all parameters, so the script can follow whatever naming
convention you already use.

```powershell
.\New-FolderAccessGroup.ps1 -FolderName 'Projects', 'EngineeringArchive' `
    -OrganizationalUnit 'OU=File Share Groups,OU=Groups,DC=corp,DC=example,DC=com'
```

| Name (CN) | sAMAccountName | Why |
|---|---|---|
| ACL-Projects-Read | ACL-Projects-Read | Fits in 20 characters |
| ACL-EngineeringArchive-Read | ACL-EngineeringArchi | Truncated to 20 characters |
| ACL-EngineeringArchive-Modify | ACL-EngineeringAr-01 | Truncated name already planned, so `-01` is added |

Truncation can make sAMAccountNames hard to tell apart. Short prefixes and suffixes help,
for example `-Prefix '' -Suffix 'R', 'M', 'F'`. Always review the preview before `-Apply`.

The script removes characters that are not allowed in a sAMAccountName, keeps the result
within 20 characters, and checks both the directory and the names planned earlier in the
same run before using a name. Group names longer than 64 characters are rejected.

Existing groups (matched by name) are reported as `Exists`, so re-running is safe. A
folder list can come from a file:

```powershell
Get-Content .\examples\access-group-folders.example.txt |
    .\New-FolderAccessGroup.ps1 -OrganizationalUnit 'OU=File Share Groups,DC=corp,DC=example,DC=com' `
        -Prefix 'Share' -Suffix 'ReadOnly', 'Change' -Apply
```

## Mirroring a user's folder access

```powershell
.\Copy-UserGroupMembership.ps1 -SourceUser alex.example -TargetUser sam.sample
```

Group discovery uses an LDAP `member=<DN>` query against the groups instead of the user's
`memberOf` attribute, which can look empty (for example when it is read from a global
catalog for groups in another domain, or from a lagging DC). The default filter
`^ACL-.+-(Read|Modify)$` matches the Read and Modify groups created with the default
naming and leaves out Full groups. If you use other names, pass an anchored pattern such as
`-GroupNamePattern '^Share-.+-(ReadOnly|Change)$'`, or `-AllGroups` to copy everything.
Privileged groups (adminCount = 1, such as Domain Admins) are skipped unless
`-IncludeProtectedGroups` is given.

## Bulk membership with exclusions

```powershell
.\Add-GroupMemberWithExclusion.ps1 -SourceGroup 'Staff-All' -TargetGroup 'ACL-Projects-Read' `
    -ExcludeGroup 'Staff-Contractors' -Recursive
```

Only user objects are added by default (`-ObjectClass`). Exclusion and existing target
memberships are read once per run. Nesting the source group into the target group is
often the simpler design; use this script when a static copy is required.

## Replication check

```powershell
.\Get-UserGroupMembershipByDC.ps1 -Identity sam.sample | Format-Table DC, GroupCount, Consistent, Missing
```
