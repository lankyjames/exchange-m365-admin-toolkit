# exchange-m365-admin-toolkit

PowerShell scripts and runbooks for Exchange Server (on-premises), Exchange Online and
Microsoft Entra ID administration: forwarding audits, distribution group cleanup, DAG
maintenance, bulk group and permission changes, user provisioning, and two operational guides.

## Overview

The toolkit is a set of standalone scripts. Each script has full comment-based help
(`Get-Help .\script.ps1 -Full`), validates its parameters, logs results as objects (and
optionally CSV), and supports `-WhatIf`. Scripts that make bulk changes only report what they
would do until you add `-Apply`.

## Problem

Exchange and Microsoft 365 administration involves the same jobs over and over: finding
mailboxes that forward mail out of the organization, finding unused distribution groups,
putting DAG members into maintenance mode before patching, recovering Exchange services
after a failed update, and running CSV-driven changes to groups, permissions and accounts.
One-off scripts for these jobs tend to hardcode servers and domains, miss edge cases (such as
deserialized identities in remote sessions or duplicate tracking log entries), and change
production without a preview. These scripts are parameterized, previewable and tested.

## Audience

Exchange on-premises administrators (Exchange 2016/2019), Exchange Online and Microsoft 365
administrators, and identity administrators in hybrid environments.

## Contents

| Script / document | Purpose | Testing status |
|---|---|---|
| **scripts/exchange-onprem** | | |
| [`Get-MailboxForwardingReport.ps1`](scripts/exchange-onprem/Get-MailboxForwardingReport.ps1) | Report mailbox forwarding (and optional transport rule redirects), resolve targets such as mail contacts to real addresses, classify internal/external; multi-domain forests and Exchange Online | Tested |
| [`Get-GroupMailActivityReport.ps1`](scripts/exchange-onprem/Get-GroupMailActivityReport.ps1) | Count unique messages received by each distribution group from message tracking logs on all transport servers | Tested |
| [`Set-ExchangeMaintenanceMode.ps1`](scripts/exchange-onprem/Set-ExchangeMaintenanceMode.ps1) | Enter, exit or report maintenance mode for a mailbox server / DAG member, step by step with logging | Tested |
| [`Start-ExchangeService.ps1`](scripts/exchange-onprem/Start-ExchangeService.ps1) | Start Exchange services in dependency order and explain failures | Tested |
| [`Invoke-ExchangeConfigBackup.ps1`](scripts/exchange-onprem/Invoke-ExchangeConfigBackup.ps1) | Back up, compare and restore web.config and *.exe.config files that cumulative updates overwrite | Tested |
| **scripts/exchange-online** | | |
| [`New-DistributionGroupFromCsv.ps1`](scripts/exchange-online/New-DistributionGroupFromCsv.ps1) | Create distribution groups with owners and members from a CSV file | Tested |
| [`Add-DistributionGroupMemberFromCsv.ps1`](scripts/exchange-online/Add-DistributionGroupMemberFromCsv.ps1) | Add users, contacts or nested groups from a CSV file to a distribution group | Tested |
| [`Add-GroupSmtpAddress.ps1`](scripts/exchange-online/Add-GroupSmtpAddress.ps1) | Add an address in a new domain to groups, as secondary or primary | Tested |
| [`Set-DistributionGroupExternalSender.ps1`](scripts/exchange-online/Set-DistributionGroupExternalSender.ps1) | Report or change whether groups accept mail from external senders | Tested |
| [`Grant-SharedMailboxSendAs.ps1`](scripts/exchange-online/Grant-SharedMailboxSendAs.ps1) | Grant Send As to everyone who already has Full Access on shared mailboxes | Tested |
| [`Remove-SharedMailboxAccess.ps1`](scripts/exchange-online/Remove-SharedMailboxAccess.ps1) | Find and remove one user's Full Access and Send As on shared mailboxes | Tested |
| [`Resolve-RecipientByDisplayName.ps1`](scripts/exchange-online/Resolve-RecipientByDisplayName.ps1) | Turn a list of display names into UPNs and addresses (Found / NotFound / Ambiguous) | Tested |
| **scripts/entra** | | |
| [`New-EntraUserFromCsv.ps1`](scripts/entra/New-EntraUserFromCsv.ps1) | Create Entra ID users with generated temporary passwords, add groups, set aliases and forwarding (Microsoft Graph PowerShell) | Tested |
| [`Disable-UserAccountFromCsv.ps1`](scripts/entra/Disable-UserAccountFromCsv.ps1) | Disable accounts from a CSV file in Entra ID (optionally revoke sessions) or Active Directory | Tested |
| [`Set-ADProxyAddress.ps1`](scripts/entra/Set-ADProxyAddress.ps1) | Set primary/secondary SMTP proxy addresses in on-premises AD from a template (hybrid) | Tested |
| **docs** | | |
| [`exchange-2016-dag-member-decommission.md`](docs/exchange-2016-dag-member-decommission.md) | Runbook: remove one member from a three-node DAG, including witness and cluster IP troubleshooting | Reviewed (documentation) |
| [`exchange-server-patching-workflow.md`](docs/exchange-server-patching-workflow.md) | How the on-premises scripts fit together when patching a DAG member | Reviewed (documentation) |
| [`conditional-access-mam-mobile-troubleshooting.md`](docs/conditional-access-mam-mobile-troubleshooting.md) | Guide and template: third-party SSO apps failing on mobile under an app protection CA policy (error 530081) | Reviewed (documentation) |

