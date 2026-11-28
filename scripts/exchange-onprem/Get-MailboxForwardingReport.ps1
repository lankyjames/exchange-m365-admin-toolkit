#Requires -Version 5.1

<#
.SYNOPSIS
    Reports mailboxes that forward mail, and classifies each target as internal or external.

.DESCRIPTION
    Finds mailboxes with ForwardingAddress or ForwardingSmtpAddress set and resolves each
    forwarding target to a real SMTP address. A ForwardingAddress points to a directory
    object (often a mail contact); the script resolves that object and reports its
    external address rather than the distinguished name.

    Works in the Exchange Management Shell (on-premises) and in an Exchange Online
    PowerShell session. In a multi-domain on-premises forest, pass -DomainController
    with one domain controller per child domain to query mailboxes in each domain, and
    -ResolveDomainController with a global catalog (for example 'gc01.corp.example.com:3268')
    so targets that live in another domain of the forest resolve correctly.

    Each forwarding target is classified as Internal (its domain is one of -InternalDomain,
    which defaults to the organization's accepted domains), External, or Unresolved.
    With -IncludeTransportRules the report also lists transport rules that redirect,
    copy or blind-copy messages.

    The script is read-only. It only writes the optional CSV file.

.PARAMETER InternalDomain
    Domains treated as internal. Entries that start with '*.' also match subdomains.
    Defaults to the DomainName values returned by Get-AcceptedDomain.

.PARAMETER TargetDomain
    Only report forwards whose resolved target address is in one of these domains.

.PARAMETER MailboxDomain
    Only report mailboxes whose primary SMTP address is in one of these domains.

.PARAMETER DomainController
    On-premises only. One or more domain controllers to query for mailboxes, typically one
    per domain in the forest. Results are de-duplicated across domain controllers.

.PARAMETER ResolveDomainController
    On-premises only. Domain controller or global catalog used to resolve forwarding targets.

.PARAMETER IncludeTransportRules
    Also report transport rules with RedirectMessageTo, BlindCopyTo or CopyTo actions.

.PARAMETER Scope
    Only output records with this classification. Default: All.

.PARAMETER OutputPath
    Optional CSV path. The file is overwritten.

.EXAMPLE
    .\Get-MailboxForwardingReport.ps1 -Scope External -OutputPath .\external-forwarding.csv

    Exchange Online or single-domain on-premises: report mailboxes that forward outside the
    organization's accepted domains.

.EXAMPLE
    .\Get-MailboxForwardingReport.ps1 -DomainController dc01.child1.corp.example.com, dc01.child2.corp.example.com `
        -ResolveDomainController gc01.corp.example.com:3268 -TargetDomain fabrikam.com -IncludeTransportRules

    On-premises multi-domain forest: report mailboxes in two child domains that forward to fabrikam.com.

.NOTES
    Requires: Exchange Management Shell (on-premises) or a connected ExchangeOnlineManagement
    session (Connect-ExchangeOnline). Read permission on recipients (View-Only Recipients).
    When both ForwardingAddress and ForwardingSmtpAddress are set, Exchange uses
    ForwardingAddress; the report marks that row as Effective.
    Inbox rules that forward mail are not covered (use Get-InboxRule per mailbox).
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string[]]$InternalDomain,

    [ValidateNotNullOrEmpty()]
    [string[]]$TargetDomain,

    [ValidateNotNullOrEmpty()]
    [string[]]$MailboxDomain,

    [ValidateNotNullOrEmpty()]
    [string[]]$DomainController,

    [ValidateNotNullOrEmpty()]
    [string]$ResolveDomainController,

    [switch]$IncludeTransportRules,

    [ValidateSet('All', 'Internal', 'External', 'Unresolved')]
    [string]$Scope = 'All',

    [ValidateNotNullOrEmpty()]
    [string]$OutputPath
)

function Get-SmtpDomain {
    <#
    .SYNOPSIS
        Returns the lower-case domain part of an SMTP address, or $null.
    .PARAMETER Address
        Address, optionally prefixed with 'smtp:'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Address)

    if ([string]::IsNullOrWhiteSpace($Address)) { return $null }
    $clean = ($Address -replace '^(?i)smtp:', '').Trim()
    $at = $clean.LastIndexOf('@')
    if ($at -lt 1 -or $at -eq $clean.Length - 1) { return $null }
    return $clean.Substring($at + 1).ToLowerInvariant()
}

function Test-DomainMatch {
    <#
    .SYNOPSIS
        Tests whether a domain matches any entry in a domain list.
    .DESCRIPTION
        Exact, case-insensitive match. Entries that start with '*.' also match any subdomain.
    .PARAMETER Domain
        Domain to test.
    .PARAMETER DomainList
        Domains to compare against.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][AllowEmptyString()][string]$Domain,
        [string[]]$DomainList
    )

    if ([string]::IsNullOrWhiteSpace($Domain) -or -not $DomainList) { return $false }
    $d = $Domain.ToLowerInvariant()
    foreach ($entry in $DomainList) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        $e = $entry.Trim().ToLowerInvariant()
        if ($e.StartsWith('*.')) {
            $base = $e.Substring(2)
            if ($d -eq $base -or $d.EndsWith(".$base")) { return $true }
        }
        elseif ($d -eq $e) { return $true }
    }
    return $false
}

function Get-ForwardingScope {
    <#
    .SYNOPSIS
        Classifies a forwarding target address as Internal, External or Unresolved.
    .PARAMETER Address
        Resolved target address.
    .PARAMETER InternalDomain
        Domains treated as internal.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][AllowEmptyString()][string]$Address,
        [string[]]$InternalDomain
    )

    $domain = Get-SmtpDomain -Address $Address
    if (-not $domain) { return 'Unresolved' }
    if (Test-DomainMatch -Domain $domain -DomainList $InternalDomain) { return 'Internal' }
    return 'External'
}

function Get-ForwardingIdentity {
    <#
    .SYNOPSIS
        Converts a ForwardingAddress value into an identity string usable with Get-Recipient.
    .DESCRIPTION
        In remote and implicit-remoting sessions ForwardingAddress is a deserialized ADObjectId
        that cannot be passed straight to -Identity. Prefer the distinguished name, then the
        string form.
    .PARAMETER ForwardingAddress
        The ForwardingAddress property value.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$ForwardingAddress)

    if ($null -eq $ForwardingAddress) { return $null }
    $dnProperty = $ForwardingAddress.PSObject.Properties['DistinguishedName']
    if ($dnProperty -and -not [string]::IsNullOrWhiteSpace([string]$dnProperty.Value)) {
        return [string]$dnProperty.Value
    }
    $text = $ForwardingAddress.ToString()
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return $text
}

function Resolve-ForwardingTarget {
    <#
    .SYNOPSIS
        Resolves a ForwardingAddress identity to its SMTP address and recipient type.
    .DESCRIPTION
        Mail contacts and mail users are resolved to their ExternalEmailAddress, which is
        where the mail actually goes. Other recipients use PrimarySmtpAddress.
    .PARAMETER Identity
        Identity (normally a distinguished name) of the forwarding target.
    .PARAMETER DomainController
        Optional domain controller or global catalog to use for the lookups.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Identity,
        [string]$DomainController
    )

    $lookup = @{ Identity = $Identity; ErrorAction = 'Stop' }
    if ($DomainController) { $lookup.DomainController = $DomainController }

    try {
        $recipient = Get-Recipient @lookup
    }
    catch {
        return [pscustomobject]@{ Address = $null; RecipientType = $null; DisplayName = $null; Error = $_.Exception.Message }
    }

    $type = [string]$recipient.RecipientTypeDetails
    $address = $null
    try {
        switch -Regex ($type) {
            '^MailContact$' {
                $address = [string](Get-MailContact @lookup).ExternalEmailAddress
            }
            '^(MailUser|GuestMailUser)$' {
                $address = [string](Get-MailUser @lookup).ExternalEmailAddress
            }
        }
    }
    catch {
        Write-Verbose "External address lookup failed for '$Identity': $($_.Exception.Message)"
    }
    if ([string]::IsNullOrWhiteSpace($address)) { $address = [string]$recipient.PrimarySmtpAddress }

    [pscustomobject]@{
        Address       = ($address -replace '^(?i)smtp:', '')
        RecipientType = $type
        DisplayName   = [string]$recipient.DisplayName
        Error         = $null
    }
}

function ConvertTo-ForwardingRecord {
    <#
    .SYNOPSIS
        Builds report rows for one mailbox.
    .PARAMETER Mailbox
        Mailbox object from Get-Mailbox.
    .PARAMETER InternalDomain
        Domains treated as internal.
    .PARAMETER ResolveDomainController
        Optional domain controller for target resolution.
    .PARAMETER SourceDomainController
        Domain controller the mailbox was read from (reported only).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Mailbox,
        [string[]]$InternalDomain,
        [string]$ResolveDomainController,
        [string]$SourceDomainController
    )

    $hasAddress = $null -ne $Mailbox.ForwardingAddress -and -not [string]::IsNullOrWhiteSpace([string]$Mailbox.ForwardingAddress)
    $hasSmtp = -not [string]::IsNullOrWhiteSpace([string]$Mailbox.ForwardingSmtpAddress)

    $base = [ordered]@{
        Mailbox                    = [string]$Mailbox.PrimarySmtpAddress
        DisplayName                = [string]$Mailbox.DisplayName
        UserPrincipalName          = [string]$Mailbox.UserPrincipalName
        RecipientTypeDetails       = [string]$Mailbox.RecipientTypeDetails
        DeliverToMailboxAndForward = $Mailbox.DeliverToMailboxAndForward
        SourceDomainController     = $SourceDomainController
    }

    if ($hasAddress) {
        $identity = Get-ForwardingIdentity -ForwardingAddress $Mailbox.ForwardingAddress
        $target = Resolve-ForwardingTarget -Identity $identity -DomainController $ResolveDomainController
        $row = [ordered]@{}
        foreach ($name in $base.Keys) { $row[$name] = $base[$name] }
        $row.ForwardType = 'ForwardingAddress'
        $row.Effective = $true
        $row.ForwardTarget = $target.Address
        $row.TargetRecipientType = $target.RecipientType
        $row.TargetDomain = Get-SmtpDomain -Address $target.Address
        $row.Scope = Get-ForwardingScope -Address $target.Address -InternalDomain $InternalDomain
        $row.Detail = if ($target.Error) { "Could not resolve '$identity': $($target.Error)" } else { $identity }
        [pscustomobject]$row
    }

    if ($hasSmtp) {
        $smtp = ([string]$Mailbox.ForwardingSmtpAddress) -replace '^(?i)smtp:', ''
        $row = [ordered]@{}
        foreach ($name in $base.Keys) { $row[$name] = $base[$name] }
        $row.ForwardType = 'ForwardingSmtpAddress'
        $row.Effective = -not $hasAddress
        $row.ForwardTarget = $smtp
        $row.TargetRecipientType = $null
        $row.TargetDomain = Get-SmtpDomain -Address $smtp
        $row.Scope = Get-ForwardingScope -Address $smtp -InternalDomain $InternalDomain
        $row.Detail = if ($hasAddress) { 'Ignored by Exchange while ForwardingAddress is set' } else { $null }
        [pscustomobject]$row
    }
}

function ConvertTo-TransportRuleRecord {
    <#
    .SYNOPSIS
        Builds report rows for transport rules that redirect or copy messages.
    .PARAMETER Rule
        Transport rule object from Get-TransportRule.
    .PARAMETER InternalDomain
        Domains treated as internal.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Rule,
        [string[]]$InternalDomain
    )

    foreach ($action in 'RedirectMessageTo', 'BlindCopyTo', 'CopyTo') {
        $property = $Rule.PSObject.Properties[$action]
        if (-not $property -or -not $property.Value) { continue }
        foreach ($value in @($property.Value)) {
            $address = ([string]$value) -replace '^(?i)smtp:', ''
            [pscustomobject][ordered]@{
                Mailbox                    = $null
                DisplayName                = "Transport rule: $($Rule.Name)"
                UserPrincipalName          = $null
                RecipientTypeDetails       = 'TransportRule'
                DeliverToMailboxAndForward = $null
                SourceDomainController     = $null
                ForwardType                = "TransportRule.$action"
                Effective                  = ([string]$Rule.State -eq 'Enabled')
                ForwardTarget              = $address
                TargetRecipientType        = $null
                TargetDomain               = Get-SmtpDomain -Address $address
                Scope                      = Get-ForwardingScope -Address $address -InternalDomain $InternalDomain
                Detail                     = "State: $($Rule.State)"
            }
        }
    }
}

function Test-TargetFilter {
    <#
    .SYNOPSIS
        Applies the -TargetDomain, -MailboxDomain and -Scope filters to a report row.
    .PARAMETER Record
        Report row.
    .PARAMETER TargetDomain
        Allowed target domains (optional).
    .PARAMETER MailboxDomain
        Allowed mailbox domains (optional; transport rule rows are never filtered by this).
    .PARAMETER Scope
        Allowed classification, or All.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][object]$Record,
        [string[]]$TargetDomain,
        [string[]]$MailboxDomain,
        [string]$Scope = 'All'
    )

    if ($Scope -ne 'All' -and $Record.Scope -ne $Scope) { return $false }
    if ($TargetDomain -and -not (Test-DomainMatch -Domain $Record.TargetDomain -DomainList $TargetDomain)) { return $false }
    if ($MailboxDomain -and $Record.RecipientTypeDetails -ne 'TransportRule') {
        if (-not (Test-DomainMatch -Domain (Get-SmtpDomain -Address $Record.Mailbox) -DomainList $MailboxDomain)) { return $false }
    }
    return $true
}

function Get-ForwardingMailbox {
    <#
    .SYNOPSIS
        Returns mailboxes with forwarding configured, de-duplicated across domain controllers.
    .PARAMETER DomainController
        Optional domain controllers to query, one call per domain controller.
    #>
    [CmdletBinding()]
    param([string[]]$DomainController)

    $filter = 'ForwardingAddress -ne $null -or ForwardingSmtpAddress -ne $null'
    $seen = @{}
    # Assign explicitly: an if-expression would unroll @($null) to $null and skip the loop.
    $targets = @($null)
    if ($DomainController) { $targets = $DomainController }
    foreach ($dc in $targets) {
        $query = @{ ResultSize = 'Unlimited'; Filter = $filter; ErrorAction = 'Stop' }
        if ($dc) { $query.DomainController = $dc }
        Write-Verbose "Querying mailboxes$(if ($dc) { " on $dc" })."
        foreach ($mbx in @(Get-Mailbox @query)) {
            $guid = $mbx.PSObject.Properties['Guid']
            $key = if ($guid -and $guid.Value) { [string]$guid.Value } else { [string]$mbx.DistinguishedName }
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            [pscustomobject]@{ Mailbox = $mbx; DomainController = $dc }
        }
    }
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if (-not (Get-Command -Name Get-Mailbox -ErrorAction SilentlyContinue)) {
        throw 'Get-Mailbox is not available. Run from the Exchange Management Shell or connect with Connect-ExchangeOnline first.'
    }

    if (-not $InternalDomain) {
        $InternalDomain = @(Get-AcceptedDomain | ForEach-Object { [string]$_.DomainName })
        Write-Verbose "Internal domains from accepted domains: $($InternalDomain -join ', ')"
    }

    $records = New-Object System.Collections.Generic.List[object]
    foreach ($item in Get-ForwardingMailbox -DomainController $DomainController) {
        $rows = ConvertTo-ForwardingRecord -Mailbox $item.Mailbox -InternalDomain $InternalDomain `
            -ResolveDomainController $ResolveDomainController -SourceDomainController $item.DomainController
        foreach ($row in $rows) { $records.Add($row) }
    }

    if ($IncludeTransportRules) {
        $ruleQuery = @{}
        if ($ResolveDomainController) { $ruleQuery.DomainController = ($ResolveDomainController -replace ':\d+$', '') }
        foreach ($rule in @(Get-TransportRule @ruleQuery)) {
            foreach ($row in ConvertTo-TransportRuleRecord -Rule $rule -InternalDomain $InternalDomain) { $records.Add($row) }
        }
    }

    $report = @($records | Where-Object {
            Test-TargetFilter -Record $_ -TargetDomain $TargetDomain -MailboxDomain $MailboxDomain -Scope $Scope
        } | Sort-Object Scope, Mailbox, ForwardType)

    Write-Verbose "Forwarding records: $($report.Count)."
    if ($OutputPath) {
        $report | Export-Csv -Path $OutputPath -NoTypeInformation -Encoding UTF8
        Write-Verbose "Report written to $OutputPath."
    }
    $report
}
catch {
    throw "Mailbox forwarding report failed: $($_.Exception.Message)"
}
