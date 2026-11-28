BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:ScriptPath = Join-Path $PSScriptRoot '..\scripts\exchange-onprem\Set-ExchangeMaintenanceMode.ps1'

    Add-CommandStub -Name Get-ExchangeServer -Parameter Identity
    Add-CommandStub -Name Get-MailboxServer -Parameter Identity
    Add-CommandStub -Name Set-MailboxServer -Parameter Identity, DatabaseCopyActivationDisabledAndMoveNow, DatabaseCopyAutoActivationPolicy
    Add-CommandStub -Name Set-ServerComponentState -Parameter Identity, Component, State, Requester
    Add-CommandStub -Name Get-ServerComponentState -Parameter Identity
    Add-CommandStub -Name Redirect-Message -Parameter Server, Target
    Add-CommandStub -Name Get-MailboxDatabaseCopyStatus -Parameter Server
    Add-CommandStub -Name Get-Queue -Parameter Server
    Add-CommandStub -Name Suspend-ClusterNode -Parameter Name, Cluster
    Add-CommandStub -Name Resume-ClusterNode -Parameter Name, Cluster
    Add-CommandStub -Name Get-ClusterNode -Parameter Name, Cluster
    . (Get-ScriptFunctionBlock -Path $script:ScriptPath)

    function Get-TestContext {
        param($Mode = 'Enter', $RedirectTarget = 'ex01.corp.example.com', [switch]$SkipQueueDrainCheck)
        @{
            Mode = $Mode; Server = 'EX02'; RedirectTarget = $RedirectTarget; AutoActivationPolicy = $null
            StatePath = (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))); RestorePolicy = $null
            TransportService = @('MSExchangeTransport', 'MSExchangeFrontEndTransport')
            DatabaseMoveTimeoutSeconds = 5; QueueDrainTimeoutSeconds = 5; PollIntervalSeconds = 1
            SkipQueueDrainCheck = [bool]$SkipQueueDrainCheck; IsDagMember = $false; PreviousAutoActivationPolicy = $null; Verification = $null
        }
    }

    $script:EnterOrder = @('Precheck', 'DrainHubTransport', 'RestartTransport', 'RedirectMessages', 'SuspendClusterNode',
        'DisableDatabaseActivation', 'BlockAutoActivation', 'WaitForDatabaseMoves', 'WaitForQueueDrain', 'ServerWideOffline', 'Verify')
    $script:ExitOrder = @('Precheck', 'ServerWideOnline', 'ResumeClusterNode', 'EnableDatabaseActivation', 'RestoreAutoActivation',
        'ActivateHubTransport', 'RestartTransport', 'Verify')
}

Describe 'Get-MaintenanceStep sequencing' {
    It 'returns the Enter steps in the documented order' {
        (Get-MaintenanceStep -Mode Enter -Context (Get-TestContext)).Name | Should -Be $script:EnterOrder
    }
    It 'returns the Exit steps in the documented order' {
        (Get-MaintenanceStep -Mode Exit -Context (Get-TestContext -Mode Exit)).Name | Should -Be $script:ExitOrder
    }
    It 'returns only read-only steps for Status' {
        $steps = Get-MaintenanceStep -Mode Status -Context (Get-TestContext -Mode Status)
        $steps.Name | Should -Be @('Precheck', 'Verify')
        $steps.Kind | Should -Not -Contain 'Change'
    }
    It 'marks the redirect step as skipped when no target is given' {
        $steps = Get-MaintenanceStep -Mode Enter -Context (Get-TestContext -RedirectTarget $null)
        ($steps | Where-Object Name -EQ 'RedirectMessages').SkipReason | Should -Match 'RedirectTarget'
    }
    It 'drains HubTransport before ServerWideOffline and restores HubTransport last on exit' {
        $enter = (Get-MaintenanceStep -Mode Enter -Context (Get-TestContext)).Name
        [array]::IndexOf($enter, 'DrainHubTransport') | Should -BeLessThan ([array]::IndexOf($enter, 'ServerWideOffline'))
        [array]::IndexOf($enter, 'WaitForDatabaseMoves') | Should -BeLessThan ([array]::IndexOf($enter, 'ServerWideOffline'))
        $exit = (Get-MaintenanceStep -Mode Exit -Context (Get-TestContext -Mode Exit)).Name
        [array]::IndexOf($exit, 'ServerWideOnline') | Should -BeLessThan ([array]::IndexOf($exit, 'ActivateHubTransport'))
    }
}