"Tested" means the script's logic is covered by Pester tests that run in an isolated
container against stubbed and mocked Exchange, Graph and Active Directory cmdlets. None of
the scripts has been run against a real Exchange organization or tenant as part of this
repository's testing. Validate them in a test environment first.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7.x.
- **Exchange on-premises scripts:** run in the Exchange Management Shell (Exchange 2013 or
  later; written for 2016/2019). `Set-ExchangeMaintenanceMode.ps1` also needs the
  FailoverClusters module for DAG members and PowerShell remoting to the server when run from
  another machine. `Start-ExchangeService.ps1` and `Invoke-ExchangeConfigBackup.ps1` run
  locally on the Exchange server in an elevated session.
- **Exchange Online scripts:** the `ExchangeOnlineManagement` module (v3), connected with
  `Connect-ExchangeOnline`.
- **Entra scripts:** `Microsoft.Graph.Users` and `Microsoft.Graph.Groups` (Microsoft Graph
  PowerShell SDK v2), connected with `Connect-MgGraph`. `Disable-UserAccountFromCsv.ps1
  -Directory ActiveDirectory` and `Set-ADProxyAddress.ps1` need the `ActiveDirectory` module (RSAT).

## Installation

```powershell
git clone https://github.com/<owner>/exchange-m365-admin-toolkit.git
cd exchange-m365-admin-toolkit

# Only the modules for the scripts you use
Install-Module ExchangeOnlineManagement -Scope CurrentUser
Install-Module Microsoft.Graph.Users, Microsoft.Graph.Groups -Scope CurrentUser
```

If your execution policy blocks downloaded scripts, review them and then run
`Unblock-File -Path .\scripts\*\*.ps1`.

## Configuration

There is no configuration file. Everything environment-specific (servers, domains, groups,
owners, paths) is a parameter. The scripts do not connect for you, so they never contain an
admin account: connect first, then run the script.

```powershell
Connect-ExchangeOnline -UserPrincipalName admin@contoso.com
Connect-MgGraph -Scopes 'User.ReadWrite.All', 'Group.ReadWrite.All'
```

Input CSV formats are described in each script's help, and synthetic samples are in
[`examples/`](examples/).

## Usage

```powershell
# Mailboxes forwarding outside the organization (Exchange Online or single-domain on-premises)
.\scripts\exchange-onprem\Get-MailboxForwardingReport.ps1 -Scope External -IncludeTransportRules -OutputPath .\forwarding.csv

# Multi-domain forest: query each child domain, resolve targets against a global catalog
.\scripts\exchange-onprem\Get-MailboxForwardingReport.ps1 -DomainController dc01.child1.corp.example.com, dc01.child2.corp.example.com `
    -ResolveDomainController gc01.corp.example.com:3268 -TargetDomain fabrikam.com

