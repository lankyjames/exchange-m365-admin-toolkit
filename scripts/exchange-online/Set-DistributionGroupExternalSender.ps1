#Requires -Version 5.1
#Requires -Modules ExchangeOnlineManagement

<#
.SYNOPSIS
    Reports or changes whether distribution groups accept mail from external senders.

.DESCRIPTION
    Exchange controls this with RequireSenderAuthenticationEnabled: $true means only
    authenticated (internal) senders are accepted. This script reports the current value for
    the groups you select and, with -Apply, sets it so that external senders are allowed
    (-Mode Allow) or blocked (-Mode Block).

    The scope is always explicit: name the groups with -Identity, select them with an OPATH
    -Filter, or pass -AllGroups to process every distribution group. -Mode has no default.

    Opening groups to the internet increases spam and spoofing exposure. Review the report
    first and prefer targeting specific groups with -Identity.

.PARAMETER Identity
    Groups to process (name, alias or address).

.PARAMETER Filter
    OPATH filter passed to Get-DistributionGroup, for example "Name -like 'support-*'".

.PARAMETER AllGroups
    Process every distribution group. Must be given explicitly.

.PARAMETER Mode
    Required. Allow sets RequireSenderAuthenticationEnabled to $false; Block sets it to $true.

.PARAMETER Apply
    Make the changes. Without it the script reports current and planned values only.

.PARAMETER LogPath
    Optional CSV file for the results (values before and after).

.EXAMPLE
    .\Set-DistributionGroupExternalSender.ps1 -AllGroups -Mode Allow | Where-Object Outcome -EQ 'Planned'

    Report only: lists groups that currently reject external senders.

.EXAMPLE
    .\Set-DistributionGroupExternalSender.ps1 -Identity support@contoso.com, sales@contoso.com -Mode Allow -Apply -LogPath .\external-senders.csv

.EXAMPLE
    .\Set-DistributionGroupExternalSender.ps1 -Filter "Name -like 'internal-*'" -Mode Block -Apply

.NOTES
    Requires: an Exchange Online session (Connect-ExchangeOnline) with the Distribution
    Groups role. Also works in the on-premises Exchange Management Shell.
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Identity')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Identity')]
    [ValidateNotNullOrEmpty()]
    [string[]]$Identity,

    [Parameter(Mandatory, ParameterSetName = 'Filter')]
    [ValidateNotNullOrEmpty()]
    [string]$Filter,

    [Parameter(Mandatory, ParameterSetName = 'All')]
    [switch]$AllGroups,

    [Parameter(Mandatory)]
    [ValidateSet('Allow', 'Block')]
    [string]$Mode,

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath
)

function Set-GroupSenderAuthentication {
    <#
    .SYNOPSIS
        Sets RequireSenderAuthenticationEnabled on groups that need a change.
    .PARAMETER Group
        Distribution group objects.
    .PARAMETER RequireSenderAuthentication
        Desired value.
    .PARAMETER Apply
        Make the changes; otherwise report Planned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Group,
        [Parameter(Mandatory)][bool]$RequireSenderAuthentication,
        [switch]$Apply
    )

    foreach ($g in $Group) {
        $before = [bool]$g.RequireSenderAuthenticationEnabled
        $result = [pscustomobject][ordered]@{
            Group = [string]$g.PrimarySmtpAddress; DisplayName = [string]$g.DisplayName
            Before = $before; After = $before; Outcome = $null; Error = $null
        }
        if ($before -eq $RequireSenderAuthentication) {
            $result.Outcome = 'NoChange'
        }
        elseif (-not $Apply) {
            $result.Outcome = 'Planned'
        }
        elseif ($PSCmdlet.ShouldProcess($result.Group, "Set RequireSenderAuthenticationEnabled to $RequireSenderAuthentication")) {
            try {
                Set-DistributionGroup -Identity $g.Identity -RequireSenderAuthenticationEnabled $RequireSenderAuthentication -ErrorAction Stop
                $result.After = $RequireSenderAuthentication
                $result.Outcome = 'Updated'
            }
            catch {
                $result.Outcome = 'Failed'
                $result.Error = $_.Exception.Message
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
    if (-not (Get-Command -Name Set-DistributionGroup -ErrorAction SilentlyContinue)) {
        throw 'Exchange cmdlets are not available. Run Connect-ExchangeOnline first.'
    }
    $groups = switch ($PSCmdlet.ParameterSetName) {
        'Identity' { @(foreach ($id in $Identity) { Get-DistributionGroup -Identity $id -ErrorAction Stop }) }
        'Filter' { @(Get-DistributionGroup -Filter $Filter -ResultSize Unlimited -ErrorAction Stop) }
        'All' {
            if (-not $AllGroups) { throw 'Specify -Identity, -Filter or -AllGroups.' }
            @(Get-DistributionGroup -ResultSize Unlimited -ErrorAction Stop)
        }
    }
    $results = @(Set-GroupSenderAuthentication -Group @($groups) -RequireSenderAuthentication ($Mode -eq 'Block') -Apply:$Apply)
    if (-not $Apply) { Write-Verbose 'Preview only. Re-run with -Apply to change the groups.' }
    if ($LogPath) { $results | Export-Csv -Path $LogPath -NoTypeInformation -Encoding UTF8 }
    $results
}
catch {
    throw "Set-DistributionGroupExternalSender failed: $($_.Exception.Message)"
}
