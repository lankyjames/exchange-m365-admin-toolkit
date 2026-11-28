# Security policy

## Supported versions

Only the latest release on the default branch receives fixes.

## Reporting a vulnerability

Please do not open a public issue for security problems. Use GitHub's private vulnerability
reporting ("Report a vulnerability" on the Security tab of this repository). Include the
script name, the version or commit, and steps to reproduce. You should receive a response
within a reasonable time; this is a volunteer-maintained project.

## Using these scripts safely

- The scripts change mail flow, permissions and accounts. Run them with the least privileged
  role that works, and always run a preview (no `-Apply`) or `-WhatIf` first.
- Do not store credentials in scripts or CSV files. Sign in interactively, or use certificate
  based app-only authentication for automation.
- Generated temporary passwords are returned as `SecureString` values and are never written
  to log files. Hand them over through a secure channel and require a change at first
  sign-in (the default).
- Result and log CSV files can contain names and addresses of people in your organization.
  Store and delete them according to your data protection rules.