# Distribution groups without mail in the last 30 days
.\scripts\exchange-onprem\Get-GroupMailActivityReport.ps1 -CsvPath .\examples\groups.csv -DaysBack 30 |
    Where-Object { -not $_.HasActivity }

# DAG maintenance: preview, enter, exit (Exit restores the activation policy saved by Enter)
.\scripts\exchange-onprem\Set-ExchangeMaintenanceMode.ps1 -Mode Enter -Server EX02 -RedirectTarget ex01.corp.example.com
.\scripts\exchange-onprem\Set-ExchangeMaintenanceMode.ps1 -Mode Enter -Server EX02 -RedirectTarget ex01.corp.example.com -Apply -LogPath .\EX02.csv
.\scripts\exchange-onprem\Set-ExchangeMaintenanceMode.ps1 -Mode Exit -Server EX02 -Apply -LogPath .\EX02.csv

# Exchange services: preview, then start
.\scripts\exchange-onprem\Start-ExchangeService.ps1
.\scripts\exchange-onprem\Start-ExchangeService.ps1 -Apply

# Open two support groups to external senders (scope and mode are always explicit)
.\scripts\exchange-online\Set-DistributionGroupExternalSender.ps1 -Identity support@contoso.com, sales@contoso.com -Mode Allow
.\scripts\exchange-online\Set-DistributionGroupExternalSender.ps1 -Identity support@contoso.com, sales@contoso.com -Mode Allow -Apply

# Exchange Online bulk changes: preview first, then -Apply
.\scripts\exchange-online\New-DistributionGroupFromCsv.ps1 -CsvPath .\examples\new-distribution-groups.csv -Owner it-admin@contoso.com
.\scripts\exchange-online\New-DistributionGroupFromCsv.ps1 -CsvPath .\examples\new-distribution-groups.csv -Owner it-admin@contoso.com -Apply

.\scripts\exchange-online\Remove-SharedMailboxAccess.ps1 -User alex.example@contoso.com
.\scripts\exchange-online\Remove-SharedMailboxAccess.ps1 -User alex.example@contoso.com -Apply -LogPath .\access-removal.csv

