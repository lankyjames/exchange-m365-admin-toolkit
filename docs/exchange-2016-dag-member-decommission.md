# Runbook: remove a member from a three-node Exchange 2016 DAG

This runbook takes a Database Availability Group (DAG) from three members to two and retires
one Exchange Server 2016 server. The two remaining servers keep running and stay highly
available. The same steps apply to Exchange 2019.

Example names used throughout:

| Item | Example |
|---|---|
| DAG | `DAG01` |
| Remaining members | `EX01`, `EX02` |
| Server being retired | `EX03` |
| File share witness | `FSW01.corp.example.com` |
| AD forest / NetBIOS domain | `corp.example.com` / `CORP` |
| DAG network | `192.0.2.0/24`, DAG IP `192.0.2.50` |

> **Support status:** Exchange Server 2016 and 2019 reached end of support on 14 October 2025.
> Decommissioning is still possible, but the remaining servers no longer get regular security
> updates. Plan the migration or upgrade as a separate piece of work.

## 1. What changes

| | Three members | Two members |
|---|---|---|
| Quorum model | Node Majority | Node and File Share Majority |
| File share witness | Normally not used | **Required** for quorum |
| Survives one mailbox server failure | Yes | Yes, only if the surviving node can reach the witness |
| Database copies per database | Up to 3 | Up to 2 |
| Maintenance flexibility | Higher | During patching one server holds the only active copy |

Exchange switches the cluster quorum model automatically when DAG membership changes. With
two members the witness becomes essential: if the witness is unavailable and one Exchange
server then fails, the other server can lose quorum and dismount its databases.

## 2. Phases

| Phase | Work | Impact |
|---|---|---|
| 1. Discovery | Inventory the DAG, databases, witness and cluster | None |
| 2. Dependencies | Find everything that depends on `EX03` | None |
| 3. Prerequisites | Fix the witness and any cluster resource problems | Low, change-controlled |
| 4. Drain | Move active databases and traffic off `EX03` | Brief client reconnects |
| 5. Remove copies | Remove the passive database copies on `EX03` | Less redundancy until done |
| 6. Remove membership | Remove `EX03` from the DAG | Quorum change |
| 7. Validate | Check quorum, witness, replication and mail flow | None |
| 8. Uninstall and clean up | Uninstall Exchange, remove DNS, load balancer and monitoring entries | None if drained |

Phases 1 to 4 can be rolled back easily. Treat the end of phase 4 as the go/no-go checkpoint.

## 3. Phase 1: discovery (read-only)

Run in the Exchange Management Shell on a healthy member.

```powershell
# DAG membership and witness
Get-DatabaseAvailabilityGroup DAG01 -Status |
    Format-List Name, Servers, OperationalServers, PrimaryActiveManager, WitnessServer,
        WitnessDirectory, WitnessShareInUse, AlternateWitnessServer, DatacenterActivationMode,
        DatabaseAvailabilityGroupIpAddresses

# Databases and where they are active
Get-MailboxDatabase -Status | Format-Table Name, Server, Mounted -AutoSize
Get-MailboxDatabaseCopyStatus * |
    Format-Table Name, Status, CopyQueueLength, ReplayQueueLength, ContentIndexState -AutoSize

# Replication health on every member
Get-DatabaseAvailabilityGroup DAG01 | ForEach-Object { $_.Servers | ForEach-Object { Test-ReplicationHealth -Identity $_ } }

# Activation settings and component state
Get-MailboxServer | Format-Table Name, DatabaseCopyAutoActivationPolicy, DatabaseCopyActivationDisabledAndMoveNow -AutoSize
Get-ServerComponentState -Identity EX03 | Format-Table Component, State -AutoSize
```

On a member with the Failover Clustering tools installed:

```powershell
Get-ClusterNode | Format-Table Name, State, NodeWeight, DynamicWeight
Get-ClusterQuorum | Format-List *
Get-ClusterResource | Format-Table Name, ResourceType, State, OwnerGroup, OwnerNode -AutoSize
```

Confirm that **every database has a healthy copy on `EX01` or `EX02`** and that both
remaining servers can carry the full active load on their own (CPU, memory, disk, and
licensing for the mailbox count).

If the server being retired hosts the Primary Active Manager (PAM) or active databases,
retiring a server with only passive copies is simpler. When you have a choice, retire the
member with the least active responsibility.

## 4. Phase 2: dependencies

Replication is only part of what a server does. Check whether `EX03` is used for:

- **SMTP:** receive connectors (application relay, printers and scanners, line-of-business
  apps configured with the server name or IP), send connector source servers, smart hosts.
- **Client access:** load balancer pool membership, DNS records, Autodiscover, OWA, EWS,
  ActiveSync, MAPI/HTTP.
