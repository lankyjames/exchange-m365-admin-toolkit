BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:ScriptPath = Join-Path $PSScriptRoot '..\scripts\exchange-onprem\Start-ExchangeService.ps1'
    Add-CommandStub -Name Start-Service -Parameter Name
    Add-CommandStub -Name Get-CimInstance -Parameter ClassName, Filter
    . (Get-ScriptFunctionBlock -Path $script:ScriptPath)

    function Get-FakeService {
        param($Name, $Status = 'Stopped', $StartType = 'Automatic', [string[]]$DependsOn = @())
        [pscustomobject]@{
            Name               = $Name
            DisplayName        = "Microsoft Exchange $Name"
            Status             = $Status
            StartType          = $StartType
            ServicesDependedOn = @($DependsOn | ForEach-Object { [pscustomobject]@{ Name = $_ } })
        }
    }
}

Describe 'Get-ServiceStartOrder' {
    It 'starts AD Topology first and respects dependencies' {
        $services = @(
            (Get-FakeService -Name 'MSExchangeTransport' -DependsOn 'MSExchangeADTopology'),
            (Get-FakeService -Name 'MSExchangeDelivery' -DependsOn 'MSExchangeADTopology', 'MSExchangeIS'),
            (Get-FakeService -Name 'MSExchangeIS' -DependsOn 'MSExchangeADTopology', 'RpcSs'),
            (Get-FakeService -Name 'MSExchangeADTopology' -DependsOn 'NetTcpPortSharing'),
            (Get-FakeService -Name 'MSExchangeAntispamUpdate')
        )
        $order = (Get-ServiceStartOrder -Service $services).Name
        $order[0] | Should -Be 'MSExchangeADTopology'
        [array]::IndexOf($order, 'MSExchangeIS') | Should -BeLessThan ([array]::IndexOf($order, 'MSExchangeDelivery'))
        $order.Count | Should -Be 5
    }

    It 'orders independent services by priority, then alphabetically' {
        $services = @((Get-FakeService -Name 'MSExchangeZeta'), (Get-FakeService -Name 'MSExchangeAlpha'), (Get-FakeService -Name 'MSExchangeIS'))
        (Get-ServiceStartOrder -Service $services).Name | Should -Be @('MSExchangeIS', 'MSExchangeAlpha', 'MSExchangeZeta')
    }

    It 'still returns every service when there is a dependency cycle' {
        $services = @((Get-FakeService -Name 'A' -DependsOn 'B'), (Get-FakeService -Name 'B' -DependsOn 'A'))
        $order = @(Get-ServiceStartOrder -Service $services 3>$null)
        $order.Count | Should -Be 2
    }
}

