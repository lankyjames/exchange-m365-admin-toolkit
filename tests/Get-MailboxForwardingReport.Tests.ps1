BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:ScriptPath = Join-Path $PSScriptRoot '..\scripts\exchange-onprem\Get-MailboxForwardingReport.ps1'
    Add-CommandStub -Name Get-Recipient -Parameter Identity, DomainController
    Add-CommandStub -Name Get-MailContact -Parameter Identity, DomainController
    Add-CommandStub -Name Get-MailUser -Parameter Identity, DomainController
    Add-CommandStub -Name Get-Mailbox -Parameter Identity, DomainController, ResultSize, Filter
    . (Get-ScriptFunctionBlock -Path $script:ScriptPath)

    $script:Internal = @('contoso.com', '*.corp.example.com')

    function Get-TestMailbox {
        param($Smtp, $ForwardingAddress = $null, $ForwardingSmtpAddress = $null, $Guid = [guid]::NewGuid())
        [pscustomobject]@{
            PrimarySmtpAddress         = $Smtp
            DisplayName                = "Display $Smtp"
            UserPrincipalName          = $Smtp
            RecipientTypeDetails       = 'UserMailbox'
            DeliverToMailboxAndForward = $true
            ForwardingAddress          = $ForwardingAddress
            ForwardingSmtpAddress      = $ForwardingSmtpAddress
            Guid                       = $Guid
            DistinguishedName          = "CN=$Smtp,DC=corp,DC=example,DC=com"
        }
    }
}

Describe 'Get-SmtpDomain' {
    It 'returns the lower-case domain and strips the smtp: prefix' {
        Get-SmtpDomain -Address 'smtp:Alex.Example@Fabrikam.COM' | Should -Be 'fabrikam.com'
    }
    It 'returns null for empty or malformed input' {
        Get-SmtpDomain -Address '' | Should -BeNullOrEmpty
        Get-SmtpDomain -Address 'no-at-sign' | Should -BeNullOrEmpty
        Get-SmtpDomain -Address 'trailing@' | Should -BeNullOrEmpty
    }
}

Describe 'Get-ForwardingScope (internal vs external)' {
    It 'classifies an accepted domain as Internal regardless of case' {
        Get-ForwardingScope -Address 'user@CONTOSO.com' -InternalDomain $script:Internal | Should -Be 'Internal'
    }
    It 'matches subdomains only for wildcard entries' {
        Get-ForwardingScope -Address 'user@emea.corp.example.com' -InternalDomain $script:Internal | Should -Be 'Internal'
        Get-ForwardingScope -Address 'user@sub.contoso.com' -InternalDomain $script:Internal | Should -Be 'External'
    }
    It 'does not treat a look-alike suffix as internal' {
        Get-ForwardingScope -Address 'user@xcorp.example.com' -InternalDomain $script:Internal | Should -Be 'External'
    }
    It 'classifies a third-party domain as External' {
        Get-ForwardingScope -Address 'user@fabrikam.com' -InternalDomain $script:Internal | Should -Be 'External'
    }
    It 'returns Unresolved when there is no address' {
        Get-ForwardingScope -Address $null -InternalDomain $script:Internal | Should -Be 'Unresolved'
    }
}

Describe 'Get-ForwardingIdentity' {
    It 'prefers the DistinguishedName of a deserialized ADObjectId' {
        $value = [pscustomobject]@{ DistinguishedName = 'CN=Contact,OU=Contacts,DC=corp,DC=example,DC=com' }
        Get-ForwardingIdentity -ForwardingAddress $value | Should -Be 'CN=Contact,OU=Contacts,DC=corp,DC=example,DC=com'
    }
    It 'falls back to the string form' {
        Get-ForwardingIdentity -ForwardingAddress 'corp.example.com/Contacts/Alex Example' | Should -Be 'corp.example.com/Contacts/Alex Example'
    }
}

