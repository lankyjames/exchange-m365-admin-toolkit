<#
.SYNOPSIS
    Shared helpers for the Pester tests in this repository.
.DESCRIPTION
    Get-ScriptFunctionBlock returns a script block containing only the top-level
    function definitions of a script. Dot-source the result in BeforeAll so the
    tests can exercise each function without running the script's param block,
    #Requires statements, or main section.

    Add-CommandStub defines placeholder commands for Exchange, Graph and Active
    Directory cmdlets that do not exist in the test container. Pester can then
    Mock them. Stubs are advanced functions so common parameters (-ErrorAction,
    -WhatIf, -Confirm) bind the same way as on the real cmdlets.
#>

function Get-ScriptFunctionBlock {
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        throw "Parse errors in ${Path}: $($parseErrors[0].Message)"
    }

    # Only top-level functions; nested script blocks (function bodies) are not searched.
    $functions = $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
        }, $false)

    $text = ($functions | ForEach-Object { $_.Extent.Text }) -join [Environment]::NewLine
    return [scriptblock]::Create($text)
}

function Add-CommandStub {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [string[]]$Parameter = @()
    )

    $paramText = ($Parameter | ForEach-Object { '$' + $_ }) -join ', '
    $body = "[CmdletBinding(SupportsShouldProcess)] param($paramText) throw 'Stub for $Name was called without a Mock.'"
    Set-Item -Path "function:global:$Name" -Value ([scriptblock]::Create($body))
}

function Copy-ScriptForTest {
    <#
    .SYNOPSIS
        Copies a script to a test folder without its '#Requires -Modules' lines.
    .DESCRIPTION
        Exchange Online, Graph and Active Directory modules are not installed in the test
        container, so '#Requires -Modules' would stop the script before its main section.
        The copy is otherwise identical and lets the tests run the main section against
        stubbed and mocked cmdlets.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Destination
    )

    $lines = Get-Content -LiteralPath $Path | Where-Object { $_ -notmatch '^#Requires -Modules' }
    $target = Join-Path $Destination (Split-Path -Path $Path -Leaf)
    Set-Content -LiteralPath $target -Value $lines
    return $target
}
