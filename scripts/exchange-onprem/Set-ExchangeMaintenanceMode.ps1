#Requires -Version 5.1

<#
.SYNOPSIS
    Puts an Exchange Server 2016/2019 mailbox server into maintenance mode or takes it out.

.DESCRIPTION
    Runs the documented maintenance-mode sequence for a mailbox server, as a fixed list of
    steps with logging, so the same procedure is followed every time before and after
    patching (for example installing a cumulative update).

    Enter:  drain HubTransport, restart transport services, redirect queued messages to
            another server, suspend the cluster node, move active databases off and block
            activation, wait until no database is mounted and the queues are empty, then
            set ServerWideOffline to Inactive.
    Exit:   set ServerWideOffline to Active, resume the cluster node, allow activation again,
            restore the auto-activation policy, set HubTransport to Active and restart the
            transport services.
    Status: read-only report of component states, cluster node state, activation settings,
            mounted databases and queue length.

    DAG-specific steps are skipped automatically on servers that are not DAG members.
    Without -Apply the script only previews: read-only checks run and every state-changing
    step is reported as Planned. With -Apply each state change also runs through
    ShouldProcess, so -WhatIf and -Confirm work as usual. The sequence stops at the first
    failed step.

    Enter saves the server's DatabaseCopyAutoActivationPolicy to a small JSON state file
    before blocking activation, and Exit restores exactly that value. If no state file
    exists (for example Exit runs from another machine), pass -AutoActivationPolicy.

    Active databases are not moved back on Exit. Rebalance afterwards with
    RedistributeActiveDatabases.ps1 from the Exchange Scripts folder if required.

.PARAMETER Mode
    Enter, Exit or Status.

.PARAMETER Server
    Name of the Exchange server to service.

.PARAMETER RedirectTarget
    Enter only. FQDN of another mailbox server that receives the messages still queued on
    -Server (Redirect-Message). If omitted, the redirect step is skipped with a warning.

.PARAMETER AutoActivationPolicy
    Exit only. DatabaseCopyAutoActivationPolicy to restore. Overrides the value saved by
    Enter. Required on Exit when no saved value exists and the policy is still Blocked.

.PARAMETER StatePath
    Folder for the saved activation policy (one <server>.json file per server).
    Default: ExchangeMaintenance under the ProgramData folder of the machine running the script.

.PARAMETER Apply
    Make the changes. Without it the script previews the steps (checks still run).

.PARAMETER TransportService
    Services restarted after the HubTransport state changes.
    Default: MSExchangeTransport and MSExchangeFrontEndTransport.

.PARAMETER DatabaseMoveTimeoutSeconds
    Enter only. How long to wait for active databases to move off the server. Default: 900.

.PARAMETER QueueDrainTimeoutSeconds
    Enter only. How long to wait for the transport queues (excluding Poison and Shadow
    Redundancy) to empty. Default: 900.

.PARAMETER PollIntervalSeconds
    Interval between checks while waiting. Default: 15.

.PARAMETER SkipQueueDrainCheck
    Enter only. Do not wait for the queues to drain.

.PARAMETER LogPath
    Optional CSV file that receives one row per step (appended).

.EXAMPLE
    .\Set-ExchangeMaintenanceMode.ps1 -Mode Enter -Server EX02 -RedirectTarget ex01.corp.example.com

    Preview: runs the checks and lists the planned steps for EX02 without changing anything.

