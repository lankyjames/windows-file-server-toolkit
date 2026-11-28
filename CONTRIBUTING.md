# Contributing

Thanks for considering a contribution.

## Ground rules

- Keep each script standalone, with comment-based help (SYNOPSIS, DESCRIPTION, PARAMETER,
  EXAMPLE, NOTES) for the script and every function.
- Anything that changes state must support `-WhatIf`/`-Confirm`
  (`[CmdletBinding(SupportsShouldProcess)]` and `$PSCmdlet.ShouldProcess()`), and bulk or
  destructive operations must preview by default and require `-Apply` or an equally
  explicit switch.
- No hard-coded server names, domains, OUs, paths or credentials. Use parameters and the
  files in `examples/`. Use `example.com`-style names and fictional people in examples
  and tests.
- Put logic in functions and keep the entry point behind
  `if ($MyInvocation.InvocationName -ne '.') { ... }` so tests can dot-source the script.

## Checks

Run before opening a pull request:

```powershell
Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
Invoke-Pester -Path ./tests -Output Detailed
```

The analyzer must report no errors or warnings (suppressions need a justification), and
all tests must pass. Tests must not touch real servers or directories: stub Windows-only
or module cmdlets and mock them, and use `$TestDrive` for file system tests.

## Pull requests

Describe the problem, the change, and how you tested it. Update `CHANGELOG.md` under an
"Unreleased" heading.
