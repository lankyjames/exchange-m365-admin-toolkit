BeforeDiscovery {
    $script:Scripts = Get-ChildItem -Path (Join-Path $PSScriptRoot '..\scripts') -Filter '*.ps1' -Recurse |
        ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } }
}

Describe 'Script conventions: <Name>' -ForEach $script:Scripts {
    BeforeAll {
        $script:Text = Get-Content -LiteralPath $Path -Raw
        $tokens = $null
        $script:ParseErrors = $null
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$script:ParseErrors)
    }

    It 'parses without errors' {
        $script:ParseErrors.Count | Should -Be 0
    }
    It 'declares the PowerShell version and strict mode' {
        $script:Text | Should -Match '#Requires -Version 5\.1'
        $script:Text | Should -Match 'Set-StrictMode -Version Latest'
    }
    It 'has comment-based help with synopsis, description, parameters and examples' {
        $match = [regex]::Match($script:Text, '(?s)<#(.*?)#>')
        $match.Success | Should -BeTrue
        $help = $match.Groups[1].Value
        foreach ($keyword in '.SYNOPSIS', '.DESCRIPTION', '.EXAMPLE', '.NOTES') {
            $help | Should -Match ([regex]::Escape($keyword))
        }
        foreach ($p in $script:Ast.ParamBlock.Parameters) {
            $help | Should -Match ('\.PARAMETER ' + $p.Name.VariablePath.UserPath + '\b')
        }
    }
    It 'does not use Write-Host or plaintext secure strings' {
        $script:Text | Should -Not -Match 'Write-Host'
        $script:Text | Should -Not -Match 'ConvertTo-SecureString'
    }
    It 'previews by default: state-changing scripts declare -Apply' {
        $verbs = 'Set-', 'New-', 'Add-', 'Remove-', 'Grant-', 'Disable-', 'Start-', 'Invoke-'
        if ($verbs | Where-Object { $Name.StartsWith($_) }) {
            $script:Ast.ParamBlock.Parameters.Name.VariablePath.UserPath | Should -Contain 'Apply'
        }
    }
    It 'supports -WhatIf when it changes state' {
        $verbs = 'Set-', 'New-', 'Add-', 'Remove-', 'Grant-', 'Disable-', 'Start-', 'Invoke-'
        if ($verbs | Where-Object { $Name.StartsWith($_) }) {
            $script:Text | Should -Match 'CmdletBinding\(SupportsShouldProcess'
        }
    }
}