Describe 'Invoke-MaintenanceStep' {
    BeforeEach {
        $script:Calls = New-Object System.Collections.Generic.List[string]
        Mock Get-ExchangeServer { [pscustomobject]@{ Name = $Identity } }
        Mock Get-MailboxServer { [pscustomobject]@{ DatabaseAvailabilityGroup = 'DAG01'; DatabaseCopyAutoActivationPolicy = 'Unrestricted'; DatabaseCopyActivationDisabledAndMoveNow = $false } }
        Mock Get-Command { [pscustomobject]@{ Name = 'stub' } } -ParameterFilter { $Name -in 'Suspend-ClusterNode', 'Get-ClusterNode' }
        Mock Set-ServerComponentState { $script:Calls.Add("Set-ServerComponentState:$Component=$State") }
        Mock Set-MailboxServer {
            if ($null -ne $DatabaseCopyActivationDisabledAndMoveNow) { $script:Calls.Add("Set-MailboxServer:MoveNow=$DatabaseCopyActivationDisabledAndMoveNow") }
            if ($null -ne $DatabaseCopyAutoActivationPolicy) { $script:Calls.Add("Set-MailboxServer:Policy=$DatabaseCopyAutoActivationPolicy") }
        }
        Mock Redirect-Message { $script:Calls.Add("Redirect-Message:$Target") }
        Mock Suspend-ClusterNode { $script:Calls.Add('Suspend-ClusterNode') }
        Mock Resume-ClusterNode { $script:Calls.Add('Resume-ClusterNode') }
        Mock Invoke-ServiceRestart { $script:Calls.Add('Invoke-ServiceRestart'); 'restarted' }
        Mock Get-MailboxDatabaseCopyStatus { @() }
        Mock Get-Queue { @([pscustomobject]@{ Identity = 'EX02\Submission'; DeliveryType = 'Undefined'; MessageCount = 0 }) }
        Mock Get-ServerComponentState { @([pscustomobject]@{ Component = 'ServerWideOffline'; State = 'Inactive' }) }
        Mock Get-ClusterNode { [pscustomobject]@{ State = 'Paused' } }
        Mock Start-Sleep {}
    }

    It 'changes nothing under -WhatIf and reports each step in order' {
        $context = Get-TestContext
        $results = @(Invoke-MaintenanceStep -Step (Get-MaintenanceStep -Mode Enter -Context $context) -Context $context -Apply -WhatIf)
        $results.Step | Should -Be $script:EnterOrder
        $results[0].Outcome | Should -Be 'Completed'
        ($results | Where-Object Kind -EQ 'Change').Outcome | Sort-Object -Unique | Should -Be 'WhatIf'
        ($results | Where-Object Kind -EQ 'Wait').Outcome | Sort-Object -Unique | Should -Be 'WhatIf'
        $results[-1].Step | Should -Be 'Verify'
        $results[-1].Outcome | Should -Be 'Completed'
        $script:Calls.Count | Should -Be 0
        Should -Invoke Set-ServerComponentState -Times 0
        Should -Invoke Set-MailboxServer -Times 0
        Should -Invoke Suspend-ClusterNode -Times 0
    }

    It 'runs the Enter state changes in order' {
        $context = Get-TestContext
        $results = @(Invoke-MaintenanceStep -Step (Get-MaintenanceStep -Mode Enter -Context $context) -Context $context -Apply -Confirm:$false)
        ($results | Where-Object Outcome -EQ 'Failed') | Should -BeNullOrEmpty
        $script:Calls | Should -Be @(
            'Set-ServerComponentState:HubTransport=Draining',
            'Invoke-ServiceRestart',
            'Redirect-Message:ex01.corp.example.com',
            'Suspend-ClusterNode',
            'Set-MailboxServer:MoveNow=True',
            'Set-MailboxServer:Policy=Blocked',
            'Set-ServerComponentState:ServerWideOffline=Inactive'
        )
        $results[-1].Output.ClusterNodeState | Should -Be 'Paused'
    }

    It 'runs the Exit state changes in order and restores the requested policy' {
        $context = Get-TestContext -Mode Exit
        $context.AutoActivationPolicy = 'IntrasiteOnly'
        $null = Invoke-MaintenanceStep -Step (Get-MaintenanceStep -Mode Exit -Context $context) -Context $context -Apply -Confirm:$false
        $script:Calls | Should -Be @(
            'Set-ServerComponentState:ServerWideOffline=Active',
            'Resume-ClusterNode',
            'Set-MailboxServer:MoveNow=False',
            'Set-MailboxServer:Policy=IntrasiteOnly',
            'Set-ServerComponentState:HubTransport=Active',
            'Invoke-ServiceRestart'
        )
    }

    It 'skips DAG-only steps on a server that is not a DAG member' {
        Mock Get-MailboxServer { [pscustomobject]@{ DatabaseAvailabilityGroup = $null; DatabaseCopyAutoActivationPolicy = 'Unrestricted'; DatabaseCopyActivationDisabledAndMoveNow = $false } }
        $context = Get-TestContext
        $results = @(Invoke-MaintenanceStep -Step (Get-MaintenanceStep -Mode Enter -Context $context) -Context $context -Apply -Confirm:$false)
        ($results | Where-Object Step -EQ 'SuspendClusterNode').Outcome | Should -Be 'Skipped'
        $script:Calls | Should -Not -Contain 'Suspend-ClusterNode'
        $script:Calls | Should -Contain 'Set-ServerComponentState:ServerWideOffline=Inactive'
    }

    It 'stops before ServerWideOffline when active databases do not move' {
        Mock Get-MailboxDatabaseCopyStatus { @([pscustomobject]@{ Name = 'DB01\EX02'; Status = 'Mounted' }) }
        $context = Get-TestContext
        $context.DatabaseMoveTimeoutSeconds = 0
        $results = @(Invoke-MaintenanceStep -Step (Get-MaintenanceStep -Mode Enter -Context $context) -Context $context -Apply -Confirm:$false 2>$null)
        ($results | Where-Object Step -EQ 'WaitForDatabaseMoves').Outcome | Should -Be 'Failed'
        ($results | Where-Object Step -EQ 'WaitForDatabaseMoves').Detail | Should -Match 'DB01'
        ($results | Where-Object Step -EQ 'ServerWideOffline').Outcome | Should -Be 'NotRun'
        $script:Calls | Should -Not -Contain 'Set-ServerComponentState:ServerWideOffline=Inactive'
    }

    It 'fails the precheck when the redirect target is the same server' {
        $context = Get-TestContext -RedirectTarget 'ex02.corp.example.com'
        $results = @(Invoke-MaintenanceStep -Step (Get-MaintenanceStep -Mode Enter -Context $context) -Context $context -Apply -Confirm:$false 2>$null)
        $results[0].Outcome | Should -Be 'Failed'
        ($results | Select-Object -Skip 1).Outcome | Sort-Object -Unique | Should -Be 'NotRun'
        $script:Calls.Count | Should -Be 0
    }
}

