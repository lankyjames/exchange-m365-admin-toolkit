#Requires -Version 5.1

<#
.SYNOPSIS
    Disables the user accounts listed in a CSV file, in Microsoft Entra ID or on-premises Active Directory.

.DESCRIPTION
    Reads user identities from a CSV column and disables each account:

    -Directory Entra            Microsoft Graph: sets accountEnabled to false. With
                                -RevokeSessions also revokes refresh tokens so existing
                                sessions must sign in again.
    -Directory ActiveDirectory  ActiveDirectory module: Disable-ADAccount. Values that
                                contain '@' are matched on userPrincipalName, other values
                                on sAMAccountName.

    The state before and after is reported for every user. Accounts already disabled are
    skipped. Without -Apply the script only reports what it would do.

    For directory-synchronized users, disable the on-premises account; changes made in
    Entra ID to synchronized users are overwritten by the next synchronization.

.PARAMETER CsvPath
    CSV file with one user per row.

.PARAMETER Directory
    Entra or ActiveDirectory.

.PARAMETER IdentityColumn
    Column with the user identity. Default: UserPrincipalName.

.PARAMETER RevokeSessions
    Entra only. Revoke sign-in sessions after disabling the account.

.PARAMETER Apply
    Make the changes. Without it the script reports the plan only.

.PARAMETER LogPath
    Optional CSV file for the results.

.EXAMPLE
    .\Disable-UserAccountFromCsv.ps1 -CsvPath .\examples\disable-users.csv -Directory Entra

.EXAMPLE
    .\Disable-UserAccountFromCsv.ps1 -CsvPath .\leavers.csv -Directory Entra -RevokeSessions -Apply -LogPath .\disabled.csv

.EXAMPLE
    .\Disable-UserAccountFromCsv.ps1 -CsvPath .\leavers.csv -Directory ActiveDirectory -IdentityColumn SamAccountName -Apply

.NOTES
    Requires: Entra - Microsoft.Graph.Users connected with User.ReadWrite.All (and
    User.RevokeSessions.All for -RevokeSessions). ActiveDirectory - the ActiveDirectory
    module (RSAT) and rights to disable the accounts.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$CsvPath,

    [Parameter(Mandatory)]
    [ValidateSet('Entra', 'ActiveDirectory')]
    [string]$Directory,

    [ValidateNotNullOrEmpty()]
    [string]$IdentityColumn = 'UserPrincipalName',

    [switch]$RevokeSessions,

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath
)

function Read-IdentityCsv {
    <#
    .SYNOPSIS
        Reads unique, trimmed identities from a CSV column.
    .PARAMETER Path
        CSV path.
    .PARAMETER Column
        Column name.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Column)

    $rows = @(Import-Csv -LiteralPath $Path)
    if ($rows.Count -eq 0) { throw "No rows found in '$Path'." }
    if ($rows[0].PSObject.Properties.Name -notcontains $Column) {
        throw "Column '$Column' not found in '$Path'. Columns: $($rows[0].PSObject.Properties.Name -join ', ')."
    }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $rows) {
        $value = ([string]$row.$Column).Trim()
        if ($value -and $seen.Add($value)) { $value }
    }
}

function Get-DirectoryAccount {
    <#
    .SYNOPSIS
        Looks up an account and returns its id, name and enabled state, or $null.
    .PARAMETER Identity
        UPN, sAMAccountName or object id.
    .PARAMETER Directory
        Entra or ActiveDirectory.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Identity, [Parameter(Mandatory)][string]$Directory)

    if ($Directory -eq 'Entra') {
        $user = Get-MgUser -UserId $Identity -Property Id, UserPrincipalName, AccountEnabled -ErrorAction Stop
        if (-not $user) { return $null }
        return [pscustomobject]@{ Id = [string]$user.Id; Name = [string]$user.UserPrincipalName; Enabled = [bool]$user.AccountEnabled }
    }

    $user = if ($Identity.Contains('@')) {
        $escaped = $Identity -replace "'", "''"
        @(Get-ADUser -Filter "UserPrincipalName -eq '$escaped'" -ErrorAction Stop) | Select-Object -First 1
    }
    else {
        Get-ADUser -Identity $Identity -ErrorAction Stop
    }
    if (-not $user) { return $null }
    return [pscustomobject]@{ Id = [string]$user.DistinguishedName; Name = [string]$user.SamAccountName; Enabled = [bool]$user.Enabled }
}

