#Requires -Version 5.1
#Requires -Modules ExchangeOnlineManagement

<#
.SYNOPSIS
    Adds an SMTP address in a new domain to groups listed in a CSV file, optionally as the primary address.

.DESCRIPTION
    For each group in the CSV, builds a new address from the group's current local part (or
    takes it from a NewAddress column) in -Domain and adds it to the group:

    - default: the address is added as a secondary (proxy) address;
    - with -MakePrimary: the address becomes the primary SMTP address. Exchange keeps the old
      primary address as a secondary address, so mail to it still arrives.

    Works for distribution groups and Microsoft 365 groups (-RecipientType). Address
    comparisons ignore case and the smtp:/SMTP: prefix, so existing addresses are detected
    reliably and the script can be re-run. Without -Apply the script only reports the plan.

.PARAMETER CsvPath
    CSV file with an Identity column (name, alias or current primary address) and an
    optional NewAddress column.

.PARAMETER Domain
    Domain for the new address when NewAddress is empty. Must be an accepted domain.

.PARAMETER RecipientType
    DistributionGroup (default) or UnifiedGroup (Microsoft 365 group).

.PARAMETER MakePrimary
    Make the new address the primary SMTP address.

.PARAMETER Apply
    Make the changes. Without it the script reports the plan only.

.PARAMETER LogPath
    Optional CSV file for the results (includes the addresses before and after).

.EXAMPLE
    .\Add-GroupSmtpAddress.ps1 -CsvPath .\examples\group-smtp-addresses.csv -Domain fabrikam.com

.EXAMPLE
    .\Add-GroupSmtpAddress.ps1 -CsvPath .\groups.csv -Domain fabrikam.com -MakePrimary -Apply -LogPath .\group-address-change.csv

.NOTES
    Requires: an Exchange Online session (Connect-ExchangeOnline) with rights to manage the
    groups. For groups synchronized from on-premises Active Directory, change the addresses
    on-premises instead; Exchange Online rejects changes to synchronized objects.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$CsvPath,

    [ValidatePattern('^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$')]
    [string]$Domain,

    [ValidateSet('DistributionGroup', 'UnifiedGroup')]
    [string]$RecipientType = 'DistributionGroup',

    [switch]$MakePrimary,

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath
)

function Get-SmtpAddressList {
    <#
    .SYNOPSIS
        Splits an EmailAddresses collection into the primary SMTP address and the secondary ones.
    .PARAMETER EmailAddresses
        Proxy addresses (for example 'SMTP:a@contoso.com', 'smtp:b@contoso.com', 'X500:...').
    #>
    [CmdletBinding()]
    param([AllowNull()][object[]]$EmailAddresses)

    $primary = $null
    $secondary = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($EmailAddresses)) {
        $text = [string]$entry
        if ($text -cmatch '^SMTP:(.+)$') { $primary = $Matches[1] }
        elseif ($text -match '^smtp:(.+)$') { $secondary.Add($Matches[1]) }
    }
    [pscustomobject]@{ Primary = $primary; Secondary = $secondary.ToArray() }
}

function Get-GroupAddressChange {
    <#
    .SYNOPSIS
        Decides which change, if any, is needed to add an address to a group.
    .DESCRIPTION
        Returns AlreadyPrimary, AlreadyPresent (secondary, and -MakePrimary not requested),
        Promote (secondary that must become primary), AddPrimary or AddSecondary.
    .PARAMETER EmailAddresses
        Current proxy addresses of the group.
    .PARAMETER NewAddress
        Address to add (without prefix).
    .PARAMETER MakePrimary
        Whether the address should be primary.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object[]]$EmailAddresses,
        [Parameter(Mandatory)][string]$NewAddress,
        [switch]$MakePrimary
    )

    $addresses = Get-SmtpAddressList -EmailAddresses $EmailAddresses
    $isPrimary = $addresses.Primary -and ($addresses.Primary -ieq $NewAddress)
    $isSecondary = @($addresses.Secondary | Where-Object { $_ -ieq $NewAddress }).Count -gt 0
    if ($isPrimary) { return 'AlreadyPrimary' }
    if ($isSecondary) { if ($MakePrimary) { return 'Promote' } else { return 'AlreadyPresent' } }
    if ($MakePrimary) { return 'AddPrimary' }
    return 'AddSecondary'
}

function Get-NewGroupAddress {
    <#
    .SYNOPSIS
        Builds the new address from the group's current primary local part and a domain.
    .PARAMETER CurrentPrimary
        Current primary SMTP address.
    .PARAMETER Alias
        Group alias, used when there is no primary address.
    .PARAMETER Domain
        Target domain.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$CurrentPrimary, [string]$Alias, [Parameter(Mandatory)][string]$Domain)

    $local = if ($CurrentPrimary -and $CurrentPrimary.Contains('@')) { $CurrentPrimary.Split('@')[0] } else { $Alias }
    if (-not $local) { throw 'Cannot build an address: the group has no primary address or alias.' }
    return ('{0}@{1}' -f $local, $Domain).ToLowerInvariant()
}

