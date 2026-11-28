BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Add-CommandStub -Name Get-MgUser -Parameter Filter, Property
    Add-CommandStub -Name New-MgUser -Parameter UserPrincipalName, DisplayName, MailNickname, AccountEnabled, PasswordProfile, GivenName, Surname, UsageLocation
    Add-CommandStub -Name Get-MgGroup -Parameter Filter, Property
    Add-CommandStub -Name New-MgGroupMember -Parameter GroupId, DirectoryObjectId
    Add-CommandStub -Name Get-EXOMailbox -Parameter Identity, Properties
    Add-CommandStub -Name Set-Mailbox -Parameter Identity, WindowsEmailAddress, EmailAddresses, ForwardingSmtpAddress, DeliverToMailboxAndForward
    . (Get-ScriptFunctionBlock -Path (Join-Path $PSScriptRoot '..\scripts\entra\New-EntraUserFromCsv.ps1'))
}

Describe 'Get-TemporaryPasswordText (password rules)' {
    It 'has the requested length and all four character classes' {
        foreach ($length in 12, 16, 40, 128) {
            $value = Get-TemporaryPasswordText -Length $length
            $value.Length | Should -Be $length
            $value | Should -MatchExactly '[A-Z]'
            $value | Should -MatchExactly '[a-z]'
            $value | Should -Match '[0-9]'
            $value | Should -Match '[^A-Za-z0-9]'
        }
    }
    It 'never uses look-alike characters or whitespace' {
        $sample = -join (1..50 | ForEach-Object { Get-TemporaryPasswordText -Length 32 })
        $sample | Should -Not -MatchExactly '[IlO01\s]'
    }
    It 'only uses the documented character set' {
        $sample = -join (1..50 | ForEach-Object { Get-TemporaryPasswordText -Length 32 })
        $sample | Should -MatchExactly '^[ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%^&*\-_=+?]+$'
    }
    It 'produces a different value every time' {
        $values = 1..100 | ForEach-Object { Get-TemporaryPasswordText }
        @($values | Select-Object -Unique).Count | Should -Be 100
    }
    It 'rejects lengths below 12' {
        { Get-TemporaryPasswordText -Length 8 } | Should -Throw
    }
}

Describe 'Get-RandomIndex' {
    It 'stays within range' {
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try {
            $values = 1..500 | ForEach-Object { Get-RandomIndex -Maximum 7 -Generator $rng }
            ($values | Measure-Object -Minimum -Maximum).Minimum | Should -BeGreaterOrEqual 0
            ($values | Measure-Object -Minimum -Maximum).Maximum | Should -BeLessOrEqual 6
            @($values | Select-Object -Unique).Count | Should -Be 7
        }
        finally { $rng.Dispose() }
    }
}

Describe 'ConvertTo-ProtectedString' {
    It 'round-trips through a read-only SecureString' {
        $text = Get-TemporaryPasswordText
        $secure = ConvertTo-ProtectedString -Text $text
        $secure.IsReadOnly() | Should -BeTrue
        ConvertFrom-ProtectedString -Value $secure | Should -BeExactly $text
    }
}

Describe 'Read-UserDefinition' {
    It 'derives display name and nickname, merges groups and validates rows' {
        $path = Join-Path $TestDrive 'users.csv'
        @(
            'UserPrincipalName,GivenName,Surname,Groups,EmailAlias,UsageLocation'
            'Alex.Example@contoso.com,Alex,Example,Sales;Licensing - Standard,alex@fabrikam.com,'
            'not-a-upn,Sam,Sample,,,GB'
        ) | Set-Content $path
        $defs = @(Read-UserDefinition -Path $path -Group 'All Staff', 'Sales' -UsageLocation 'US')
        $defs[0].UserPrincipalName | Should -Be 'alex.example@contoso.com'
        $defs[0].DisplayName | Should -Be 'Alex Example'
        $defs[0].MailNickname | Should -Be 'alex.example'
        $defs[0].UsageLocation | Should -Be 'US'
        $defs[0].Groups | Should -Be @('Sales', 'Licensing - Standard', 'All Staff')
        $defs[0].EmailAlias | Should -Be @('alex@fabrikam.com')
        $defs[1].Problem | Should -Match 'not valid'
    }
}

