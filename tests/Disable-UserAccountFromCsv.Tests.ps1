BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Add-CommandStub -Name Get-MgUser -Parameter UserId, Property
    Add-CommandStub -Name Update-MgUser -Parameter UserId, AccountEnabled
    Add-CommandStub -Name Revoke-MgUserSignInSession -Parameter UserId
    Add-CommandStub -Name Get-ADUser -Parameter Identity, Filter, Properties
    Add-CommandStub -Name Disable-ADAccount -Parameter Identity
    . (Get-ScriptFunctionBlock -Path (Join-Path $PSScriptRoot '..\scripts\entra\Disable-UserAccountFromCsv.ps1'))
}

Describe 'Read-IdentityCsv' {
    It 'reads unique identities from the chosen column' {
        $path = Join-Path $TestDrive 'u.csv'
        "SamAccountName`nalex`nALEX`n`nsam" | Set-Content $path
        Read-IdentityCsv -Path $path -Column 'SamAccountName' | Should -Be @('alex', 'sam')
    }
}

Describe 'Disable-DirectoryAccount (Entra)' {
    BeforeEach {
        Mock Get-MgUser { [pscustomobject]@{ Id = 'id-1'; UserPrincipalName = $UserId; AccountEnabled = $true } }
        Mock Update-MgUser {}
        Mock Revoke-MgUserSignInSession {}
    }
    It 'plans without -Apply' {
        (Disable-DirectoryAccount -Identity 'alex@contoso.com' -Directory Entra).Outcome | Should -Be 'Planned'
        Should -Invoke Update-MgUser -Times 0
    }
    It 'disables, revokes sessions and reports before and after' {
        $r = Disable-DirectoryAccount -Identity 'alex@contoso.com' -Directory Entra -RevokeSessions -Apply -Confirm:$false
        $r.Outcome | Should -Be 'Disabled'
        $r.EnabledBefore | Should -BeTrue
        $r.EnabledAfter | Should -BeFalse
        $r.SessionsRevoked | Should -BeTrue
        Should -Invoke Update-MgUser -Times 1 -ParameterFilter { $UserId -eq 'id-1' -and $AccountEnabled -eq $false }
    }
    It 'skips accounts that are already disabled' {
        Mock Get-MgUser { [pscustomobject]@{ Id = 'id-1'; UserPrincipalName = $UserId; AccountEnabled = $false } }
        (Disable-DirectoryAccount -Identity 'alex@contoso.com' -Directory Entra -Apply -Confirm:$false).Outcome | Should -Be 'AlreadyDisabled'
        Should -Invoke Update-MgUser -Times 0
    }
    It 'reports missing users as NotFound' {
        Mock Get-MgUser { throw "Resource 'ghost@contoso.com' does not exist" }
        (Disable-DirectoryAccount -Identity 'ghost@contoso.com' -Directory Entra -Apply).Outcome | Should -Be 'NotFound'
    }
}

Describe 'Disable-DirectoryAccount (Active Directory)' {
    BeforeEach {
        Mock Get-ADUser { [pscustomobject]@{ DistinguishedName = 'CN=Alex,OU=Users,DC=corp,DC=example,DC=com'; SamAccountName = 'alex'; Enabled = $true } }
        Mock Disable-ADAccount {}
    }
    It 'looks up UPNs with a filter and sAMAccountNames by identity' {
        $null = Disable-DirectoryAccount -Identity "pat.o'example@corp.example.com" -Directory ActiveDirectory
        Should -Invoke Get-ADUser -Times 1 -ParameterFilter { $Filter -eq "UserPrincipalName -eq 'pat.o''example@corp.example.com'" }
        $null = Disable-DirectoryAccount -Identity 'alex' -Directory ActiveDirectory
        Should -Invoke Get-ADUser -Times 1 -ParameterFilter { $Identity -eq 'alex' }
    }
    It 'disables the account by distinguished name' {
        (Disable-DirectoryAccount -Identity 'alex' -Directory ActiveDirectory -Apply -Confirm:$false).Outcome | Should -Be 'Disabled'
        Should -Invoke Disable-ADAccount -Times 1 -ParameterFilter { $Identity -like 'CN=Alex*' }
    }
}
