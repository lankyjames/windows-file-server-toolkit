# Security policy

## Supported versions

Only the latest release receives fixes.

## Reporting a vulnerability

Please report security issues privately through GitHub's
"Report a vulnerability" (private security advisory) feature of this repository rather
than in a public issue. Include the affected script, the PowerShell version, and steps to
reproduce with synthetic data. Do not include real server names, account names,
permission reports or ACL backups from your environment.

## Handling of sensitive data

- The scripts never store credentials. Alternate credentials are passed as `PSCredential`
  objects and used only for the duration of a run.
- Permission reports, ACL backups and apply logs describe your access model. Treat them
  as confidential, and keep them out of version control (see `.gitignore`).
- Scripts that change permissions, owners, group memberships or folder names preview by
  default and require `-Apply`.