# New users with unique generated temporary passwords
$results = .\scripts\entra\New-EntraUserFromCsv.ps1 -CsvPath .\examples\new-entra-users.csv -UsageLocation US -Apply -LogPath .\new-users.csv
```

`New-EntraUserFromCsv.ps1` returns generated passwords only as `SecureString` values in the
`TemporaryPassword` property, never in the log. To read one for a secure hand-over:

```powershell
$results | Where-Object TemporaryPassword | ForEach-Object {
    $plain = [pscredential]::new('x', $_.TemporaryPassword).GetNetworkCredential().Password
    [pscustomobject]@{ User = $_.UserPrincipalName; Password = $plain }
}
```

Users must change the password at first sign-in. Consider a Temporary Access Pass instead
where your tenant uses passwordless onboarding.

## Safety

- **Preview by default.** Every script that changes state, including maintenance mode,
  service starts and configuration restores, reports `Planned` results until you pass
  `-Apply`. With `-Apply`, state changes also honour `-WhatIf` and `-Confirm`. The only
  exception is `Invoke-ExchangeConfigBackup -Action Backup`, which writes only to the backup folder.
- **Results for every object** (outcome and error) are returned and written with
  `-LogPath`. Scripts that change attributes (`Add-GroupSmtpAddress`,
  `Set-DistributionGroupExternalSender`, `Set-ADProxyAddress`, `Disable-UserAccountFromCsv`,
  maintenance mode) also report the values before and after.
- **No implicit scope for risky changes.** `Set-DistributionGroupExternalSender` requires
  `-Mode` and an explicit `-Identity`, `-Filter` or `-AllGroups`.
- **Maintenance mode restores what it found.** Enter saves the server's
  `DatabaseCopyAutoActivationPolicy` to a state file and Exit restores that value; without a
  saved value Exit stops unless `-AutoActivationPolicy` is given.
- **Read-only scripts:** `Get-MailboxForwardingReport`, `Get-GroupMailActivityReport`,
  `Resolve-RecipientByDisplayName`, `Set-ExchangeMaintenanceMode -Mode Status`,
  `Invoke-ExchangeConfigBackup -Action Compare`.
- **High-impact scripts:** `Set-ExchangeMaintenanceMode` takes a server out of service;
  `Remove-SharedMailboxAccess` and `Disable-UserAccountFromCsv` remove access;
  `Set-DistributionGroupExternalSender -Mode Allow -Apply` opens groups to internet mail;
  `Set-ADProxyAddress -ReplaceSmtp` replaces SMTP addresses; `Invoke-ExchangeConfigBackup
  -Action Restore` overwrites configuration files (a safety copy is kept).
- **Permissions:** use the least privileged role that works: View-Only Recipients for
  reports, Distribution Groups / Mail Recipients for group and permission changes, Server
  Management or Organization Management for maintenance mode, User Administrator and Groups
  Administrator (Graph scopes `User.ReadWrite.All`, `Group.ReadWrite.All`) for provisioning.
- **Directory-synchronized objects** must be changed on-premises; Exchange Online and Entra ID
  reject or overwrite changes to them.

## Limitations

- The forwarding report covers mailbox forwarding properties and, optionally, transport
  rules. It does not inspect inbox rules (`Get-InboxRule`) or Exchange Online outbound spam
  policy settings for automatic forwarding.
- Message tracking only goes back as far as `MessageTrackingLogMaxAge` (30 days by default).
  For Exchange Online use message trace instead.
- `Set-ExchangeMaintenanceMode` uses the documented cmdlet sequence rather than
  `StartDagServerMaintenance.ps1`, and does not rebalance databases on exit. Its state file
  lives on the machine that ran Enter; run Exit from the same machine or pass
  `-AutoActivationPolicy` (or `-StatePath` pointing to a shared folder).
- `Start-ExchangeService` does not re-enable services left `Disabled` by a failed setup.
- `Invoke-ExchangeConfigBackup -Action Restore` restores whole files. After a version change,
  merge settings instead (the script warns when the build differs).
- `New-EntraUserFromCsv` does not assign licenses directly; use group-based licensing through
  the `Groups` column or `-Group`. Mailbox settings apply only once the mailbox exists; re-run
  the script later for rows reported as `MailboxNotReady`.
- Exchange Server 2016 and 2019 are out of support since October 2025.

## Testing

Tests use Pester 5 (also compatible with Pester 6) and define stub functions for every
Exchange, Graph and Active Directory cmdlet, which are then mocked. They cover:

- forwarding detection: target resolution, deserialized identities, internal vs external
  domain classification (including wildcard subdomains and look-alike domains), filters and
  transport rules;
- message tracking aggregation across servers with de-duplication by message id;
- maintenance-mode step order for Enter and Exit, preview and `-WhatIf` behaviour (no state
  changes), DAG-only steps, stopping before `ServerWideOffline` when databases do not move,
  and restoring the activation policy recorded on Enter;
- service start ordering by dependency, skip rules, error and exit code capture;
- temporary password rules (length, character classes, excluded characters, uniqueness) and
  that passwords never reach the log;
- CSV parsing, preview/`-Apply`/`-WhatIf` behaviour and cmdlet parameters for the bulk scripts;
- conventions for every script (help, strict mode, no `Write-Host`, ShouldProcess).

```powershell
Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
Invoke-Pester -Path ./tests -Output Detailed
```

Current result: 224 tests passing; PSScriptAnalyzer reports no errors or warnings. CI runs both
on every push and pull request.

## AI-assisted development

These tools were developed with AI assistance: initial implementations were generated
iteratively with an AI assistant from the maintainer's requirements, then consolidated,
refactored, sanitized, and tested by the maintainer. Review every script before use in your
environment.

## License

[MIT](LICENSE)
