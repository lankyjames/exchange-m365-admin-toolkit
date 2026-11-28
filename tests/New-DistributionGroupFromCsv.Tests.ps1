BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Add-CommandStub -Name Get-DistributionGroup -Parameter Identity
    Add-CommandStub -Name Get-DistributionGroupMember -Parameter Identity, ResultSize
    Add-CommandStub -Name New-DistributionGroup -Parameter Name, PrimarySmtpAddress, Type, ManagedBy, IgnoreNamingPolicy, Alias, Description
    Add-CommandStub -Name Add-DistributionGroupMember -Parameter Identity, Member
    . (Get-ScriptFunctionBlock -Path (Join-Path $PSScriptRoot '..\scripts\exchange-online\New-DistributionGroupFromCsv.ps1'))
}

Describe 'Split-AddressList' {
    It 'accepts semicolons, commas and whitespace and removes duplicates' {
        Split-AddressList -Value 'a@contoso.com; b@contoso.com,c@contoso.com  d@contoso.com A@contoso.com' |
            Should -Be @('a@contoso.com', 'b@contoso.com', 'c@contoso.com', 'd@contoso.com')
        Split-AddressList -Value '' | Should -BeNullOrEmpty
    }
}

Describe 'Read-GroupDefinition' {
    It 'applies the default owner and flags invalid rows' {
        $path = Join-Path $TestDrive 'groups.csv'
        @(
            'Name,PrimarySmtpAddress,Description,ManagedBy,Members'
            'Sales Team,sales@contoso.com,All sales,,a@contoso.com;b@contoso.com'
            'No Address,not-an-address,,,'
            'Ops,ops@contoso.com,,lead@contoso.com,'
        ) | Set-Content $path
        $defs = @(Read-GroupDefinition -Path $path -Owner 'it-admin@contoso.com')
        $defs[0].ManagedBy | Should -Be @('it-admin@contoso.com')
        $defs[0].Members.Count | Should -Be 2
        $defs[1].Problem | Should -Match 'not valid'
        $defs[2].ManagedBy | Should -Be @('lead@contoso.com')
    }
    It 'requires an owner' {
        $path = Join-Path $TestDrive 'noowner.csv'
        "Name,PrimarySmtpAddress`nOps,ops@contoso.com" | Set-Content $path
        (Read-GroupDefinition -Path $path).Problem | Should -Match 'No owner'
    }
}

Describe 'Invoke-GroupProvisioning' {
    BeforeEach {
        $script:Def = [pscustomobject]@{ Line = 2; Name = 'Sales'; PrimarySmtpAddress = 'sales@contoso.com'; Alias = ''; Description = 'x'
            ManagedBy = @('it-admin@contoso.com'); Members = @('a@contoso.com', 'b@contoso.com'); Problem = $null }
        Mock Get-DistributionGroup { $null }
        Mock Get-DistributionGroupMember { @() }
        Mock New-DistributionGroup { [pscustomobject]@{ Name = $Name } }
        Mock Add-DistributionGroupMember {}
    }
    It 'creates the group once and adds each member once' {
        $r = Invoke-GroupProvisioning -Definition $script:Def -Apply -Confirm:$false
        $r.GroupOutcome | Should -Be 'Created'
        $r.MembersAdded | Should -Be 2
        Should -Invoke New-DistributionGroup -Times 1 -ParameterFilter { $ManagedBy -contains 'it-admin@contoso.com' -and $Type -eq 'Distribution' }
        Should -Invoke Add-DistributionGroupMember -Times 2
    }
    It 'adds only missing members to an existing group' {
        Mock Get-DistributionGroup { [pscustomobject]@{ Name = 'Sales' } }
        Mock Get-DistributionGroupMember { @([pscustomobject]@{ PrimarySmtpAddress = 'a@contoso.com' }) }
        $r = Invoke-GroupProvisioning -Definition $script:Def -Apply -Confirm:$false
        $r.GroupOutcome | Should -Be 'Exists'
        $r.MembersExisting | Should -Be 1
        $r.MembersAdded | Should -Be 1
        Should -Invoke New-DistributionGroup -Times 0
    }
    It 'changes nothing without -Apply' {
        $r = Invoke-GroupProvisioning -Definition $script:Def
        $r.GroupOutcome | Should -Be 'Planned'
        Should -Invoke New-DistributionGroup -Times 0
        Should -Invoke Add-DistributionGroupMember -Times 0
    }
    It 'reports invalid rows without calling Exchange' {
        $script:Def.Problem = 'Name is empty'
        (Invoke-GroupProvisioning -Definition $script:Def -Apply).GroupOutcome | Should -Be 'Invalid'
        Should -Invoke Get-DistributionGroup -Times 0
    }
}