Describe 'ConvertTo-ForwardingRecord' {
    BeforeEach {
        Mock Get-Recipient {
            [pscustomobject]@{ RecipientTypeDetails = 'MailContact'; PrimarySmtpAddress = 'contact@contoso.com'; DisplayName = 'Alex Example (ext)' }
        }
        Mock Get-MailContact { [pscustomobject]@{ ExternalEmailAddress = 'SMTP:alex@fabrikam.com' } }
    }

    It 'resolves a mail contact to its external address and marks it External' {
        $mbx = Get-TestMailbox -Smtp 'alex@contoso.com' -ForwardingAddress ([pscustomobject]@{ DistinguishedName = 'CN=Alex Contact,DC=corp,DC=example,DC=com' })
        $row = ConvertTo-ForwardingRecord -Mailbox $mbx -InternalDomain $script:Internal -ResolveDomainController 'gc01.corp.example.com:3268'
        $row.ForwardTarget | Should -Be 'alex@fabrikam.com'
        $row.Scope | Should -Be 'External'
        $row.TargetRecipientType | Should -Be 'MailContact'
        Should -Invoke Get-Recipient -Times 1 -ParameterFilter {
            $Identity -eq 'CN=Alex Contact,DC=corp,DC=example,DC=com' -and $DomainController -eq 'gc01.corp.example.com:3268'
        }
    }

    It 'uses PrimarySmtpAddress for an internal mailbox target' {
        Mock Get-Recipient { [pscustomobject]@{ RecipientTypeDetails = 'UserMailbox'; PrimarySmtpAddress = 'sam@contoso.com'; DisplayName = 'Sam' } }
        $mbx = Get-TestMailbox -Smtp 'alex@contoso.com' -ForwardingAddress 'CN=Sam,DC=corp,DC=example,DC=com'
        $row = ConvertTo-ForwardingRecord -Mailbox $mbx -InternalDomain $script:Internal
        $row.Scope | Should -Be 'Internal'
        Should -Invoke Get-MailContact -Times 0
    }

    It 'reports an unresolvable target as Unresolved with the error' {
        Mock Get-Recipient { throw 'object not found' }
        $mbx = Get-TestMailbox -Smtp 'alex@contoso.com' -ForwardingAddress 'CN=Gone,DC=corp,DC=example,DC=com'
        $row = ConvertTo-ForwardingRecord -Mailbox $mbx -InternalDomain $script:Internal
        $row.Scope | Should -Be 'Unresolved'
        $row.Detail | Should -Match 'object not found'
    }

    It 'emits two rows when both forwarding properties are set and marks ForwardingAddress effective' {
        $mbx = Get-TestMailbox -Smtp 'alex@contoso.com' -ForwardingAddress 'CN=Alex Contact,DC=corp,DC=example,DC=com' -ForwardingSmtpAddress 'smtp:alex@contoso.com'
        $rows = @(ConvertTo-ForwardingRecord -Mailbox $mbx -InternalDomain $script:Internal)
        $rows.Count | Should -Be 2
        ($rows | Where-Object ForwardType -EQ 'ForwardingAddress').Effective | Should -BeTrue
        $smtpRow = $rows | Where-Object ForwardType -EQ 'ForwardingSmtpAddress'
        $smtpRow.Effective | Should -BeFalse
        $smtpRow.Scope | Should -Be 'Internal'
    }

    It 'handles ForwardingSmtpAddress only without directory lookups' {
        $mbx = Get-TestMailbox -Smtp 'alex@contoso.com' -ForwardingSmtpAddress 'smtp:alex@fabrikam.com'
        $row = ConvertTo-ForwardingRecord -Mailbox $mbx -InternalDomain $script:Internal
        $row.ForwardTarget | Should -Be 'alex@fabrikam.com'
        $row.Effective | Should -BeTrue
        $row.Scope | Should -Be 'External'
        Should -Invoke Get-Recipient -Times 0
    }
}

Describe 'ConvertTo-TransportRuleRecord' {
    It 'creates one row per redirect or copy address' {
        $rule = [pscustomobject]@{ Name = 'Copy to partner'; State = 'Enabled'; RedirectMessageTo = $null; BlindCopyTo = @('audit@contoso.com', 'archive@fabrikam.com'); CopyTo = $null }
        $rows = @(ConvertTo-TransportRuleRecord -Rule $rule -InternalDomain $script:Internal)
        $rows.Count | Should -Be 2
        ($rows | Where-Object ForwardTarget -EQ 'archive@fabrikam.com').Scope | Should -Be 'External'
        $rows[0].ForwardType | Should -Be 'TransportRule.BlindCopyTo'
    }
}

Describe 'Test-TargetFilter' {
    It 'filters by scope, target domain and mailbox domain' {
        $record = [pscustomobject]@{ Scope = 'External'; TargetDomain = 'fabrikam.com'; Mailbox = 'alex@contoso.com'; RecipientTypeDetails = 'UserMailbox' }
        Test-TargetFilter -Record $record -Scope 'External' | Should -BeTrue
        Test-TargetFilter -Record $record -Scope 'Internal' | Should -BeFalse
        Test-TargetFilter -Record $record -TargetDomain 'fabrikam.com' | Should -BeTrue
        Test-TargetFilter -Record $record -TargetDomain 'example.net' | Should -BeFalse
        Test-TargetFilter -Record $record -MailboxDomain 'example.net' | Should -BeFalse
    }
}

Describe 'Get-ForwardingMailbox' {
    It 'queries each domain controller with a server-side filter and removes duplicates' {
        $shared = [guid]::NewGuid()
        Mock Get-Mailbox { @(Get-TestMailbox -Smtp 'a@contoso.com' -ForwardingSmtpAddress 'x@fabrikam.com' -Guid $shared) }
        $result = @(Get-ForwardingMailbox -DomainController 'dc01.emea.corp.example.com', 'dc01.amer.corp.example.com')
        $result.Count | Should -Be 1
        Should -Invoke Get-Mailbox -Times 2 -ParameterFilter { $ResultSize -eq 'Unlimited' -and $Filter -match 'ForwardingSmtpAddress' }
    }
}

Describe 'Get-MailboxForwardingReport.ps1 end to end (stubbed Exchange)' {
    BeforeAll {
        Add-CommandStub -Name Get-AcceptedDomain
        Add-CommandStub -Name Get-TransportRule -Parameter DomainController
    }
    It 'reports only external forwards and writes the CSV' {
        Mock Get-AcceptedDomain { @([pscustomobject]@{ DomainName = 'contoso.com' }) }
        Mock Get-Mailbox {
            @(
                (Get-TestMailbox -Smtp 'alex@contoso.com' -ForwardingSmtpAddress 'smtp:alex@fabrikam.com'),
                (Get-TestMailbox -Smtp 'sam@contoso.com' -ForwardingSmtpAddress 'smtp:team@contoso.com')
            )
        }
        Mock Get-TransportRule { @([pscustomobject]@{ Name = 'Partner copy'; State = 'Enabled'; RedirectMessageTo = $null; BlindCopyTo = @('copy@fabrikam.com'); CopyTo = $null }) }
        $csv = Join-Path $TestDrive 'forwarding.csv'
        $report = @(& $script:ScriptPath -Scope External -IncludeTransportRules -OutputPath $csv)
        $report.Count | Should -Be 2
        $report.ForwardTarget | Should -Contain 'alex@fabrikam.com'
        $report.ForwardTarget | Should -Contain 'copy@fabrikam.com'
        @(Import-Csv $csv).Count | Should -Be 2
    }
}
