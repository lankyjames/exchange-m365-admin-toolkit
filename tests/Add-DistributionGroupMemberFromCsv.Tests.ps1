BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Add-CommandStub -Name Get-DistributionGroupMember -Parameter Identity, ResultSize
    Add-CommandStub -Name Add-DistributionGroupMember -Parameter Identity, Member
    . (Get-ScriptFunctionBlock -Path (Join-Path $PSScriptRoot '..\scripts\exchange-online\Add-DistributionGroupMemberFromCsv.ps1'))
}

Describe 'ConvertTo-MemberAddress' {
    It 'appends the domain suffix to bare user names only' {
        ConvertTo-MemberAddress -Value ' alex.example ' -DomainSuffix 'contoso.com' | Should -Be 'alex.example@contoso.com'
        ConvertTo-MemberAddress -Value 'Sam@Fabrikam.com' -DomainSuffix 'contoso.com' | Should -Be 'sam@fabrikam.com'
        ConvertTo-MemberAddress -Value 'alex.example' | Should -Be 'alex.example'
        ConvertTo-MemberAddress -Value '  ' | Should -BeNullOrEmpty
    }
}

Describe 'Read-MemberCsv' {
    It 'reads a custom column and removes duplicates' {
        $path = Join-Path $TestDrive 'members.csv'
        "UserName`nalex.example`nALEX.EXAMPLE`n`nsam.sample" | Set-Content $path
        Read-MemberCsv -Path $path -Column 'UserName' -DomainSuffix 'contoso.com' | Should -Be @('alex.example@contoso.com', 'sam.sample@contoso.com')
    }
    It 'fails when the column is missing' {
        $path = Join-Path $TestDrive 'bad.csv'
        "Other`nx" | Set-Content $path
        { Read-MemberCsv -Path $path -Column 'Member' } | Should -Throw "*Column 'Member' not found*"
    }
}

Describe 'Add-GroupMemberSet' {
    BeforeEach {
        Mock Get-DistributionGroupMember { @([pscustomobject]@{ PrimarySmtpAddress = 'alex.example@contoso.com'; Name = 'Alex Example'; Alias = 'alex.example' }) }
        Mock Add-DistributionGroupMember {}
    }
    It 'only plans additions without -Apply' {
        $results = @(Add-GroupMemberSet -GroupIdentity 'team@contoso.com' -Member 'alex.example@contoso.com', 'sam.sample@contoso.com')
        $results.Outcome | Should -Be @('AlreadyMember', 'Planned')
        Should -Invoke Add-DistributionGroupMember -Times 0
    }
    It 'adds only missing members with -Apply and records failures' {
        Mock Add-DistributionGroupMember { throw "Couldn't find object" } -ParameterFilter { $Member -eq 'ghost@contoso.com' }
        $results = @(Add-GroupMemberSet -GroupIdentity 'team@contoso.com' -Member 'alex.example@contoso.com', 'sam.sample@contoso.com', 'ghost@contoso.com' -Apply -Confirm:$false)
        $results.Outcome | Should -Be @('AlreadyMember', 'Added', 'Failed')
        $results[2].Error | Should -Match "Couldn't find"
        Should -Invoke Add-DistributionGroupMember -Times 2
    }
    It 'honours -WhatIf even with -Apply' {
        $results = @(Add-GroupMemberSet -GroupIdentity 'team@contoso.com' -Member 'sam.sample@contoso.com' -Apply -WhatIf)
        $results[0].Outcome | Should -Be 'WhatIf'
        Should -Invoke Add-DistributionGroupMember -Times 0
    }
}
