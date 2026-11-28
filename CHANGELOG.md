# Changelog

All notable changes to this project are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-11-27

### Added

- Exchange on-premises: `Get-MailboxForwardingReport`, `Get-GroupMailActivityReport`,
  `Set-ExchangeMaintenanceMode`, `Start-ExchangeService`, `Invoke-ExchangeConfigBackup`.
- Exchange Online: `Add-DistributionGroupMemberFromCsv`, `New-DistributionGroupFromCsv`,
  `Add-GroupSmtpAddress`, `Set-DistributionGroupExternalSender`, `Grant-SharedMailboxSendAs`,
  `Remove-SharedMailboxAccess`, `Resolve-RecipientByDisplayName`.
- Entra ID and Active Directory: `New-EntraUserFromCsv`, `Disable-UserAccountFromCsv`,
  `Set-ADProxyAddress`.
- Documentation: Exchange 2016 DAG member decommission runbook, Exchange patching workflow,
  Conditional Access and Intune MAM mobile sign-in troubleshooting guide.
- Pester tests with stubbed Exchange, Microsoft Graph and Active Directory cmdlets,
  PSScriptAnalyzer settings, synthetic example CSV files and a CI workflow.