.EXAMPLE
    .\Set-ExchangeMaintenanceMode.ps1 -Mode Enter -Server EX02 -RedirectTarget ex01.corp.example.com -Apply `
        -LogPath "C:\Logs\Maintenance-EX02-$(Get-Date -Format yyyyMMdd-HHmmss).csv"

.EXAMPLE
    .\Set-ExchangeMaintenanceMode.ps1 -Mode Exit -Server EX02 -Apply -LogPath C:\Logs\Maintenance-EX02.csv

    Restores the activation policy saved by Enter.

.EXAMPLE
    (.\Set-ExchangeMaintenanceMode.ps1 -Mode Status -Server EX02 | Where-Object Step -EQ 'Verify').Output

.NOTES
    Requires: Exchange Management Shell with Organization Management or Server Management
    rights; the FailoverClusters module for DAG members; PowerShell remoting to -Server when
    the script runs on another machine (used to restart the transport services).
    Based on the Microsoft procedure for Exchange Server maintenance mode.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Enter', 'Exit', 'Status')]
    [string]$Mode,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Server,

    [ValidateNotNullOrEmpty()]
    [string]$RedirectTarget,

    [ValidateSet('Unrestricted', 'IntrasiteOnly', 'Blocked')]
    [string]$AutoActivationPolicy,

    [ValidateNotNullOrEmpty()]
    [string]$StatePath,

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string[]]$TransportService = @('MSExchangeTransport', 'MSExchangeFrontEndTransport'),

    [ValidateRange(0, 14400)]
    [int]$DatabaseMoveTimeoutSeconds = 900,

    [ValidateRange(0, 14400)]
    [int]$QueueDrainTimeoutSeconds = 900,

    [ValidateRange(1, 600)]
    [int]$PollIntervalSeconds = 15,

    [switch]$SkipQueueDrainCheck,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath
)

function Test-IsLocalComputer {
    <#
    .SYNOPSIS
        Tests whether a computer name refers to the local computer.
    .PARAMETER ComputerName
        Short name or FQDN.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$ComputerName)

    $short = ($ComputerName -split '\.')[0]
    return ($short -eq 'localhost' -or $short -eq '.' -or ($env:COMPUTERNAME -and $short -eq $env:COMPUTERNAME))
}

function Invoke-ServiceRestart {
    <#
    .SYNOPSIS
        Restarts services on the local computer or, through PowerShell remoting, on another server.
    .PARAMETER ComputerName
        Target server.
    .PARAMETER Name
        Service names.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)][string[]]$Name
    )

    if (Test-IsLocalComputer -ComputerName $ComputerName) {
        foreach ($serviceName in $Name) { Restart-Service -Name $serviceName -Force -ErrorAction Stop }
    }
    else {
        Invoke-Command -ComputerName $ComputerName -ErrorAction Stop -ScriptBlock {
            $using:Name | ForEach-Object { Restart-Service -Name $_ -Force -ErrorAction Stop }
        }
    }
    "Restarted: $($Name -join ', ')"
}

function Get-MountedDatabaseCopy {
    <#
    .SYNOPSIS
        Returns the names of database copies mounted (active) on a server.
    .PARAMETER Server
        Mailbox server.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Server)

    @(Get-MailboxDatabaseCopyStatus -Server $Server -ErrorAction Stop |
            Where-Object { [string]$_.Status -eq 'Mounted' } |
            ForEach-Object { [string]$_.Name })
}

function Get-QueuedMessageCount {
    <#
    .SYNOPSIS
        Returns the number of messages queued on a server, excluding Poison and Shadow Redundancy queues.
    .PARAMETER Server
        Transport server.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][string]$Server)

    $total = 0
    foreach ($queue in @(Get-Queue -Server $Server -ErrorAction Stop)) {
        if ([string]$queue.DeliveryType -eq 'ShadowRedundancy') { continue }
        if ([string]$queue.Identity -like '*\Poison') { continue }
        $total += [int]$queue.MessageCount
    }
    return $total
}

function Wait-MaintenanceCondition {
    <#
    .SYNOPSIS
        Polls a condition until it reports Done or the timeout expires.
    .PARAMETER Condition
        Script block that receives the context and returns an object with Done and Detail.
    .PARAMETER Context
        Maintenance context hashtable.
    .PARAMETER TimeoutSeconds
        Maximum wait.
    .PARAMETER PollIntervalSeconds
        Delay between checks.
    .PARAMETER Description
        Text used in the timeout error.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][scriptblock]$Condition,
        [Parameter(Mandatory)][hashtable]$Context,
        [int]$TimeoutSeconds,
        [int]$PollIntervalSeconds,
        [string]$Description
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        $state = & $Condition $Context
        if ($state.Done) { return $state.Detail }
        if ((Get-Date) -ge $deadline) {
            throw "Timed out after $TimeoutSeconds seconds waiting for $Description. $($state.Detail)"
        }
        Write-Verbose "Waiting for ${Description}: $($state.Detail)"
        Start-Sleep -Seconds $PollIntervalSeconds
    }
}

function Get-MaintenanceStateFile {
    <#
    .SYNOPSIS
        Returns the path of the state file for a server.
    .PARAMETER StatePath
        State folder.
    .PARAMETER Server
        Server name.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$StatePath, [Parameter(Mandatory)][string]$Server)

    Join-Path -Path $StatePath -ChildPath ("{0}.json" -f (($Server -split '\.')[0]).ToUpperInvariant())
}

function Save-MaintenanceState {
    <#
    .SYNOPSIS
        Saves the activation policy found before maintenance, unless a saved value must be kept.
    .DESCRIPTION
        If the policy is already Blocked and a state file exists (Enter re-run after a partial
        failure), the existing file is kept so the original value is not overwritten.
    .PARAMETER StatePath
        State folder.
    .PARAMETER Server
        Server name.
    .PARAMETER AutoActivationPolicy
        Policy found before maintenance.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$StatePath,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$AutoActivationPolicy
    )

    $file = Get-MaintenanceStateFile -StatePath $StatePath -Server $Server
    if ($AutoActivationPolicy -eq 'Blocked' -and (Test-Path -LiteralPath $file)) {
        return "Kept existing saved policy in $file"
    }
    $null = New-Item -ItemType Directory -Path $StatePath -Force
    [pscustomobject]@{
        Server               = $Server
        AutoActivationPolicy = $AutoActivationPolicy
        SavedAt              = (Get-Date).ToString('o')
    } | ConvertTo-Json | Set-Content -LiteralPath $file -Encoding UTF8
    return "Saved policy $AutoActivationPolicy to $file"
}

function Get-RestorePolicy {
    <#
    .SYNOPSIS
        Decides which activation policy Exit restores.
    .DESCRIPTION
        Order: explicit -AutoActivationPolicy; the value saved by Enter; the current policy if
        it is not Blocked (nothing to restore). Otherwise throws, because guessing a value
        (for example Unrestricted) could change the server's intended configuration.
    .PARAMETER Requested
        Value of -AutoActivationPolicy, if any.
    .PARAMETER StateFile
        State file path.
    .PARAMETER CurrentPolicy
        Current DatabaseCopyAutoActivationPolicy.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Requested, [Parameter(Mandatory)][string]$StateFile, [string]$CurrentPolicy)

    if ($Requested) { return $Requested }
    if (Test-Path -LiteralPath $StateFile) {
        $saved = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
        if ($saved.AutoActivationPolicy -in 'Unrestricted', 'IntrasiteOnly', 'Blocked') { return [string]$saved.AutoActivationPolicy }
        throw "State file '$StateFile' does not contain a valid AutoActivationPolicy."
    }
    if ($CurrentPolicy -and $CurrentPolicy -ne 'Blocked') { return $CurrentPolicy }
    throw "No saved activation policy found ($StateFile) and the current policy is Blocked. Pass -AutoActivationPolicy with the value the server had before maintenance."
}

function Get-MaintenanceStep {
    <#
    .SYNOPSIS
        Returns the ordered list of maintenance steps for a mode.
    .DESCRIPTION
        Each step has a Name, a Kind (Check = read-only, always runs; Change = state change,
        runs through ShouldProcess; Wait = polling, skipped under -WhatIf), a DagOnly flag,
        an optional SkipReason, and an Action script block that receives the context.
    .PARAMETER Mode
        Enter, Exit or Status.
    .PARAMETER Context
        Maintenance context hashtable (used only to decide skip reasons).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Enter', 'Exit', 'Status')][string]$Mode,
        [Parameter(Mandatory)][hashtable]$Context
    )

    $step = {
        param($Name, $Kind, $Description, $Action, [bool]$DagOnly = $false, $SkipReason = $null)
        [pscustomobject]@{ Name = $Name; Kind = $Kind; Description = $Description; Action = $Action; DagOnly = $DagOnly; SkipReason = $SkipReason }
    }

    $precheck = & $step 'Precheck' 'Check' 'Validate server, DAG membership and redirect target' {
        param($C)
        $null = Get-ExchangeServer -Identity $C.Server -ErrorAction Stop
        $mailboxServer = Get-MailboxServer -Identity $C.Server -ErrorAction Stop
        $C.IsDagMember = -not [string]::IsNullOrWhiteSpace([string]$mailboxServer.DatabaseAvailabilityGroup)
        $C.PreviousAutoActivationPolicy = [string]$mailboxServer.DatabaseCopyAutoActivationPolicy
        if ($C.IsDagMember -and $C.Mode -ne 'Status' -and -not (Get-Command -Name Suspend-ClusterNode -ErrorAction SilentlyContinue)) {
            throw 'The FailoverClusters module is required for DAG members. Install the Failover Clustering management tools.'
        }
        if ($C.Mode -eq 'Exit' -and $C.IsDagMember) {
            $C.RestorePolicy = Get-RestorePolicy -Requested $C.AutoActivationPolicy -CurrentPolicy $C.PreviousAutoActivationPolicy `
                -StateFile (Get-MaintenanceStateFile -StatePath $C.StatePath -Server $C.Server)
        }
        if ($C.RedirectTarget) {
            if ((($C.RedirectTarget -split '\.')[0]) -eq (($C.Server -split '\.')[0])) {
                throw 'RedirectTarget must be a different server.'
            }
            $null = Get-ExchangeServer -Identity $C.RedirectTarget -ErrorAction Stop
        }
        "DAG member: $($C.IsDagMember); DAG: $($mailboxServer.DatabaseAvailabilityGroup); auto-activation policy: $($C.PreviousAutoActivationPolicy)$(if ($C.RestorePolicy) { "; will restore: $($C.RestorePolicy)" })"
    }

    $verify = & $step 'Verify' 'Check' 'Report component, cluster, activation and queue state' {
        param($C)
        $components = @(Get-ServerComponentState -Identity $C.Server -ErrorAction Stop)
        $mailboxServer = Get-MailboxServer -Identity $C.Server -ErrorAction Stop
        $clusterState = $null
        if ($C.IsDagMember -and (Get-Command -Name Get-ClusterNode -ErrorAction SilentlyContinue)) {
            $clusterState = [string](Get-ClusterNode -Name $C.Server -Cluster $C.Server -ErrorAction Stop).State
        }
        $summary = [pscustomobject]@{
            Server                           = $C.Server
            InactiveComponents               = @($components | Where-Object { [string]$_.State -ne 'Active' } | ForEach-Object { "$($_.Component)=$($_.State)" })
            ComponentStates                  = @($components | ForEach-Object { "$($_.Component)=$($_.State)" })
            ClusterNodeState                 = $clusterState
            AutoActivationPolicy             = [string]$mailboxServer.DatabaseCopyAutoActivationPolicy
            ActivationDisabledAndMoveNow     = $mailboxServer.DatabaseCopyActivationDisabledAndMoveNow
            MountedDatabases                 = @(Get-MountedDatabaseCopy -Server $C.Server)
            QueuedMessages                   = Get-QueuedMessageCount -Server $C.Server
        }
        $C.Verification = $summary
        "Inactive components: $($summary.InactiveComponents.Count); cluster node: $clusterState; mounted databases: $($summary.MountedDatabases.Count); queued messages: $($summary.QueuedMessages)"
    }

    $restartTransport = & $step 'RestartTransport' 'Change' 'Restart transport services' {
        param($C)
        Invoke-ServiceRestart -ComputerName $C.Server -Name $C.TransportService
    }

    switch ($Mode) {
        'Status' { $precheck; $verify }
        'Enter' {
            $precheck
            & $step 'DrainHubTransport' 'Change' 'Set HubTransport to Draining' {
                param($C)
                Set-ServerComponentState -Identity $C.Server -Component HubTransport -State Draining -Requester Maintenance -ErrorAction Stop
                'HubTransport=Draining'
            }
            $restartTransport
            & $step 'RedirectMessages' 'Change' 'Redirect queued messages to the target server' {
                param($C)
                Redirect-Message -Server $C.Server -Target $C.RedirectTarget -Confirm:$false -ErrorAction Stop
                "Redirected to $($C.RedirectTarget)"
            } $false $(if (-not $Context.RedirectTarget) { 'No -RedirectTarget specified' })
            & $step 'SuspendClusterNode' 'Change' 'Suspend the cluster node' {
                param($C)
                $null = Suspend-ClusterNode -Name $C.Server -Cluster $C.Server -ErrorAction Stop
                'Cluster node suspended'
            } $true
            & $step 'DisableDatabaseActivation' 'Change' 'Set DatabaseCopyActivationDisabledAndMoveNow to True' {
                param($C)
                Set-MailboxServer -Identity $C.Server -DatabaseCopyActivationDisabledAndMoveNow $true -ErrorAction Stop
                'DatabaseCopyActivationDisabledAndMoveNow=True'
            } $true
            & $step 'BlockAutoActivation' 'Change' 'Set DatabaseCopyAutoActivationPolicy to Blocked' {
                param($C)
                $saved = Save-MaintenanceState -StatePath $C.StatePath -Server $C.Server -AutoActivationPolicy $C.PreviousAutoActivationPolicy
                Set-MailboxServer -Identity $C.Server -DatabaseCopyAutoActivationPolicy Blocked -ErrorAction Stop
                "DatabaseCopyAutoActivationPolicy=Blocked (was $($C.PreviousAutoActivationPolicy)); $saved"
            } $true
            & $step 'WaitForDatabaseMoves' 'Wait' 'Wait until no database copy is mounted' {
                param($C)
                Wait-MaintenanceCondition -Context $C -TimeoutSeconds $C.DatabaseMoveTimeoutSeconds -PollIntervalSeconds $C.PollIntervalSeconds `
                    -Description 'active databases to move' -Condition {
                    param($Ctx)
                    $mounted = @(Get-MountedDatabaseCopy -Server $Ctx.Server)
                    [pscustomobject]@{ Done = ($mounted.Count -eq 0); Detail = "Mounted: $($mounted -join ', ')" }
                }
            } $true
            & $step 'WaitForQueueDrain' 'Wait' 'Wait until the transport queues are empty' {
                param($C)
                Wait-MaintenanceCondition -Context $C -TimeoutSeconds $C.QueueDrainTimeoutSeconds -PollIntervalSeconds $C.PollIntervalSeconds `
                    -Description 'transport queues to drain' -Condition {
                    param($Ctx)
                    $count = Get-QueuedMessageCount -Server $Ctx.Server
                    [pscustomobject]@{ Done = ($count -eq 0); Detail = "Queued messages: $count" }
                }
            } $false $(if ($Context.SkipQueueDrainCheck) { '-SkipQueueDrainCheck specified' })
            & $step 'ServerWideOffline' 'Change' 'Set ServerWideOffline to Inactive' {
                param($C)
                Set-ServerComponentState -Identity $C.Server -Component ServerWideOffline -State Inactive -Requester Maintenance -ErrorAction Stop
                'ServerWideOffline=Inactive'
            }
            $verify
        }
        'Exit' {
            $precheck
            & $step 'ServerWideOnline' 'Change' 'Set ServerWideOffline to Active' {
                param($C)
                Set-ServerComponentState -Identity $C.Server -Component ServerWideOffline -State Active -Requester Maintenance -ErrorAction Stop
                'ServerWideOffline=Active'
            }
            & $step 'ResumeClusterNode' 'Change' 'Resume the cluster node' {
                param($C)
                $null = Resume-ClusterNode -Name $C.Server -Cluster $C.Server -ErrorAction Stop
                'Cluster node resumed'
            } $true
            & $step 'EnableDatabaseActivation' 'Change' 'Set DatabaseCopyActivationDisabledAndMoveNow to False' {
                param($C)
                Set-MailboxServer -Identity $C.Server -DatabaseCopyActivationDisabledAndMoveNow $false -ErrorAction Stop
                'DatabaseCopyActivationDisabledAndMoveNow=False'
            } $true
            & $step 'RestoreAutoActivation' 'Change' 'Restore DatabaseCopyAutoActivationPolicy' {
                param($C)
                Set-MailboxServer -Identity $C.Server -DatabaseCopyAutoActivationPolicy $C.RestorePolicy -ErrorAction Stop
                $file = Get-MaintenanceStateFile -StatePath $C.StatePath -Server $C.Server
                if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
                "DatabaseCopyAutoActivationPolicy=$($C.RestorePolicy) (was $($C.PreviousAutoActivationPolicy))"
            } $true
            & $step 'ActivateHubTransport' 'Change' 'Set HubTransport to Active' {
                param($C)
                Set-ServerComponentState -Identity $C.Server -Component HubTransport -State Active -Requester Maintenance -ErrorAction Stop
                'HubTransport=Active'
            }
            $restartTransport
            $verify
        }
    }
}

