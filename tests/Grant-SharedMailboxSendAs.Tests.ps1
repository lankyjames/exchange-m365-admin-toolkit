BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Add-CommandStub -Name Add-RecipientPermission -Parameter Identity, Trustee, AccessRights
    . (Get-ScriptFunctionBlock -Path (Join-Path $PSScriptRoot '..\scripts\exchange-online\Grant-SharedMailboxSendAs.ps1'))
}

Describe 'Select-SendAsCandidate' {
    It 'returns explicit Full Access users that lack Send As, ignoring system, inherited and denied entries' {
        $fullAccess = @(
            [pscustomobject]@{ User = 'alex@contoso.com'; AccessRights = @('FullAccess'); IsInherited = $false; Deny = $false },
            [pscustomobject]@{ User = 'sam@contoso.com'; AccessRights = @('FullAccess'); IsInherited = $false; Deny = $false },
            [pscustomobject]@{ User = 'NT AUTHORITY\SELF'; AccessRights = @('FullAccess', 'ReadPermission'); IsInherited = $false; Deny = $false },
            [pscustomobject]@{ User = 'S-1-5-21-1-2-3-500'; AccessRights = @('FullAccess'); IsInherited = $false; Deny = $false },
            [pscustomobject]@{ User = 'inherit@contoso.com'; AccessRights = @('FullAccess'); IsInherited = $true; Deny = $false },
            [pscustomobject]@{ User = 'denied@contoso.com'; AccessRights = @('FullAccess'); IsInherited = $false; Deny = $true },
            [pscustomobject]@{ User = 'reader@contoso.com'; AccessRights = @('ReadPermission'); IsInherited = $false; Deny = $false }
        )
        $sendAs = @([pscustomobject]@{ Trustee = 'SAM@contoso.com'; AccessRights = @('SendAs'); AccessControlType = 'Allow' })
        @(Select-SendAsCandidate -FullAccess $fullAccess -SendAs $sendAs) | Should -Be @('alex@contoso.com')
    }
}

Describe 'Test-SystemTrustee' {
    It 'treats well-known and localized system account domains as system trustees' {
        foreach ($name in 'NT AUTHORITY\SELF', "NT-AUTORIT$([char]0x00C4)T\SYSTEM", 'AUTORITE NT\SYSTEM', 'BUILTIN\Administrators', 'VORDEFINIERT\Administratoren', 'S-1-5-21-0-0-0-1001', 'SELF', '') {
            Test-SystemTrustee -Trustee $name | Should -BeTrue -Because $name
        }
    }

    It 'does not treat ordinary users as system trustees' {
        foreach ($name in 'CORP\alex.example', 'alex@contoso.com', 'NT-Example\user') {
            Test-SystemTrustee -Trustee $name | Should -BeFalse -Because $name
        }
    }
}

Describe 'Grant-SendAsPermission' {
    BeforeEach { Mock Add-RecipientPermission {} }
    It 'plans without -Apply and grants with -Apply' {
        (Grant-SendAsPermission -Mailbox 'help@contoso.com' -Trustee 'alex@contoso.com').Outcome | Should -Be 'Planned'
        Should -Invoke Add-RecipientPermission -Times 0
        (Grant-SendAsPermission -Mailbox 'help@contoso.com' -Trustee 'alex@contoso.com' -Apply -Confirm:$false).Outcome | Should -Be 'Granted'
        Should -Invoke Add-RecipientPermission -Times 1 -ParameterFilter { $AccessRights -eq 'SendAs' -and $Trustee -eq 'alex@contoso.com' }
    }
}

Describe 'Grant-SharedMailboxSendAs.ps1 end to end (stubbed Exchange)' {
    BeforeAll {
        Add-CommandStub -Name Get-EXOMailbox -Parameter RecipientTypeDetails, ResultSize
        Add-CommandStub -Name Get-EXOMailboxPermission -Parameter Identity
        Add-CommandStub -Name Get-EXORecipientPermission -Parameter Identity
        $script:ScriptPath = Copy-ScriptForTest -Path (Join-Path $PSScriptRoot '..\scripts\exchange-online\Grant-SharedMailboxSendAs.ps1') -Destination $TestDrive
    }
    It 'grants missing Send As on every shared mailbox with -Apply' {
        Mock Get-EXOMailbox { @([pscustomobject]@{ PrimarySmtpAddress = 'help@contoso.com' }, [pscustomobject]@{ PrimarySmtpAddress = 'hr@contoso.com' }) }
        Mock Get-EXOMailboxPermission { @([pscustomobject]@{ User = 'alex@contoso.com'; AccessRights = @('FullAccess'); IsInherited = $false; Deny = $false }) }
        Mock Get-EXORecipientPermission { @() }
        Mock Add-RecipientPermission {}
        $r = @(& $script:ScriptPath -Apply -Confirm:$false)
        $r.Outcome | Should -Be @('Granted', 'Granted')
        Should -Invoke Add-RecipientPermission -Times 2
    }
}
