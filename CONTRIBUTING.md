# Contributing

Contributions are welcome: bug reports, fixes, new tests and documentation improvements.

## Ground rules

- Keep each script standalone, with comment-based help (`.SYNOPSIS`, `.DESCRIPTION`,
  `.PARAMETER` for every parameter, `.EXAMPLE`, `.NOTES`).
- Anything that changes state uses `[CmdletBinding(SupportsShouldProcess)]` and
  `$PSCmdlet.ShouldProcess()`. Bulk changes default to a preview and need `-Apply`.
- Use parameters, not hardcoded tenant names, servers, domains or paths.
- Never commit real tenant data, logs, addresses or credentials. Example data must use
  reserved names such as `contoso.com`, `fabrikam.com` and `example.com`, and documentation IP
  ranges (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24).
- Put the logic in functions so it can be tested with Pester and mocked cmdlets.

## Checks

Run both before opening a pull request (PowerShell 7):

```powershell
Install-Module Pester -MinimumVersion 5.5.0 -Scope CurrentUser
Install-Module PSScriptAnalyzer -Scope CurrentUser
Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
Invoke-Pester -Path ./tests -Output Detailed
```

PSScriptAnalyzer must report no errors or warnings. If a rule must be suppressed, use a
`SuppressMessageAttribute` with a justification next to the code.

Tests must not need Exchange, Microsoft Graph, Active Directory or network access: add a stub
with `Add-CommandStub` (see `tests/TestHelpers.ps1`) and `Mock` it.