function Invoke-MaintenanceStep {
    <#
    .SYNOPSIS
        Runs maintenance steps in order and returns one result object per step.
    .DESCRIPTION
        Check steps always run. Without -Apply, Change and Wait steps are reported as Planned.
        With -Apply, Change steps run only when ShouldProcess approves them and Wait steps are
        skipped under -WhatIf. DagOnly steps are skipped on non-DAG servers.
        Execution stops after the first failed step; later steps are reported as NotRun.
    .PARAMETER Step
        Steps from Get-MaintenanceStep.
    .PARAMETER Context
        Maintenance context hashtable.
    .PARAMETER Apply
        Run Change and Wait steps; otherwise report them as Planned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][object[]]$Step,
        [Parameter(Mandatory)][hashtable]$Context,
        [switch]$Apply
    )

    $failed = $false
    $order = 0
    foreach ($item in $Step) {
        $order++
        $result = [pscustomobject][ordered]@{
            Order    = $order
            Server   = $Context.Server
            Mode     = $Context.Mode
            Step     = $item.Name
            Kind     = $item.Kind
            Outcome  = $null
            Detail   = $null
            Started  = Get-Date
            Finished = $null
            Output   = $null
        }

        if ($failed) {
            $result.Outcome = 'NotRun'
        }
        elseif ($item.SkipReason) {
            $result.Outcome = 'Skipped'
            $result.Detail = $item.SkipReason
            Write-Warning "$($item.Name) skipped: $($item.SkipReason)"
        }
        elseif ($item.DagOnly -and -not $Context.IsDagMember) {
            $result.Outcome = 'Skipped'
            $result.Detail = 'Server is not a DAG member'
        }
        elseif ($item.Kind -in 'Change', 'Wait' -and -not $Apply) {
            $result.Outcome = 'Planned'
            $result.Detail = $item.Description
        }
        elseif ($item.Kind -eq 'Wait' -and $WhatIfPreference) {
            $result.Outcome = 'WhatIf'
            $result.Detail = $item.Description
        }
        elseif ($item.Kind -eq 'Change' -and -not $PSCmdlet.ShouldProcess($Context.Server, $item.Description)) {
            $result.Outcome = 'WhatIf'
            $result.Detail = $item.Description
        }
        else {
            Write-Verbose "[$order] $($item.Name): $($item.Description)"
            try {
                $output = & $item.Action $Context
                $result.Outcome = 'Completed'
                $result.Detail = (@($output) | ForEach-Object { [string]$_ }) -join '; '
                if ($item.Name -eq 'Verify') { $result.Output = $Context.Verification }
            }
            catch {
                $failed = $true
                $result.Outcome = 'Failed'
                $result.Detail = $_.Exception.Message
                Write-Error -Message "Step $($item.Name) failed: $($_.Exception.Message)" -ErrorAction Continue
            }
        }
        $result.Finished = Get-Date
        $result
    }
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if (-not (Get-Command -Name Set-ServerComponentState -ErrorAction SilentlyContinue)) {
        throw 'Exchange cmdlets are not available. Run from the Exchange Management Shell.'
    }

    if (-not $StatePath) {
        $StatePath = Join-Path -Path ([Environment]::GetFolderPath('CommonApplicationData')) -ChildPath 'ExchangeMaintenance'
    }

    $context = @{
        Mode                       = $Mode
        Server                     = $Server
        RedirectTarget             = $RedirectTarget
        AutoActivationPolicy       = $AutoActivationPolicy
        StatePath                  = $StatePath
        RestorePolicy              = $null
        TransportService           = $TransportService
        DatabaseMoveTimeoutSeconds = $DatabaseMoveTimeoutSeconds
        QueueDrainTimeoutSeconds   = $QueueDrainTimeoutSeconds
        PollIntervalSeconds        = $PollIntervalSeconds
        SkipQueueDrainCheck        = [bool]$SkipQueueDrainCheck
        IsDagMember                = $false
        PreviousAutoActivationPolicy = $null
        Verification               = $null
    }

    $steps = Get-MaintenanceStep -Mode $Mode -Context $context
    $results = @(Invoke-MaintenanceStep -Step $steps -Context $context -Apply:$Apply)
    if (-not $Apply -and $Mode -ne 'Status') { Write-Verbose 'Preview only. Re-run with -Apply to make the changes.' }

    if ($LogPath) {
        $results | Select-Object Order, Server, Mode, Step, Kind, Outcome, Detail, Started, Finished |
            Export-Csv -Path $LogPath -NoTypeInformation -Append -Encoding UTF8
        Write-Verbose "Step log appended to $LogPath."
    }

    $results
    if ($results | Where-Object Outcome -EQ 'Failed') {
        throw "Maintenance mode '$Mode' stopped at a failed step. Review the results before continuing."
    }
}
catch {
    throw "Set-ExchangeMaintenanceMode failed: $($_.Exception.Message)"
}
