#Requires -Version 5.1
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Sets the primary and secondary SMTP proxy addresses of Active Directory users from a template.

.DESCRIPTION
    For directory-synchronized (hybrid) environments where mail addresses are mastered in
    on-premises Active Directory. Users come from a CSV column (sAMAccountName) or from the
    members of an AD group (recursive). For each user the script builds:

        SMTP:<sAMAccountName>@<PrimaryDomain>      (primary)
        smtp:<sAMAccountName>@<SecondaryDomain>    (one per secondary domain)

    Default mode (merge): the new primary replaces the current primary, which is kept as a
    secondary address; existing secondary SMTP addresses and all non-SMTP entries (X500,
    SIP, ...) are kept. With -ReplaceSmtp all existing SMTP entries are replaced by the
    template, but non-SMTP entries are still kept (removing X500 addresses breaks replies to
    old messages).

    The proxyAddresses value before and after is reported for every user. Without -Apply
    the script only reports the planned values.

.PARAMETER CsvPath
    CSV file with a SamAccountName column (or the column set with -IdentityColumn).

.PARAMETER IdentityColumn
    CSV column with the sAMAccountName. Default: SamAccountName.

.PARAMETER GroupIdentity
    AD group whose user members (recursive) are processed, instead of a CSV.

.PARAMETER PrimaryDomain
    Domain for the primary SMTP address.

.PARAMETER SecondaryDomain
    Domains for secondary SMTP addresses.

.PARAMETER ReplaceSmtp
    Replace all existing SMTP addresses instead of merging.

.PARAMETER UpdateMailAttribute
    Also set the mail attribute to the new primary address.

.PARAMETER Apply
    Make the changes. Without it the script reports the plan only.

.PARAMETER LogPath
    Optional CSV file for the results.

.EXAMPLE
    .\Set-ADProxyAddress.ps1 -CsvPath .\examples\proxy-address-users.csv -PrimaryDomain fabrikam.com -SecondaryDomain contoso.com

.EXAMPLE
    .\Set-ADProxyAddress.ps1 -GroupIdentity 'Rebrand Wave 1' -PrimaryDomain fabrikam.com -SecondaryDomain contoso.com -UpdateMailAttribute -Apply -LogPath .\proxy-wave1.csv

.NOTES
    Requires: the ActiveDirectory module and write access to proxyAddresses (and mail).
    Do not use on objects managed by an on-premises Exchange email address policy; change
    the policy or the recipient with Exchange cmdlets instead.
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Csv')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Csv')]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$CsvPath,

    [Parameter(ParameterSetName = 'Csv')]
    [ValidateNotNullOrEmpty()]
    [string]$IdentityColumn = 'SamAccountName',

    [Parameter(Mandatory, ParameterSetName = 'Group')]
    [ValidateNotNullOrEmpty()]
    [string]$GroupIdentity,

    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$')]
    [string]$PrimaryDomain,

    [ValidatePattern('^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$')]
    [string[]]$SecondaryDomain = @(),

    [switch]$ReplaceSmtp,

    [switch]$UpdateMailAttribute,

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath
)

function Get-UpdatedProxyAddress {
    <#
    .SYNOPSIS
        Calculates the new proxyAddresses value for one user.
    .PARAMETER Current
        Current proxyAddresses values.
    .PARAMETER Primary
        New primary address (without prefix).
    .PARAMETER Secondary
        New secondary addresses (without prefix).
    .PARAMETER ReplaceSmtp
        Drop existing SMTP entries instead of merging.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowNull()][AllowEmptyCollection()][string[]]$Current = @(),
        [Parameter(Mandatory)][string]$Primary,
        [string[]]$Secondary = @(),
        [switch]$ReplaceSmtp
    )

    $nonSmtp = New-Object System.Collections.Generic.List[string]
    $smtp = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($Current)) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        if ($entry -match '^(?i)smtp:(.+)$') { if (-not $ReplaceSmtp) { $smtp.Add($Matches[1]) } }
        else { $nonSmtp.Add($entry) }
    }

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $result = New-Object System.Collections.Generic.List[string]
    $result.Add("SMTP:$Primary")
    [void]$seen.Add($Primary)
    foreach ($address in @($smtp) + @($Secondary)) {
        if ($address -and $seen.Add($address)) { $result.Add("smtp:$address") }
    }
    foreach ($entry in $nonSmtp) { $result.Add($entry) }
    , $result.ToArray()
}