- **Certificates:** certificates bound to services only on this server.
- **Hybrid:** hybrid configuration and connectors to Exchange Online.
- **Other:** public folder mailboxes, journaling or archiving agents, backup jobs, monitoring.

```powershell
Get-ReceiveConnector -Server EX03 | Format-Table Identity, Bindings, RemoteIPRanges -Wrap
Get-SendConnector | Format-List Name, SourceTransportServers
Get-ExchangeCertificate -Server EX03 | Format-List Thumbprint, Subject, Services, NotAfter
Get-ClientAccessService -Identity EX03 | Format-List AutoDiscoverServiceInternalUri
Get-OwaVirtualDirectory -Server EX03 | Format-List InternalUrl, ExternalUrl
Get-WebServicesVirtualDirectory -Server EX03 | Format-List InternalUrl, ExternalUrl
Get-Mailbox -PublicFolder -Server EX03
```

Also review the SMTP receive logs on `EX03` for remote IP addresses that still send mail
directly to it. Move these dependencies to the remaining servers (or the load-balanced
name) and test them before going further.

## 5. Phase 3: prerequisites (witness and cluster)

### 5.1 Make sure the witness works

With three members the witness is normally idle, so a broken witness can go unnoticed. Check
it from **both** remaining servers:

```powershell
Resolve-DnsName FSW01.corp.example.com
Test-NetConnection FSW01.corp.example.com -Port 445
```

If the configured witness no longer resolves or is unreachable, configure a new one before
removing `EX03`.

**Choosing a witness host**

| Host | Recommendation |
|---|---|
| Existing Windows member server (file server, utility server) | Best: no extra VM, limited privilege exposure |
| Small dedicated Windows Server VM | Good: isolates the witness |
| Exchange server outside this DAG | Supported |
| Windows Server VM in a third site or in Azure | Good for multi-site DAGs |
| Domain controller | Avoid (see below) |
| Member of the same DAG | Not allowed |
| NAS or Linux/Samba share, Azure Cloud Witness | Not a documented Exchange DAG witness option |

Requirements:

- Windows Server, joined to the **same Active Directory forest** as Exchange. A server in a
  child domain of the forest is fine; a server in another forest (even with a trust) is not.
- Not a member of the DAG.
- SMB (TCP 445) reachable from both remaining members; WMI/RPC must not be blocked, because
  Exchange creates the share remotely.
- If the host is not an Exchange server, add the forest's `Exchange Trusted Subsystem`
  universal group to the host's local **Administrators** group.

**Why not a domain controller:** a DC has no local Administrators group. Adding
`Exchange Trusted Subsystem` to the domain's built-in Administrators group gives Exchange
servers administrative rights across the domain. Only consider it if nothing else exists,
and document the risk.

**Configure the witness**

On the witness host (elevated PowerShell):

```powershell
Add-LocalGroupMember -Group 'Administrators' -Member 'CORP\Exchange Trusted Subsystem'
Get-LocalGroupMember -Group 'Administrators'
```

In the Exchange Management Shell:

```powershell
Set-DatabaseAvailabilityGroup -Identity DAG01 `
    -WitnessServer FSW01.corp.example.com `
    -WitnessDirectory 'C:\DAGFileShareWitnesses\DAG01.corp.example.com'

Get-DatabaseAvailabilityGroup DAG01 -Status |
    Format-List Name, WitnessServer, WitnessDirectory, WitnessShareInUse
```

You do not need to create the folder or share. `WitnessShareInUse : None` and
`QuorumType : Majority` are expected while the DAG still has three members; the witness is
used after the change to two members.

The alternate witness settings are used for datacenter switchovers only; they do not act as
an automatic standby for the primary witness. Clean up obsolete alternate witness values
separately.

### 5.2 Check the cluster administrative access point

DAGs created with an IP address and network name (not IP-less DAGs) have `Cluster Name` and
`IP Address` resources. A failed resource does not stop replication, but
`Test-ReplicationHealth` reports a failed `QuorumGroup` check, and it should be healthy
before quorum changes.

```powershell
Get-ClusterResourceDependency 'Cluster Name'
Get-ClusterResource | Where-Object ResourceType -EQ 'IP Address' | Format-Table Name, State, OwnerNode
Get-ClusterResource | Where-Object ResourceType -EQ 'IP Address' | Get-ClusterParameter
Get-ClusterNetwork | Format-Table Name, Address, AddressMask, Role
```

Common causes and fixes:

| Symptom | Likely cause | Fix |
|---|---|---|
| IP resource `Failed`, subnet mask differs from the cluster network's mask | Wrong mask on the resource | Correct the mask in a maintenance window, then check that the resource comes online |
| IP resource `Offline` for a subnet the remaining servers no longer use | Legacy network | Remove the address with Exchange, not by deleting the cluster resource |
| `Cluster Name` offline | No healthy IP resource satisfies its OR dependency | Fix one of the IP resources |