Describe 'Invoke-UserProvisioning' {
    BeforeEach {
        $script:Def = [pscustomobject]@{
            Line = 2; UserPrincipalName = "pat.o'example@contoso.com"; GivenName = 'Pat'; Surname = 'Example'; DisplayName = 'Pat Example'
            MailNickname = 'pat.oexample'; UsageLocation = 'US'; Groups = @('Sales'); PrimarySmtpAddress = ''; EmailAlias = @('pat@fabrikam.com')
            ForwardingSmtpAddress = ''; Problem = $null
        }
        Mock Get-MgUser { @() }
        Mock New-MgUser { [pscustomobject]@{ Id = 'user-1'; UserPrincipalName = $UserPrincipalName } }
        Mock Get-MgGroup { @([pscustomobject]@{ Id = 'group-1'; DisplayName = 'Sales' }) }
        Mock New-MgGroupMember {}
        Mock Get-EXOMailbox { $null }
        Mock Set-Mailbox {}
    }

    It 'creates the user with a generated password that must be changed, and returns it as SecureString' {
        $r = Invoke-UserProvisioning -Definition $script:Def -GroupCache @{} -Apply -MailboxSettings -Confirm:$false
        $r.UserOutcome | Should -Be 'Created'
        $r.TemporaryPassword | Should -BeOfType [securestring]
        (ConvertFrom-ProtectedString -Value $r.TemporaryPassword).Length | Should -Be 16
        Should -Invoke New-MgUser -Times 1 -ParameterFilter {
            $PasswordProfile.ForceChangePasswordNextSignIn -eq $true -and $UsageLocation -eq 'US' -and $AccountEnabled -eq $true
        }
        Should -Invoke New-MgGroupMember -Times 1 -ParameterFilter { $GroupId -eq 'group-1' -and $DirectoryObjectId -eq 'user-1' }
        $r.MailboxOutcome | Should -Be 'MailboxNotReady'
    }

    It 'escapes apostrophes in the user lookup filter' {
        $null = Invoke-UserProvisioning -Definition $script:Def -GroupCache @{}
        Should -Invoke Get-MgUser -Times 1 -ParameterFilter { $Filter -eq "userPrincipalName eq 'pat.o''example@contoso.com'" }
    }

    It 'uses -InitialPassword when supplied and does not return it' {
        $initial = ConvertTo-ProtectedString -Text (Get-TemporaryPasswordText -Length 20)
        Mock New-MgUser { $script:CapturedLength = $PasswordProfile.Password.Length; [pscustomobject]@{ Id = 'user-1' } }
        $r = Invoke-UserProvisioning -Definition $script:Def -GroupCache @{} -InitialPassword $initial -Apply -Confirm:$false
        $r.TemporaryPassword | Should -BeNullOrEmpty
        $script:CapturedLength | Should -Be 20
    }

    It 'generates a different password for each new user' {
        $a = Invoke-UserProvisioning -Definition $script:Def -GroupCache @{} -Apply -Confirm:$false
        $b = Invoke-UserProvisioning -Definition $script:Def -GroupCache @{} -Apply -Confirm:$false
        (ConvertFrom-ProtectedString -Value $a.TemporaryPassword) | Should -Not -BeExactly (ConvertFrom-ProtectedString -Value $b.TemporaryPassword)
    }

    It 'does not create anything without -Apply' {
        $r = Invoke-UserProvisioning -Definition $script:Def -GroupCache @{}
        $r.UserOutcome | Should -Be 'Planned'
        Should -Invoke New-MgUser -Times 0
        Should -Invoke New-MgGroupMember -Times 0
    }

    It 'treats an existing membership as AlreadyMember and adds missing aliases' {
        Mock Get-MgUser { @([pscustomobject]@{ Id = 'user-1'; UserPrincipalName = 'x' }) }
        Mock New-MgGroupMember { throw 'One or more added object references already exist for the following modified properties' }
        Mock Get-EXOMailbox { [pscustomobject]@{ PrimarySmtpAddress = 'pat@contoso.com'; EmailAddresses = @('SMTP:pat@contoso.com'); ForwardingSmtpAddress = $null } }
        $r = Invoke-UserProvisioning -Definition $script:Def -GroupCache @{} -Apply -MailboxSettings -Confirm:$false
        $r.UserOutcome | Should -Be 'Exists'
        $r.GroupsExisting | Should -Be 1
        $r.Errors | Should -BeNullOrEmpty
        $r.MailboxOutcome | Should -Be 'Updated: Aliases'
        Should -Invoke Set-Mailbox -Times 1 -ParameterFilter { $EmailAddresses.Add -contains 'smtp:pat@fabrikam.com' }
    }

    It 'reports an unknown group as an error without failing the user' {
        Mock Get-MgGroup { @() }
        $r = Invoke-UserProvisioning -Definition $script:Def -GroupCache @{} -Apply -Confirm:$false
        $r.UserOutcome | Should -Be 'Created'
        $r.Errors | Should -Match "Group 'Sales'"
    }
}

Describe 'New-EntraUserFromCsv.ps1 end to end (stubbed Graph)' {
    BeforeAll {
        Add-CommandStub -Name Get-MgContext
        $script:ScriptPath = Copy-ScriptForTest -Path (Join-Path $PSScriptRoot '..\scripts\entra\New-EntraUserFromCsv.ps1') -Destination $TestDrive
        $script:Csv = Join-Path $TestDrive 'new-users.csv'
        "UserPrincipalName,GivenName,Surname`nalex.example@contoso.com,Alex,Example`nsam.sample@contoso.com,Sam,Sample" | Set-Content $script:Csv
    }
    It 'refuses to run without a Graph connection' {
        Mock Get-MgContext { $null }
        { & $script:ScriptPath -CsvPath $script:Csv } | Should -Throw '*Connect-MgGraph*'
    }
    It 'creates users with unique passwords and never writes passwords to the log' {
        Mock Get-MgContext { [pscustomobject]@{ Account = 'admin' } }
        Mock Get-MgUser { @() }
        Mock New-MgUser { [pscustomobject]@{ Id = "id-$UserPrincipalName" } }
        $log = Join-Path $TestDrive 'log.csv'
        $r = @(& $script:ScriptPath -CsvPath $script:Csv -SkipMailboxSettings -Apply -LogPath $log -Confirm:$false)
        $r.UserOutcome | Should -Be @('Created', 'Created')
        $passwords = $r | ForEach-Object { ConvertFrom-ProtectedString -Value $_.TemporaryPassword }
        $passwords[0] | Should -Not -BeExactly $passwords[1]
        $logText = Get-Content $log -Raw
        $logText | Should -Not -Match 'TemporaryPassword'
        foreach ($p in $passwords) { $logText.Contains($p) | Should -BeFalse }
    }
}
