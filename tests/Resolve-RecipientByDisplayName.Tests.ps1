BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Add-CommandStub -Name Get-EXORecipient -Parameter Filter, Properties, ResultSize
    . (Get-ScriptFunctionBlock -Path (Join-Path $PSScriptRoot '..\scripts\exchange-online\Resolve-RecipientByDisplayName.ps1'))
}

Describe 'ConvertTo-OpathLiteral' {
    It 'doubles single quotes' {
        ConvertTo-OpathLiteral -Value "Pat O'Example" | Should -Be "'Pat O''Example'"
    }
}

Describe 'Read-NameList' {
    It 'reads a CSV column, collapsing whitespace and duplicates' {
        $path = Join-Path $TestDrive 'names.csv'
        "DisplayName`nAlex  Example`nalex example`nSam Sample" | Set-Content $path
        Read-NameList -Path $path | Should -Be @('Alex Example', 'Sam Sample')
    }
    It 'reads a plain text file' {
        $path = Join-Path $TestDrive 'names.txt'
        "Alex Example`n`nSam Sample" | Set-Content $path
        Read-NameList -Path $path -PlainText | Should -Be @('Alex Example', 'Sam Sample')
    }
}

Describe 'Resolve-DisplayName' {
    It 'reports Found, NotFound and Ambiguous' {
        Mock Get-EXORecipient { @([pscustomobject]@{ UserPrincipalName = 'alex@contoso.com'; PrimarySmtpAddress = 'alex@contoso.com'; RecipientTypeDetails = 'UserMailbox' }) } -ParameterFilter { $Filter -like '*Alex Example*' }
        Mock Get-EXORecipient { @() } -ParameterFilter { $Filter -like '*Nobody*' }
        Mock Get-EXORecipient { @(
                [pscustomobject]@{ UserPrincipalName = 'sam1@contoso.com'; PrimarySmtpAddress = 'sam1@contoso.com'; RecipientTypeDetails = 'UserMailbox' },
                [pscustomobject]@{ UserPrincipalName = 'sam2@contoso.com'; PrimarySmtpAddress = 'sam2@contoso.com'; RecipientTypeDetails = 'UserMailbox' }) } -ParameterFilter { $Filter -like '*Sam Sample*' }
        (Resolve-DisplayName -Name 'Alex Example').Status | Should -Be 'Found'
        (Resolve-DisplayName -Name 'Nobody').Status | Should -Be 'NotFound'
        $amb = Resolve-DisplayName -Name 'Sam Sample'
        $amb.Status | Should -Be 'Ambiguous'
        $amb.UserPrincipalName | Should -Be 'sam1@contoso.com; sam2@contoso.com'
    }
    It 'escapes apostrophes in the filter' {
        Mock Get-EXORecipient { @() }
        $null = Resolve-DisplayName -Name "Pat O'Example"
        Should -Invoke Get-EXORecipient -Times 1 -ParameterFilter { $Filter -eq "DisplayName -eq 'Pat O''Example'" }
    }
}