function Disable-DirectoryAccount {
    <#
    .SYNOPSIS
        Disables one account if needed and returns a result object.
    .PARAMETER Identity
        Identity from the CSV.
    .PARAMETER Directory
        Entra or ActiveDirectory.
    .PARAMETER RevokeSessions
        Entra only. Revoke sign-in sessions.
    .PARAMETER Apply
        Make the change; otherwise report Planned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Identity,
        [Parameter(Mandatory)][ValidateSet('Entra', 'ActiveDirectory')][string]$Directory,
        [switch]$RevokeSessions,
        [switch]$Apply
    )

    $result = [pscustomobject][ordered]@{
        Identity = $Identity; Directory = $Directory; Account = $null
        EnabledBefore = $null; EnabledAfter = $null; SessionsRevoked = $false; Outcome = $null; Error = $null
    }
    try {
        $account = Get-DirectoryAccount -Identity $Identity -Directory $Directory
        if (-not $account) { $result.Outcome = 'NotFound'; return $result }
        $result.Account = $account.Name
        $result.EnabledBefore = $account.Enabled
        $result.EnabledAfter = $account.Enabled

        if (-not $account.Enabled) { $result.Outcome = 'AlreadyDisabled'; return $result }
        if (-not $Apply) { $result.Outcome = 'Planned'; return $result }
        if (-not $PSCmdlet.ShouldProcess($account.Name, "Disable account in $Directory")) { $result.Outcome = 'WhatIf'; return $result }

        if ($Directory -eq 'Entra') {
            Update-MgUser -UserId $account.Id -AccountEnabled:$false -ErrorAction Stop
            if ($RevokeSessions) {
                $null = Revoke-MgUserSignInSession -UserId $account.Id -ErrorAction Stop
                $result.SessionsRevoked = $true
            }
        }
        else {
            Disable-ADAccount -Identity $account.Id -ErrorAction Stop
        }
        $result.EnabledAfter = $false
        $result.Outcome = 'Disabled'
    }
    catch {
        if ($_.Exception.Message -match 'does not exist|not found|Cannot find an object') { $result.Outcome = 'NotFound' }
        else { $result.Outcome = 'Failed' }
        $result.Error = $_.Exception.Message
    }
    $result
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if ($Directory -eq 'Entra') {
        if (-not (Get-Command -Name Update-MgUser -ErrorAction SilentlyContinue)) { throw 'Microsoft.Graph.Users is not installed.' }
        if (-not (Get-MgContext)) { throw 'Not connected to Microsoft Graph. Run Connect-MgGraph -Scopes User.ReadWrite.All first.' }
    }
    elseif (-not (Get-Command -Name Disable-ADAccount -ErrorAction SilentlyContinue)) {
        throw 'The ActiveDirectory module is not available. Install RSAT Active Directory tools.'
    }
    if ($RevokeSessions -and $Directory -ne 'Entra') { Write-Warning '-RevokeSessions applies only to -Directory Entra and is ignored.' }

    $results = @(foreach ($identity in Read-IdentityCsv -Path $CsvPath -Column $IdentityColumn) {
            Disable-DirectoryAccount -Identity $identity -Directory $Directory -RevokeSessions:($RevokeSessions -and $Directory -eq 'Entra') -Apply:$Apply
        })
    if (-not $Apply) { Write-Verbose 'Preview only. Re-run with -Apply to disable the accounts.' }
    if ($LogPath) { $results | Export-Csv -Path $LogPath -NoTypeInformation -Encoding UTF8 }
    $results
}
catch {
    throw "Disable-UserAccountFromCsv failed: $($_.Exception.Message)"
}