```powershell
# Correct the mask on one IP resource to match the cluster network (check the resource name first)
Get-ClusterResource -Name 'IPv4 Static Address 1 (Cluster Group)' |
    Set-ClusterParameter -Name SubnetMask -Value '255.255.255.0'

# Keep only the DAG addresses the remaining servers need
Set-DatabaseAvailabilityGroup -Identity DAG01 -DatabaseAvailabilityGroupIpAddresses 192.0.2.50
```

Change one thing at a time and re-check cluster resources, database copy status and
`Test-ReplicationHealth` after each change. Do not force quorum or delete cluster resources
by hand.

## 6. Phase 4: drain the server

Use the maintenance procedure to move everything off `EX03`. The script in this repository
runs the documented steps and stops at the first failure:

```powershell
.\scripts\exchange-onprem\Set-ExchangeMaintenanceMode.ps1 -Mode Enter -Server EX03 -RedirectTarget ex01.corp.example.com
.\scripts\exchange-onprem\Set-ExchangeMaintenanceMode.ps1 -Mode Enter -Server EX03 -RedirectTarget ex01.corp.example.com -Apply -LogPath .\EX03-drain.csv
```

Then confirm that nothing is active on `EX03`:

```powershell
Get-MailboxDatabaseCopyStatus -Server EX03 | Format-Table Name, Status -AutoSize   # no 'Mounted'
Get-Queue -Server EX03
```

Remove `EX03` from load balancer pools and client-facing DNS now and watch logs for a few
days if you can.

**Rollback checkpoint:** `EX03` is still a DAG member. If anything fails, run
`Set-ExchangeMaintenanceMode.ps1 -Mode Exit -Server EX03 -Apply` (it restores the saved
activation policy) and restore load balancer and DNS.

## 7. Phase 5: remove database copies

List the copies on `EX03`, then remove them one at a time and confirm the remaining copy is
healthy after each:

```powershell
Get-MailboxDatabaseCopyStatus -Server EX03 | Format-Table Name, Status -AutoSize

Remove-MailboxDatabaseCopy -Identity 'DB01\EX03'
Get-MailboxDatabaseCopyStatus -Identity DB01 | Format-Table Name, Status, CopyQueueLength, ReplayQueueLength
```

`Remove-MailboxDatabaseCopy` removes only the configuration; the database and log files stay
on disk on `EX03` until the server is retired. Never remove a **database**, only the copies
on the retiring server.

## 8. Phase 6: remove DAG membership

Confirm the witness (section 5.1) one last time, then:

```powershell
Remove-DatabaseAvailabilityGroupServer -Identity DAG01 -MailboxServer EX03
```

Do not use `-ConfigurationOnly` for a healthy server; it is meant for servers that are
already gone and skips safeguards.

## 9. Phase 7: validate

```powershell
Get-ClusterQuorum | Format-List *                       # expect a file share witness
Get-ClusterResource | Format-Table Name, ResourceType, State -AutoSize   # 'File Share Witness' Online
Get-DatabaseAvailabilityGroup DAG01 -Status |
    Format-List Servers, OperationalServers, WitnessServer, WitnessShareInUse   # WitnessShareInUse: Primary
Test-ReplicationHealth -Identity EX01
Test-ReplicationHealth -Identity EX02
Get-MailboxDatabaseCopyStatus * | Format-Table Name, Status, CopyQueueLength, ReplayQueueLength -AutoSize
```

Acceptance checklist:

- [ ] All databases mounted and healthy, with the expected copies on `EX01` and `EX02`
- [ ] Both members pass `Test-ReplicationHealth` (including `QuorumGroup`)
- [ ] Cluster quorum uses the file share witness, and the witness resource is online
- [ ] Internal and external mail flow works in both directions
- [ ] Outlook, OWA, mobile devices and Autodiscover work through the load-balanced names
- [ ] No application or device still sends to `EX03`
- [ ] A planned switchover between `EX01` and `EX02` succeeds (in a maintenance window)

## 10. Phase 8: uninstall and clean up

1. Uninstall Exchange from `EX03` with Exchange Setup (`Setup.exe /Mode:Uninstall
   /IAcceptExchangeServerLicenseTerms_DiagnosticDataOFF`) or Programs and Features. Do not
   just delete the VM or remove Exchange objects from Active Directory by hand.
2. Remove the server's DNS records, load balancer entries, firewall rules, monitoring
   targets, backup jobs and certificates that were issued only for it.
3. Check that setup removed the server from the `Exchange Servers` group and from the
   organization (`Get-ExchangeServer` no longer lists it), then decommission the computer
   according to your process.
4. Update documentation: DAG membership, witness location, IP addresses and runbooks.