function Set-GroupAddress {
    <#
    .SYNOPSIS
        Applies an address change to one group and returns before/after values.
    .PARAMETER Identity
        Group identity from the CSV.
    .PARAMETER NewAddress
        Explicit new address (optional).
    .PARAMETER Domain
        Domain for a generated address.
    .PARAMETER RecipientType
        DistributionGroup or UnifiedGroup.
    .PARAMETER MakePrimary
        Make the address primary.
    .PARAMETER Apply
        Make the change; otherwise report Planned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Identity,
        [string]$NewAddress,
        [string]$Domain,
        [Parameter(Mandatory)][ValidateSet('DistributionGroup', 'UnifiedGroup')][string]$RecipientType,
        [switch]$MakePrimary,
        [switch]$Apply
    )

    $result = [pscustomobject][ordered]@{
        Identity = $Identity; NewAddress = $NewAddress; Action = $null; Outcome = $null
        PrimaryBefore = $null; PrimaryAfter = $null; Error = $null
    }
    try {
        $group = if ($RecipientType -eq 'UnifiedGroup') { Get-UnifiedGroup -Identity $Identity -ErrorAction Stop } else { Get-DistributionGroup -Identity $Identity -ErrorAction Stop }
        $result.PrimaryBefore = [string]$group.PrimarySmtpAddress
        if (-not $NewAddress) {
            if (-not $Domain) { throw 'NewAddress is empty and -Domain was not specified.' }
            $NewAddress = Get-NewGroupAddress -CurrentPrimary $result.PrimaryBefore -Alias ([string]$group.Alias) -Domain $Domain
        }
        $result.NewAddress = $NewAddress
        $result.Action = Get-GroupAddressChange -EmailAddresses @($group.EmailAddresses) -NewAddress $NewAddress -MakePrimary:$MakePrimary

        if ($result.Action -in 'AlreadyPrimary', 'AlreadyPresent') {
            $result.Outcome = 'NoChange'
        }
        elseif (-not $Apply) {
            $result.Outcome = 'Planned'
        }
        elseif ($PSCmdlet.ShouldProcess($Identity, "$($result.Action) $NewAddress")) {
            $set = @{ Identity = $group.Identity; ErrorAction = 'Stop' }
            if ($result.Action -in 'AddPrimary', 'Promote') { $set.PrimarySmtpAddress = $NewAddress }
            else { $set.EmailAddresses = @{ Add = "smtp:$NewAddress" } }
            if ($RecipientType -eq 'UnifiedGroup') { Set-UnifiedGroup @set } else { Set-DistributionGroup @set }
            $result.Outcome = 'Updated'
            $result.PrimaryAfter = if ($set.ContainsKey('PrimarySmtpAddress')) { $NewAddress } else { $result.PrimaryBefore }
        }
        else {
            $result.Outcome = 'WhatIf'
        }
    }
    catch {
        $result.Outcome = 'Failed'
        $result.Error = $_.Exception.Message
    }
    $result
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if (-not (Get-Command -Name Set-DistributionGroup -ErrorAction SilentlyContinue)) {
        throw 'Exchange cmdlets are not available. Run Connect-ExchangeOnline first.'
    }
    $rows = @(Import-Csv -LiteralPath $CsvPath)
    if ($rows.Count -eq 0 -or $rows[0].PSObject.Properties.Name -notcontains 'Identity') {
        throw "CSV '$CsvPath' must have an Identity column."
    }
    $hasNewAddress = $rows[0].PSObject.Properties.Name -contains 'NewAddress'
    if (-not $Domain -and -not $hasNewAddress) { throw 'Specify -Domain or provide a NewAddress column.' }

    $results = @(foreach ($row in $rows) {
            $identity = ([string]$row.Identity).Trim()
            if (-not $identity) { continue }
            $explicit = if ($hasNewAddress) { ([string]$row.NewAddress).Trim() } else { '' }
            Set-GroupAddress -Identity $identity -NewAddress $explicit -Domain $Domain -RecipientType $RecipientType -MakePrimary:$MakePrimary -Apply:$Apply
        })
    if (-not $Apply) { Write-Verbose 'Preview only. Re-run with -Apply to change the addresses.' }
    if ($LogPath) { $results | Export-Csv -Path $LogPath -NoTypeInformation -Encoding UTF8 }
    $results
}
catch {
    throw "Add-GroupSmtpAddress failed: $($_.Exception.Message)"
}
