#Requires -Version 5.1
#Requires -Modules ExchangeOnlineManagement

<#
.SYNOPSIS
    Looks up recipients by display name and returns their UPN and primary SMTP address.

.DESCRIPTION
    Reads a list of display names ("First Last") from a CSV column or a plain text file and
    searches Exchange Online for an exact display name match. Each name is reported as
    Found, NotFound or Ambiguous (more than one match, all listed). Names containing
    apostrophes are escaped correctly for the OPATH filter.

    Read-only. Useful to turn a list of names from a request into addresses for other scripts.

.PARAMETER Path
    CSV file (with -NameColumn) or a text file with one name per line (with -PlainText).

.PARAMETER NameColumn
    Column holding the display name. Default: DisplayName.

.PARAMETER PlainText
    Treat -Path as a text file with one name per line.

.PARAMETER OutputPath
    Optional CSV path for the results.

.EXAMPLE
    .\Resolve-RecipientByDisplayName.ps1 -Path .\examples\display-names.csv -OutputPath .\resolved.csv

.EXAMPLE
    .\Resolve-RecipientByDisplayName.ps1 -Path .\names.txt -PlainText | Where-Object Status -NE 'Found'

.NOTES
    Requires: an Exchange Online session (Connect-ExchangeOnline); read access to recipients.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$Path,

    [ValidateNotNullOrEmpty()]
    [string]$NameColumn = 'DisplayName',

    [switch]$PlainText,

    [ValidateNotNullOrEmpty()]
    [string]$OutputPath
)

function ConvertTo-OpathLiteral {
    <#
    .SYNOPSIS
        Escapes a value for use inside single quotes in an OPATH filter.
    .PARAMETER Value
        Value to escape.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Value)

    return "'" + ($Value -replace "'", "''") + "'"
}

function Read-NameList {
    <#
    .SYNOPSIS
        Reads unique, trimmed names from a CSV column or a text file.
    .PARAMETER Path
        Input file.
    .PARAMETER Column
        CSV column (ignored for plain text).
    .PARAMETER PlainText
        Read one name per line.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Path, [string]$Column = 'DisplayName', [switch]$PlainText)

    $values = if ($PlainText) {
        Get-Content -LiteralPath $Path
    }
    else {
        $rows = @(Import-Csv -LiteralPath $Path)
        if ($rows.Count -gt 0 -and $rows[0].PSObject.Properties.Name -notcontains $Column) {
            throw "Column '$Column' not found in '$Path'. Use -NameColumn or -PlainText."
        }
        $rows | ForEach-Object { $_.$Column }
    }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($v in $values) {
        $name = (([string]$v) -replace '\s+', ' ').Trim()
        if ($name -and $seen.Add($name)) { $name }
    }
}

function Resolve-DisplayName {
    <#
    .SYNOPSIS
        Resolves one display name to recipients and returns a status row.
    .PARAMETER Name
        Display name.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)

    try {
        $found = @(Get-EXORecipient -Filter "DisplayName -eq $(ConvertTo-OpathLiteral -Value $Name)" -Properties UserPrincipalName -ResultSize 10 -ErrorAction Stop)
        $status = switch ($found.Count) { 0 { 'NotFound' } 1 { 'Found' } default { 'Ambiguous' } }
        [pscustomobject][ordered]@{
            DisplayName        = $Name
            Status             = $status
            UserPrincipalName  = (@($found | ForEach-Object { [string]$_.UserPrincipalName } | Where-Object { $_ }) -join '; ')
            PrimarySmtpAddress = (@($found | ForEach-Object { [string]$_.PrimarySmtpAddress }) -join '; ')
            RecipientType      = (@($found | ForEach-Object { [string]$_.RecipientTypeDetails }) -join '; ')
            Error              = $null
        }
    }
    catch {
        [pscustomobject][ordered]@{
            DisplayName = $Name; Status = 'Error'; UserPrincipalName = $null; PrimarySmtpAddress = $null
            RecipientType = $null; Error = $_.Exception.Message
        }
    }
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if (-not (Get-Command -Name Get-EXORecipient -ErrorAction SilentlyContinue)) {
        throw 'Exchange Online cmdlets are not available. Run Connect-ExchangeOnline first.'
    }
    $results = @(foreach ($name in Read-NameList -Path $Path -Column $NameColumn -PlainText:$PlainText) { Resolve-DisplayName -Name $name })
    if ($OutputPath) { $results | Export-Csv -Path $OutputPath -NoTypeInformation -Encoding UTF8 }
    $results
}
catch {
    throw "Resolve-RecipientByDisplayName failed: $($_.Exception.Message)"
}