Describe 'Invoke-ExchangeServiceStart' {
    BeforeEach {
        $script:Started = New-Object System.Collections.Generic.List[string]
        Mock Start-Service { $script:Started.Add($Name) }
        Mock Get-CimInstance { [pscustomobject]@{ ExitCode = 1068 } }
    }

    It 'starts stopped automatic services in dependency order and skips the rest' {
        $services = @(
            (Get-FakeService -Name 'MSExchangeTransport' -DependsOn 'MSExchangeADTopology'),
            (Get-FakeService -Name 'MSExchangeADTopology'),
            (Get-FakeService -Name 'MSExchangeServiceHost' -Status 'Running'),
            (Get-FakeService -Name 'MSExchangePop3' -StartType 'Manual'),
            (Get-FakeService -Name 'MSExchangeImap4' -StartType 'Disabled')
        )
        $results = @(Invoke-ExchangeServiceStart -Service $services -Apply -Confirm:$false)
        $script:Started | Should -Be @('MSExchangeADTopology', 'MSExchangeTransport')
        ($results | Where-Object Name -EQ 'MSExchangeServiceHost').Outcome | Should -Be 'AlreadyRunning'
        ($results | Where-Object Name -EQ 'MSExchangePop3').Outcome | Should -Be 'SkippedManual'
        ($results | Where-Object Name -EQ 'MSExchangeImap4').Outcome | Should -Be 'SkippedDisabled'
    }

    It 'starts Manual services with -IncludeManual' {
        $null = Invoke-ExchangeServiceStart -Service @((Get-FakeService -Name 'MSExchangePop3' -StartType 'Manual')) -IncludeManual -Apply -Confirm:$false
        $script:Started | Should -Contain 'MSExchangePop3'
    }

    It 'captures the error, exit code and hint, and skips dependants of a failed service' {
        Mock Start-Service {
            $inner = [System.ComponentModel.Win32Exception]::new(1068, 'The dependency service or group failed to start')
            throw [System.InvalidOperationException]::new("Service 'MSExchangeADTopology' cannot be started", $inner)
        } -ParameterFilter { $Name -eq 'MSExchangeADTopology' }
        $services = @(
            (Get-FakeService -Name 'MSExchangeADTopology'),
            (Get-FakeService -Name 'MSExchangeTransport' -DependsOn 'MSExchangeADTopology'),
            (Get-FakeService -Name 'MSExchangeAntispamUpdate')
        )
        $results = @(Invoke-ExchangeServiceStart -Service $services -Apply -Confirm:$false 3>$null)
        $topology = $results | Where-Object Name -EQ 'MSExchangeADTopology'
        $topology.Outcome | Should -Be 'Failed'
        $topology.Message | Should -Match 'cannot be started'
        $topology.InnerMessage | Should -Match 'dependency service'
        $topology.ExitCode | Should -Be 1068
        $topology.Hint | Should -Match 'dependency'
        ($results | Where-Object Name -EQ 'MSExchangeTransport').Outcome | Should -Be 'SkippedDependencyFailed'
        ($results | Where-Object Name -EQ 'MSExchangeAntispamUpdate').Outcome | Should -Be 'Started'
    }

    It 'falls back to exit code 5 when access is denied and no exit code is available' {
        Mock Get-CimInstance { throw 'WMI unavailable' }
        Mock Start-Service {
            $inner = [System.InvalidOperationException]::new("Cannot open MSExchangeTransport service on computer '.'.")
            throw [System.InvalidOperationException]::new('Service cannot be started', $inner)
        }
        $result = @(Invoke-ExchangeServiceStart -Service @((Get-FakeService -Name 'MSExchangeTransport')) -Apply -Confirm:$false 3>$null)[0]
        $result.ExitCode | Should -Be 5
        $result.Hint | Should -Match 'elevated'
    }

    It 'does not start anything under -WhatIf' {
        $results = @(Invoke-ExchangeServiceStart -Service @((Get-FakeService -Name 'MSExchangeADTopology')) -Apply -WhatIf)
        $results[0].Outcome | Should -Be 'WhatIf'
        Should -Invoke Start-Service -Times 0
    }
}

Describe 'Invoke-ExchangeServiceStart preview' {
    It 'lists planned starts in order and starts nothing without -Apply' {
        $script:Started = New-Object System.Collections.Generic.List[string]
        Mock Start-Service { $script:Started.Add($Name) }
        $services = @(
            (Get-FakeService -Name 'MSExchangeTransport' -DependsOn 'MSExchangeADTopology'),
            (Get-FakeService -Name 'MSExchangeADTopology'),
            (Get-FakeService -Name 'MSExchangeImap4' -StartType 'Disabled')
        )
        $results = @(Invoke-ExchangeServiceStart -Service $services)
        ($results | Where-Object Outcome -EQ 'Planned').Name | Should -Be @('MSExchangeADTopology', 'MSExchangeTransport')
        ($results | Where-Object Name -EQ 'MSExchangeImap4').Outcome | Should -Be 'SkippedDisabled'
        Should -Invoke Start-Service -Times 0
    }
}

Describe 'Get-ServiceFailureHint' {
    It 'returns hints for known codes and nothing for unknown ones' {
        Get-ServiceFailureHint -ExitCode 1058 | Should -Match 'disabled'
        Get-ServiceFailureHint -ExitCode 42 | Should -BeNullOrEmpty
        Get-ServiceFailureHint -ExitCode $null | Should -BeNullOrEmpty
    }
}
