BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Add-CommandStub -Name Set-ADUser -Parameter Identity, Replace
    . (Get-ScriptFunctionBlock -Path (Join-Path $PSScriptRoot '..\scripts\entra\Set-ADProxyAddress.ps1'))
    $script:Current = @('SMTP:alex@contoso.com', 'smtp:alex.example@contoso.com', 'X500:/o=Example/ou=Admin/cn=Recipients/cn=alex', 'SIP:alex@contoso.com')
}

Describe 'Get-UpdatedProxyAddress' {
    It 'merges: new primary first, old primary kept as secondary, non-SMTP entries kept' {
        $after = Get-UpdatedProxyAddress -Current $script:Current -Primary 'alex@fabrikam.com' -Secondary 'alex@contoso.com'
        $after[0] | Should -BeExactly 'SMTP:alex@fabrikam.com'
        @($after | Where-Object { $_ -cmatch '^SMTP:' }).Count | Should -Be 1
        $after | Should -Contain 'smtp:alex@contoso.com'
        $after | Should -Contain 'smtp:alex.example@contoso.com'
        $after | Should -Contain 'X500:/o=Example/ou=Admin/cn=Recipients/cn=alex'
        $after | Should -Contain 'SIP:alex@contoso.com'
        @($after | Where-Object { $_ -ieq 'smtp:alex@contoso.com' }).Count | Should -Be 1
    }
    It 'replaces SMTP entries but keeps X500 with -ReplaceSmtp' {
        $after = Get-UpdatedProxyAddress -Current $script:Current -Primary 'alex@fabrikam.com' -Secondary 'alex@contoso.com' -ReplaceSmtp
        $after | Should -Not -Contain 'smtp:alex.example@contoso.com'
        $after | Should -Contain 'X500:/o=Example/ou=Admin/cn=Recipients/cn=alex'
        @($after | Where-Object { $_ -match '^smtp:' }).Count | Should -Be 2
    }
    It 'works for a user without addresses' {
        Get-UpdatedProxyAddress -Current @() -Primary 'sam@fabrikam.com' | Should -Be @('SMTP:sam@fabrikam.com')
    }
}

Describe 'Set-UserProxyAddress' {
    BeforeEach {
        Mock Set-ADUser {}
        $script:User = [pscustomobject]@{ SamAccountName = 'alex'; DistinguishedName = 'CN=Alex,DC=corp,DC=example,DC=com'; proxyAddresses = $script:Current; mail = 'alex@contoso.com' }
    }
    It 'reports before and after without -Apply' {
        $r = Set-UserProxyAddress -User $script:User -PrimaryDomain 'fabrikam.com' -SecondaryDomain 'contoso.com'
        $r.Outcome | Should -Be 'Planned'
        $r.Before | Should -Match '^SMTP:alex@contoso.com'
        $r.After | Should -Match '^SMTP:alex@fabrikam.com'
        Should -Invoke Set-ADUser -Times 0
    }
    It 'updates proxyAddresses and mail with -Apply' {
        $r = Set-UserProxyAddress -User $script:User -PrimaryDomain 'fabrikam.com' -UpdateMailAttribute -Apply -Confirm:$false
        $r.Outcome | Should -Be 'Updated'
        $r.MailAfter | Should -Be 'alex@fabrikam.com'
        Should -Invoke Set-ADUser -Times 1 -ParameterFilter { $Replace.mail -eq 'alex@fabrikam.com' -and $Replace.proxyAddresses[0] -ceq 'SMTP:alex@fabrikam.com' }
    }
    It 'reports NoChange when the addresses already match' {
        $user = [pscustomobject]@{ SamAccountName = 'alex'; DistinguishedName = 'CN=Alex'; proxyAddresses = @('SMTP:alex@fabrikam.com'); mail = 'alex@fabrikam.com' }
        (Set-UserProxyAddress -User $user -PrimaryDomain 'fabrikam.com' -Apply -Confirm:$false).Outcome | Should -Be 'NoChange'
        Should -Invoke Set-ADUser -Times 0
    }
}
