BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Add-CommandStub -Name Set-DistributionGroup -Parameter Identity, RequireSenderAuthenticationEnabled
    . (Get-ScriptFunctionBlock -Path (Join-Path $PSScriptRoot '..\scripts\exchange-online\Set-DistributionGroupExternalSender.ps1'))
    $script:Groups = @(
        [pscustomobject]@{ Identity = 'A'; PrimarySmtpAddress = 'a@contoso.com'; DisplayName = 'A'; RequireSenderAuthenticationEnabled = $true },
        [pscustomobject]@{ Identity = 'B'; PrimarySmtpAddress = 'b@contoso.com'; DisplayName = 'B'; RequireSenderAuthenticationEnabled = $false }
    )
}

Describe 'Set-GroupSenderAuthentication' {
    BeforeEach { Mock Set-DistributionGroup {} }
    It 'reports planned changes only without -Apply' {
        $r = @(Set-GroupSenderAuthentication -Group $script:Groups -RequireSenderAuthentication $false)
        $r.Outcome | Should -Be @('Planned', 'NoChange')
        Should -Invoke Set-DistributionGroup -Times 0
    }
    It 'changes only groups that differ and logs before and after' {
        $r = @(Set-GroupSenderAuthentication -Group $script:Groups -RequireSenderAuthentication $false -Apply -Confirm:$false)
        $r[0].Outcome | Should -Be 'Updated'
        $r[0].Before | Should -BeTrue
        $r[0].After | Should -BeFalse
        Should -Invoke Set-DistributionGroup -Times 1 -ParameterFilter { $Identity -eq 'A' -and $RequireSenderAuthenticationEnabled -eq $false }
    }
    It 'supports blocking external senders' {
        $r = @(Set-GroupSenderAuthentication -Group $script:Groups -RequireSenderAuthentication $true -Apply -Confirm:$false)
        ($r | Where-Object Group -EQ 'b@contoso.com').Outcome | Should -Be 'Updated'
    }
}

Describe 'Set-DistributionGroupExternalSender.ps1 end to end (stubbed Exchange)' {
    BeforeAll {
        Add-CommandStub -Name Get-DistributionGroup -Parameter Identity, ResultSize, Filter
        $script:ScriptPath = Copy-ScriptForTest -Path (Join-Path $PSScriptRoot '..\scripts\exchange-online\Set-DistributionGroupExternalSender.ps1') -Destination $TestDrive
    }
    It 'handles a tenant with no distribution groups' {
        Mock Get-DistributionGroup { }
        Mock Set-DistributionGroup {}
        @(& $script:ScriptPath -AllGroups -Mode Allow).Count | Should -Be 0
    }
    It 'previews by default and writes the log' {
        Mock Get-DistributionGroup {
            [pscustomobject]@{ Identity = 'A'; PrimarySmtpAddress = 'a@contoso.com'; DisplayName = 'A'; RequireSenderAuthenticationEnabled = $true }
            [pscustomobject]@{ Identity = 'B'; PrimarySmtpAddress = 'b@contoso.com'; DisplayName = 'B'; RequireSenderAuthenticationEnabled = $false }
        }
        Mock Set-DistributionGroup {}
        $log = Join-Path $TestDrive 'ext.csv'
        $r = @(& $script:ScriptPath -AllGroups -Mode Allow -LogPath $log)
        $r.Outcome | Should -Be @('Planned', 'NoChange')
        @(Import-Csv $log).Count | Should -Be 2
        Should -Invoke Set-DistributionGroup -Times 0
    }
    It 'requires -Mode with no default and an explicit scope in every parameter set' {
        $command = Get-Command -Name $script:ScriptPath
        $mode = $command.Parameters['Mode']
        @($mode.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and -not $_.Mandatory }).Count | Should -Be 0
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$null, [ref]$null)
        ($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Mode' }).DefaultValue | Should -BeNullOrEmpty
        foreach ($set in $command.ParameterSets) {
            $scope = @($set.Parameters | Where-Object { $_.Name -in 'Identity', 'Filter', 'AllGroups' -and $_.IsMandatory })
            $scope.Count | Should -Be 1 -Because "parameter set '$($set.Name)' must have an explicit, mandatory scope"
        }
    }
    It 'passes -Filter to Get-DistributionGroup and does not change groups without -Apply' {
        Mock Get-DistributionGroup {
            [pscustomobject]@{ Identity = 'A'; PrimarySmtpAddress = 'a@contoso.com'; DisplayName = 'A'; RequireSenderAuthenticationEnabled = $true }
        }
        Mock Set-DistributionGroup {}
        $r = @(& $script:ScriptPath -Filter "Name -like 'support-*'" -Mode Allow)
        $r[0].Outcome | Should -Be 'Planned'
        Should -Invoke Get-DistributionGroup -Times 1 -ParameterFilter { $Filter -eq "Name -like 'support-*'" }
        Should -Invoke Set-DistributionGroup -Times 0
    }
}
