#Requires -Version 5.1
#Requires -Modules ExchangeOnlineManagement

<#
.SYNOPSIS
    Adds the members listed in a CSV file to a distribution group.

.DESCRIPTION
    Reads members from a CSV column and adds each one to -GroupIdentity. Members can be
    users, mail contacts or other groups (to nest groups). Values without '@' are treated
    as user names and completed with -DomainSuffix.

    Current members are read first, so existing members are reported as AlreadyMember and
    the script can be re-run safely. Without -Apply the script only reports what it would do.

.PARAMETER GroupIdentity
    Name, alias or address of the target distribution group.

.PARAMETER CsvPath
    CSV file with one member per row.

.PARAMETER MemberColumn
    Column that holds the member. Default: Member.

.PARAMETER DomainSuffix
    Domain appended to values that have no '@' (for example 'contoso.com').

.PARAMETER Apply
    Make the changes. Without it the script reports the planned additions only.

.PARAMETER LogPath
    Optional CSV file for the results.

.EXAMPLE
    .\Add-DistributionGroupMemberFromCsv.ps1 -GroupIdentity sales-team@contoso.com -CsvPath .\examples\group-members.csv -DomainSuffix contoso.com

    Preview.

.EXAMPLE
    .\Add-DistributionGroupMemberFromCsv.ps1 -GroupIdentity all-regions@contoso.com -CsvPath .\regional-groups.csv -MemberColumn PrimarySmtpAddress -Apply

    Nests the groups listed in the CSV into a parent group.

.NOTES
    Requires: an Exchange Online session (Connect-ExchangeOnline) with rights to manage the
    group (owner, or the Distribution Groups role). Also works in the on-premises Exchange
    Management Shell.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$GroupIdentity,

    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$CsvPath,

    [ValidateNotNullOrEmpty()]
    [string]$MemberColumn = 'Member',

    [ValidatePattern('^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$')]
    [string]$DomainSuffix,

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath
)

function ConvertTo-MemberAddress {
    <#
    .SYNOPSIS
        Normalizes a member value, appending a domain to bare user names.
    .PARAMETER Value
        Value from the CSV.
    .PARAMETER DomainSuffix
        Domain for values without '@'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Value, [string]$DomainSuffix)

    $clean = ([string]$Value).Trim()
    if (-not $clean) { return $null }
    if ($clean.Contains('@')) { return $clean.ToLowerInvariant() }
    if ($DomainSuffix) { return ('{0}@{1}' -f $clean, $DomainSuffix).ToLowerInvariant() }
    return $clean
}

function Read-MemberCsv {
    <#
    .SYNOPSIS
        Reads and normalizes unique member values from a CSV column.
    .PARAMETER Path
        CSV path.
    .PARAMETER Column
        Column name.
    .PARAMETER DomainSuffix
        Domain for values without '@'.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Column, [string]$DomainSuffix)

    $rows = @(Import-Csv -LiteralPath $Path)
    if ($rows.Count -eq 0) { throw "No rows found in '$Path'." }
    if (-not ($rows[0].PSObject.Properties.Name -contains $Column)) {
        throw "Column '$Column' not found in '$Path'. Columns: $($rows[0].PSObject.Properties.Name -join ', ')."
    }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $rows) {
        $member = ConvertTo-MemberAddress -Value $row.$Column -DomainSuffix $DomainSuffix
        if ($member -and $seen.Add($member)) { $member }
    }
}

function Add-GroupMemberSet {
    <#
    .SYNOPSIS
        Adds members that are not yet in the group and returns one result per member.
    .PARAMETER GroupIdentity
        Target group.
    .PARAMETER Member
        Normalized member values.
    .PARAMETER Apply
        Make the changes; otherwise report Planned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$GroupIdentity,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Member,
        [switch]$Apply
    )

    $existing = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($current in @(Get-DistributionGroupMember -Identity $GroupIdentity -ResultSize Unlimited -ErrorAction Stop)) {
        foreach ($value in @($current.PrimarySmtpAddress, $current.Name, $current.Alias)) {
            if ($value) { [void]$existing.Add([string]$value) }
        }
    }

    foreach ($m in $Member) {
        $result = [pscustomobject][ordered]@{ Group = $GroupIdentity; Member = $m; Outcome = $null; Error = $null }
        if ($existing.Contains($m)) {
            $result.Outcome = 'AlreadyMember'
        }
        elseif (-not $Apply) {
            $result.Outcome = 'Planned'
        }
        elseif ($PSCmdlet.ShouldProcess($GroupIdentity, "Add member $m")) {
            try {
                Add-DistributionGroupMember -Identity $GroupIdentity -Member $m -Confirm:$false -ErrorAction Stop
                $result.Outcome = 'Added'
            }
            catch {
                if ($_.Exception.Message -match 'already a member') { $result.Outcome = 'AlreadyMember' }
                else { $result.Outcome = 'Failed'; $result.Error = $_.Exception.Message }
            }
        }
        else {
            $result.Outcome = 'WhatIf'
        }
        $result
    }
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if (-not (Get-Command -Name Add-DistributionGroupMember -ErrorAction SilentlyContinue)) {
        throw 'Exchange cmdlets are not available. Run Connect-ExchangeOnline first.'
    }
    $members = @(Read-MemberCsv -Path $CsvPath -Column $MemberColumn -DomainSuffix $DomainSuffix)
    $results = @(Add-GroupMemberSet -GroupIdentity $GroupIdentity -Member $members -Apply:$Apply)
    if (-not $Apply) { Write-Verbose 'Preview only. Re-run with -Apply to add the members.' }
    if ($LogPath) { $results | Export-Csv -Path $LogPath -NoTypeInformation -Encoding UTF8 }
    $results
}
catch {
    throw "Add-DistributionGroupMemberFromCsv failed: $($_.Exception.Message)"
}