Describe 'Get-QueuedMessageCount' {
    It 'ignores Poison and Shadow Redundancy queues' {
        Mock Get-Queue {
            @(
                [pscustomobject]@{ Identity = 'EX02\Submission'; DeliveryType = 'Undefined'; MessageCount = 2 },
                [pscustomobject]@{ Identity = 'EX02\Poison'; DeliveryType = 'Undefined'; MessageCount = 7 },
                [pscustomobject]@{ Identity = 'EX02\Shadow\4'; DeliveryType = 'ShadowRedundancy'; MessageCount = 9 },
                [pscustomobject]@{ Identity = 'EX02\12'; DeliveryType = 'SmtpRelayToMailboxDeliveryGroup'; MessageCount = 3 }
            )
        }
        Get-QueuedMessageCount -Server 'EX02' | Should -Be 5
    }
}

Describe 'Test-IsLocalComputer' {
    It 'recognizes localhost and rejects other names' {
        $localName = 'localhost'
        $remoteName = 'ex99.corp.example.com'
        Test-IsLocalComputer -ComputerName $localName | Should -BeTrue
        Test-IsLocalComputer -ComputerName $remoteName | Should -BeFalse
    }
}
Describe 'Preview and activation policy persistence' {
    BeforeEach {
        $script:Calls = New-Object System.Collections.Generic.List[string]
        $script:Policy = 'IntrasiteOnly'
        Mock Get-ExchangeServer { [pscustomobject]@{ Name = $Identity } }
        Mock Get-MailboxServer { [pscustomobject]@{ DatabaseAvailabilityGroup = 'DAG01'; DatabaseCopyAutoActivationPolicy = $script:Policy; DatabaseCopyActivationDisabledAndMoveNow = $false } }
        Mock Get-Command { [pscustomobject]@{ Name = 'stub' } } -ParameterFilter { $Name -in 'Suspend-ClusterNode', 'Get-ClusterNode' }
        Mock Set-ServerComponentState { $script:Calls.Add("Set-ServerComponentState:$Component=$State") }
        Mock Set-MailboxServer {
            if ($null -ne $DatabaseCopyAutoActivationPolicy) { $script:Calls.Add("Set-MailboxServer:Policy=$DatabaseCopyAutoActivationPolicy"); $script:Policy = $DatabaseCopyAutoActivationPolicy }
        }
        Mock Redirect-Message {}
        Mock Suspend-ClusterNode {}
        Mock Resume-ClusterNode {}
        Mock Invoke-ServiceRestart { 'restarted' }
        Mock Get-MailboxDatabaseCopyStatus { @() }
        Mock Get-Queue { @() }
        Mock Get-ServerComponentState { @() }
        Mock Get-ClusterNode { [pscustomobject]@{ State = 'Up' } }
        Mock Start-Sleep {}
        $script:State = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    }

    It 'previews without -Apply: checks run, nothing changes' {
        $context = Get-TestContext
        $context.StatePath = $script:State
        $results = @(Invoke-MaintenanceStep -Step (Get-MaintenanceStep -Mode Enter -Context $context) -Context $context)
        ($results | Where-Object Kind -In 'Change', 'Wait').Outcome | Sort-Object -Unique | Should -Be 'Planned'
        ($results | Where-Object Kind -EQ 'Check').Outcome | Sort-Object -Unique | Should -Be 'Completed'
        $script:Calls.Count | Should -Be 0
        Test-Path $script:State | Should -BeFalse
    }

    It 'restores the policy recorded on Enter, not Unrestricted' {
        $enter = Get-TestContext
        $enter.StatePath = $script:State
        $null = Invoke-MaintenanceStep -Step (Get-MaintenanceStep -Mode Enter -Context $enter) -Context $enter -Apply -Confirm:$false
        $script:Policy | Should -Be 'Blocked'
        $file = Get-MaintenanceStateFile -StatePath $script:State -Server 'EX02'
        (Get-Content $file -Raw | ConvertFrom-Json).AutoActivationPolicy | Should -Be 'IntrasiteOnly'

        $script:Calls.Clear()
        $exit = Get-TestContext -Mode Exit
        $exit.StatePath = $script:State
        $results = @(Invoke-MaintenanceStep -Step (Get-MaintenanceStep -Mode Exit -Context $exit) -Context $exit -Apply -Confirm:$false)
        ($results | Where-Object Outcome -EQ 'Failed') | Should -BeNullOrEmpty
        $script:Calls | Should -Contain 'Set-MailboxServer:Policy=IntrasiteOnly'
        $script:Calls | Should -Not -Contain 'Set-MailboxServer:Policy=Unrestricted'
        Test-Path $file | Should -BeFalse
    }

    It 'keeps the original saved value when Enter is re-run while already Blocked' {
        $null = Save-MaintenanceState -StatePath $script:State -Server 'EX02' -AutoActivationPolicy 'IntrasiteOnly'
        $null = Save-MaintenanceState -StatePath $script:State -Server 'EX02' -AutoActivationPolicy 'Blocked'
        $file = Get-MaintenanceStateFile -StatePath $script:State -Server 'ex02.corp.example.com'
        (Get-Content $file -Raw | ConvertFrom-Json).AutoActivationPolicy | Should -Be 'IntrasiteOnly'
    }

    It 'refuses to exit when the policy is Blocked and no value was saved or given' {
        $script:Policy = 'Blocked'
        $exit = Get-TestContext -Mode Exit
        $exit.StatePath = $script:State
        $results = @(Invoke-MaintenanceStep -Step (Get-MaintenanceStep -Mode Exit -Context $exit) -Context $exit -Apply -Confirm:$false 2>$null)
        $results[0].Outcome | Should -Be 'Failed'
        $results[0].Detail | Should -Match 'AutoActivationPolicy'
        $script:Calls.Count | Should -Be 0
    }

    It 'uses an explicit -AutoActivationPolicy over the saved value' {
        $null = Save-MaintenanceState -StatePath $script:State -Server 'EX02' -AutoActivationPolicy 'IntrasiteOnly'
        $exit = Get-TestContext -Mode Exit
        $exit.StatePath = $script:State
        $exit.AutoActivationPolicy = 'Unrestricted'
        $null = Invoke-MaintenanceStep -Step (Get-MaintenanceStep -Mode Exit -Context $exit) -Context $exit -Apply -Confirm:$false
        $script:Calls | Should -Contain 'Set-MailboxServer:Policy=Unrestricted'
    }
}
