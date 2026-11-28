BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Add-CommandStub -Name Get-EXOMailboxPermission -Parameter Identity
    Add-CommandStub -Name Get-EXORecipientPermission -Parameter Identity
    Add-CommandStub -Name Remove-MailboxPermission -Parameter Identity, User, AccessRights, InheritanceType
    Add-CommandStub -Name Remove-RecipientPermission -Parameter Identity, Trustee, AccessRights
    . (Get-ScriptFunctionBlock -Path (Join-Path $PSScriptRoot '..\scripts\exchange-online\Remove-SharedMailboxAccess.ps1'))
}

Describe 'Find-UserMailboxAccess' {
    BeforeEach {
        Mock Get-EXOMailboxPermission {
            @(
                [pscustomobject]@{ User = 'Alex@contoso.com'; AccessRights = @('FullAccess'); IsInherited = $false; Deny = $false },
                [pscustomobject]@{ User = 'sam@contoso.com'; AccessRights = @('FullAccess'); IsInherited = $false; Deny = $false }
            )
        }
        Mock Get-EXORecipientPermission { @([pscustomobject]@{ Trustee = 'alex@contoso.com'; AccessRights = @('SendAs'); IsInherited = $false }) }
    }
    It 'finds Full Access and Send As held by the user only' {
        $found = @(Find-UserMailboxAccess -Mailbox 'help@contoso.com' -UserName 'alex@contoso.com' -Permission FullAccess, SendAs)
        $found.Permission | Should -Be @('FullAccess', 'SendAs')
    }
    It 'limits the scan to the requested permission' {
        @(Find-UserMailboxAccess -Mailbox 'help@contoso.com' -UserName 'alex@contoso.com' -Permission SendAs).Count | Should -Be 1
        Should -Invoke Get-EXOMailboxPermission -Times 0
    }
}

Describe 'Remove-UserMailboxAccess' {
    BeforeEach {
        Mock Remove-MailboxPermission {}
        Mock Remove-RecipientPermission {}
        $script:Access = @(
            [pscustomobject]@{ Mailbox = 'help@contoso.com'; Trustee = 'alex@contoso.com'; Permission = 'FullAccess' },
            [pscustomobject]@{ Mailbox = 'help@contoso.com'; Trustee = 'alex@contoso.com'; Permission = 'SendAs' }
        )
    }
    It 'only reports without -Apply' {
        (Remove-UserMailboxAccess -Access $script:Access).Outcome | Should -Be @('Found', 'Found')
        Should -Invoke Remove-MailboxPermission -Times 0
        Should -Invoke Remove-RecipientPermission -Times 0
    }
    It 'removes each permission with the matching cmdlet' {
        (Remove-UserMailboxAccess -Access $script:Access -Apply -Confirm:$false).Outcome | Should -Be @('Removed', 'Removed')
        Should -Invoke Remove-MailboxPermission -Times 1 -ParameterFilter { $InheritanceType -eq 'All' }
        Should -Invoke Remove-RecipientPermission -Times 1 -ParameterFilter { $AccessRights -eq 'SendAs' }
    }
}
