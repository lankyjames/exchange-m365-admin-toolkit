# Workflow: patching an Exchange DAG member with the on-premises scripts

This is the order in which the `scripts/exchange-onprem` tools are meant to be used when
installing a cumulative update (CU) or security update on one DAG member. Patch one server
at a time and finish the whole sequence before starting the next server.

Example: patching `EX02`, with `EX01` taking over its work.

## 1. Before the maintenance window

```powershell
# Health of the DAG before you start
Get-MailboxDatabaseCopyStatus * | Format-Table Name, Status, CopyQueueLength, ReplayQueueLength -AutoSize
Test-ReplicationHealth -Identity EX02

# Back up customized configuration files that the update will overwrite
.\scripts\exchange-onprem\Invoke-ExchangeConfigBackup.ps1 -Action Backup -BackupPath "D:\ExchangeConfigBackup\EX02-$(Get-Date -Format yyyyMMdd)"
```

Store the backup folder somewhere that survives a failed setup, not only on the server.

## 2. Enter maintenance mode

```powershell
.\scripts\exchange-onprem\Set-ExchangeMaintenanceMode.ps1 -Mode Enter -Server EX02 -RedirectTarget ex01.corp.example.com
.\scripts\exchange-onprem\Set-ExchangeMaintenanceMode.ps1 -Mode Enter -Server EX02 -RedirectTarget ex01.corp.example.com -Apply `
    -LogPath "D:\Logs\Maintenance-EX02-$(Get-Date -Format yyyyMMdd-HHmmss).csv"
```

The script stops if databases do not move or queues do not drain in time. Investigate
instead of forcing the server offline. Enter saves the server's current
`DatabaseCopyAutoActivationPolicy` in a state file (ProgramData\ExchangeMaintenance on the
machine running the script) so Exit can restore it.

## 3. Install the update

Install the CU or security update from an elevated prompt, following the release notes
(schema and AD preparation for CUs, reboot requirements).

## 4. If services do not start after the update or reboot

```powershell
.\scripts\exchange-onprem\Start-ExchangeService.ps1
.\scripts\exchange-onprem\Start-ExchangeService.ps1 -Apply -LogPath D:\Logs\EX02-service-start.csv
```

Read the `Hint` column of any failed service. A failed setup can leave services
`Disabled`; the script does not re-enable them. Find out why setup failed before changing
start types.

## 5. Re-apply configuration customizations

```powershell
.\scripts\exchange-onprem\Invoke-ExchangeConfigBackup.ps1 -Action Compare -BackupPath D:\ExchangeConfigBackup\EX02-20260101
```

Files reported as `Different` were replaced by the update. Prefer merging the specific
settings you customized into the new files. Use `-Action Restore` (preview first, then `-Apply`) only when you know the
old file is compatible with the new build (the script warns when the build changed), and
restart the affected application pools afterwards.

## 6. Exit maintenance mode and verify

```powershell
.\scripts\exchange-onprem\Set-ExchangeMaintenanceMode.ps1 -Mode Exit -Server EX02 -Apply -LogPath D:\Logs\Maintenance-EX02.csv
(.\scripts\exchange-onprem\Set-ExchangeMaintenanceMode.ps1 -Mode Status -Server EX02 | Where-Object Step -EQ 'Verify').Output
```

All components should be `Active`, the cluster node `Up`, and the activation policy back to
the value saved on Enter. Active databases are not moved back automatically; rebalance with
`RedistributeActiveDatabases.ps1 -DagName DAG01 -BalanceDbsByActivationPreference` from the
Exchange `Scripts` folder if your design expects it.

Wait until copy and replay queues are back to normal before patching the next member.
