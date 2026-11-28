BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Add-CommandStub -Name Get-DistributionGroup -Parameter Identity
    Add-CommandStub -Name Set-DistributionGroup -Parameter Identity, PrimarySmtpAddress, EmailAddresses
    Add-CommandStub -Name Get-UnifiedGroup -Parameter Identity
    Add-CommandStub -Name Set-UnifiedGroup -Parameter Identity, PrimarySmtpAddress, EmailAddresses
    . (Get-ScriptFunctionBlock -Path (Join-Path $PSScriptRoot '..\scripts\exchange-online\Add-GroupSmtpAddress.ps1'))
    $script:Addresses = @('SMTP:sales@contoso.com', 'smtp:sales@contoso.mail.example.com', 'X500:/o=Example/cn=sales')
}

Describe 'Get-GroupAddressChange' {
    It 'detects an existing primary address regardless of case' {
        Get-GroupAddressChange -EmailAddresses $script:Addresses -NewAddress 'SALES@contoso.com' -MakePrimary | Should -Be 'AlreadyPrimary'
    }
    It 'detects an existing secondary address and promotes it only when asked' {
        Get-GroupAddressChange -EmailAddresses $script:Addresses -NewAddress 'sales@contoso.mail.example.com' | Should -Be 'AlreadyPresent'
        Get-GroupAddressChange -EmailAddresses $script:Addresses -NewAddress 'sales@contoso.mail.example.com' -MakePrimary | Should -Be 'Promote'
    }
    It 'adds new addresses as secondary by default' {
        Get-GroupAddressChange -EmailAddresses $script:Addresses -NewAddress 'sales@fabrikam.com' | Should -Be 'AddSecondary'
        Get-GroupAddressChange -EmailAddresses $script:Addresses -NewAddress 'sales@fabrikam.com' -MakePrimary | Should -Be 'AddPrimary'
    }
}

Describe 'Get-NewGroupAddress' {
    It 'keeps the local part and changes the domain' {
        Get-NewGroupAddress -CurrentPrimary 'Sales.Team@contoso.com' -Domain 'fabrikam.com' | Should -Be 'sales.team@fabrikam.com'
        Get-NewGroupAddress -CurrentPrimary '' -Alias 'ops' -Domain 'fabrikam.com' | Should -Be 'ops@fabrikam.com'
    }
}

Describe 'Set-GroupAddress' {
    BeforeEach {
        Mock Get-DistributionGroup { [pscustomobject]@{ Identity = 'Sales'; PrimarySmtpAddress = 'sales@contoso.com'; Alias = 'sales'; EmailAddresses = $script:Addresses } }
        Mock Set-DistributionGroup {}
    }
    It 'adds a secondary address with the Add hashtable, never a second SMTP: entry' {
        $r = Set-GroupAddress -Identity 'Sales' -Domain 'fabrikam.com' -RecipientType DistributionGroup -Apply -Confirm:$false
        $r.Outcome | Should -Be 'Updated'
        Should -Invoke Set-DistributionGroup -Times 1 -ParameterFilter { $EmailAddresses.Add -eq 'smtp:sales@fabrikam.com' -and -not $PrimarySmtpAddress }
    }
    It 'uses PrimarySmtpAddress to change the primary so the old one is kept' {
        $r = Set-GroupAddress -Identity 'Sales' -Domain 'fabrikam.com' -RecipientType DistributionGroup -MakePrimary -Apply -Confirm:$false
        $r.PrimaryBefore | Should -Be 'sales@contoso.com'
        $r.PrimaryAfter | Should -Be 'sales@fabrikam.com'
        Should -Invoke Set-DistributionGroup -Times 1 -ParameterFilter { $PrimarySmtpAddress -eq 'sales@fabrikam.com' }
    }
    It 'does nothing when the address already exists or without -Apply' {
        (Set-GroupAddress -Identity 'Sales' -NewAddress 'sales@contoso.mail.example.com' -RecipientType DistributionGroup -Apply).Outcome | Should -Be 'NoChange'
        (Set-GroupAddress -Identity 'Sales' -Domain 'fabrikam.com' -RecipientType DistributionGroup).Outcome | Should -Be 'Planned'
        Should -Invoke Set-DistributionGroup -Times 0
    }
    It 'uses the Microsoft 365 group cmdlets for UnifiedGroup' {
        Mock Get-UnifiedGroup { [pscustomobject]@{ Identity = 'Project'; PrimarySmtpAddress = 'project@contoso.com'; Alias = 'project'; EmailAddresses = @('SMTP:project@contoso.com') } }
        Mock Set-UnifiedGroup {}
        $r = Set-GroupAddress -Identity 'Project' -Domain 'fabrikam.com' -RecipientType UnifiedGroup -Apply -Confirm:$false
        $r.Outcome | Should -Be 'Updated'
        Should -Invoke Set-UnifiedGroup -Times 1
        Should -Invoke Set-DistributionGroup -Times 0
    }
}