function Get-TargetUser {
    <#
    .SYNOPSIS
        Returns the AD users to process from a CSV column or a group.
    .PARAMETER CsvPath
        CSV path.
    .PARAMETER IdentityColumn
        CSV column.
    .PARAMETER GroupIdentity
        AD group.
    #>
    [CmdletBinding()]
    param([string]$CsvPath, [string]$IdentityColumn = 'SamAccountName', [string]$GroupIdentity)

    $properties = @('SamAccountName', 'proxyAddresses', 'mail')
    if ($GroupIdentity) {
        foreach ($member in @(Get-ADGroupMember -Identity $GroupIdentity -Recursive -ErrorAction Stop | Where-Object { $_.objectClass -eq 'user' })) {
            Get-ADUser -Identity $member.DistinguishedName -Properties $properties -ErrorAction Stop
        }
        return
    }

    $rows = @(Import-Csv -LiteralPath $CsvPath)
    if ($rows.Count -eq 0) { throw "No rows found in '$CsvPath'." }
    if ($rows[0].PSObject.Properties.Name -notcontains $IdentityColumn) { throw "Column '$IdentityColumn' not found in '$CsvPath'." }
    foreach ($row in $rows) {
        $sam = ([string]$row.$IdentityColumn).Trim()
        if (-not $sam) { continue }
        try { Get-ADUser -Identity $sam -Properties $properties -ErrorAction Stop }
        catch { Write-Warning "User '$sam' not found: $($_.Exception.Message)" }
    }
}

function Set-UserProxyAddress {
    <#
    .SYNOPSIS
        Updates proxyAddresses (and optionally mail) for one user and returns before/after values.
    .PARAMETER User
        AD user with SamAccountName, proxyAddresses and mail.
    .PARAMETER PrimaryDomain
        Primary domain.
    .PARAMETER SecondaryDomain
        Secondary domains.
    .PARAMETER ReplaceSmtp
        Replace existing SMTP entries.
    .PARAMETER UpdateMailAttribute
        Set mail to the new primary address.
    .PARAMETER Apply
        Make the change; otherwise report Planned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][object]$User,
        [Parameter(Mandatory)][string]$PrimaryDomain,
        [string[]]$SecondaryDomain = @(),
        [switch]$ReplaceSmtp,
        [switch]$UpdateMailAttribute,
        [switch]$Apply
    )

    $sam = [string]$User.SamAccountName
    $primary = ('{0}@{1}' -f $sam, $PrimaryDomain).ToLowerInvariant()
    $secondary = @($SecondaryDomain | ForEach-Object { ('{0}@{1}' -f $sam, $_).ToLowerInvariant() })
    $before = @($User.proxyAddresses | ForEach-Object { [string]$_ })
    $after = Get-UpdatedProxyAddress -Current $before -Primary $primary -Secondary $secondary -ReplaceSmtp:$ReplaceSmtp

    $result = [pscustomobject][ordered]@{
        SamAccountName = $sam; Before = ($before -join ';'); After = ($after -join ';')
        MailBefore = [string]$User.mail; MailAfter = [string]$User.mail; Outcome = $null; Error = $null
    }
    $mailChange = $UpdateMailAttribute -and ([string]$User.mail -ine $primary)
    $proxyChange = ((@($before | Sort-Object) -join ';') -cne (@($after | Sort-Object) -join ';'))

    if (-not $proxyChange -and -not $mailChange) { $result.Outcome = 'NoChange' }
    elseif (-not $Apply) { $result.Outcome = 'Planned'; if ($mailChange) { $result.MailAfter = $primary } }
    elseif ($PSCmdlet.ShouldProcess($sam, "Set proxyAddresses to $($result.After)")) {
        try {
            $replace = @{}
            if ($proxyChange) { $replace.proxyAddresses = [string[]]$after }
            if ($mailChange) { $replace.mail = $primary }
            Set-ADUser -Identity $User.DistinguishedName -Replace $replace -ErrorAction Stop
            if ($mailChange) { $result.MailAfter = $primary }
            $result.Outcome = 'Updated'
        }
        catch { $result.Outcome = 'Failed'; $result.Error = $_.Exception.Message }
    }
    else { $result.Outcome = 'WhatIf' }
    $result
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    $users = @(Get-TargetUser -CsvPath $CsvPath -IdentityColumn $IdentityColumn -GroupIdentity $GroupIdentity)
    if ($users.Count -eq 0) { throw 'No users to process.' }
    $results = @(foreach ($user in $users) {
            Set-UserProxyAddress -User $user -PrimaryDomain $PrimaryDomain -SecondaryDomain $SecondaryDomain -ReplaceSmtp:$ReplaceSmtp `
                -UpdateMailAttribute:$UpdateMailAttribute -Apply:$Apply
        })
    if (-not $Apply) { Write-Verbose 'Preview only. Re-run with -Apply to update the users.' }
    if ($LogPath) { $results | Export-Csv -Path $LogPath -NoTypeInformation -Encoding UTF8 }
    $results
}
catch {
    throw "Set-ADProxyAddress failed: $($_.Exception.Message)"
}
