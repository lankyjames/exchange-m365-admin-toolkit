#Requires -Version 5.1

<#
.SYNOPSIS
    Reports how much mail each distribution group received, from message tracking logs.

.DESCRIPTION
    Reads a list of group names (CSV or -Identity), resolves each to its primary SMTP
    address, searches the message tracking logs on every transport server for the last
    -DaysBack days, and reports the number of unique messages and the most recent one per
    group. Use it to find unused distribution groups before a cleanup.

    The same message is often logged on more than one transport server (for example when
    it is relayed between DAG members), so counts are de-duplicated by MessageId.

    The script is read-only. It only writes the optional CSV file.

.PARAMETER CsvPath
    CSV file with one group per row. The column is set with -NameColumn (default 'Name').

.PARAMETER NameColumn
    Column in the CSV that holds the group name, alias or address. Default: Name.

.PARAMETER Identity
    Group names, aliases or addresses, instead of a CSV.

.PARAMETER DaysBack
    Size of the search window in days. Message tracking keeps 30 days by default
    (MessageTrackingLogMaxAge); a longer window only helps if retention was raised.

.PARAMETER Server
    Transport servers to search. Default: every server returned by Get-TransportService.

.PARAMETER EventId
    Message tracking event to count. RECEIVE (default) counts messages addressed to the
    group as they enter transport. EXPAND counts group expansions.

.PARAMETER OutputPath
    Optional CSV path. The file is overwritten.

.EXAMPLE
    .\Get-GroupMailActivityReport.ps1 -CsvPath .\examples\groups.csv -DaysBack 30 -OutputPath .\group-activity.csv

.EXAMPLE
    .\Get-GroupMailActivityReport.ps1 -Identity 'All Staff', 'project-x@contoso.com' -Server EX01, EX02

.NOTES
    Requires: Exchange Management Shell (on-premises Exchange 2013 or later) and a role that
    allows Get-MessageTrackingLog (for example Organization Management or View-Only
    Organization Management with Message Tracking). For Exchange Online use Get-MessageTraceV2.
#>
[CmdletBinding(DefaultParameterSetName = 'Csv')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Csv')]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$CsvPath,

    [Parameter(ParameterSetName = 'Csv')]
    [ValidateNotNullOrEmpty()]
    [string]$NameColumn = 'Name',

    [Parameter(Mandatory, ParameterSetName = 'Identity')]
    [ValidateNotNullOrEmpty()]
    [string[]]$Identity,

    [ValidateRange(1, 365)]
    [int]$DaysBack = 30,

    [ValidateNotNullOrEmpty()]
    [string[]]$Server,

    [ValidateSet('RECEIVE', 'EXPAND')]
    [string]$EventId = 'RECEIVE',

    [ValidateNotNullOrEmpty()]
    [string]$OutputPath
)

function Read-GroupNameCsv {
    <#
    .SYNOPSIS
        Reads group names from a CSV column, trimming blanks and duplicates.
    .PARAMETER Path
        CSV path.
    .PARAMETER Column
        Column name.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Column
    )

    $rows = @(Import-Csv -LiteralPath $Path)
    if ($rows.Count -eq 0) { throw "No rows found in '$Path'." }
    if (-not ($rows[0].PSObject.Properties.Name -contains $Column)) {
        throw "Column '$Column' not found in '$Path'. Columns: $($rows[0].PSObject.Properties.Name -join ', ')."
    }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $rows) {
        $value = ([string]$row.$Column).Trim()
        if ($value -and $seen.Add($value)) { $value }
    }
}

function Resolve-GroupRecipient {
    <#
    .SYNOPSIS
        Resolves a group name to display name and primary SMTP address.
    .PARAMETER Name
        Name, alias or address of the group.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)

    try {
        $recipient = Get-Recipient -Identity $Name -ErrorAction Stop | Select-Object -First 1
        $smtp = [string]$recipient.PrimarySmtpAddress
        [pscustomobject]@{
            InputName     = $Name
            DisplayName   = [string]$recipient.DisplayName
            RecipientType = [string]$recipient.RecipientTypeDetails
            PrimarySmtp   = if ($smtp) { $smtp.ToLowerInvariant() } else { $null }
            Resolved      = [bool]$smtp
            ResolveError  = if ($smtp) { $null } else { 'Recipient has no primary SMTP address' }
        }
    }
    catch {
        [pscustomobject]@{
            InputName     = $Name
            DisplayName   = $null
            RecipientType = $null
            PrimarySmtp   = $null
            Resolved      = $false
            ResolveError  = $_.Exception.Message
        }
    }
}

function Add-TrackingEvent {
    <#
    .SYNOPSIS
        Merges message tracking events into per-address statistics.
    .DESCRIPTION
        Stats is a hashtable keyed by SMTP address. Each value holds a HashSet of message
        keys (MessageId, or InternalMessageId plus server when MessageId is empty) and the
        latest timestamp. Calling it once per server merges results across servers.
    .PARAMETER Stats
        Hashtable to update.
    .PARAMETER Address
        Group SMTP address the events belong to.
    .PARAMETER TrackingEvent
        Events returned by Get-MessageTrackingLog.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Stats,
        [Parameter(Mandatory)][string]$Address,
        [AllowNull()][object[]]$TrackingEvent
    )

    $key = $Address.ToLowerInvariant()
    if (-not $Stats.ContainsKey($key)) {
        $Stats[$key] = [pscustomobject]@{
            MessageKeys  = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            LastReceived = $null
        }
    }
    $entry = $Stats[$key]
    foreach ($trackingItem in @($TrackingEvent)) {
        if ($null -eq $trackingItem) { continue }
        $messageKey = [string]$trackingItem.MessageId
        if ([string]::IsNullOrWhiteSpace($messageKey)) {
            $messageKey = "$($trackingItem.ServerHostname)|$($trackingItem.InternalMessageId)"
        }
        [void]$entry.MessageKeys.Add($messageKey)
        $timestamp = [datetime]$trackingItem.Timestamp
        if ($null -eq $entry.LastReceived -or $timestamp -gt $entry.LastReceived) {
            $entry.LastReceived = $timestamp
        }
    }
}

function ConvertTo-GroupActivityRecord {
    <#
    .SYNOPSIS
        Builds the final report row for one group.
    .PARAMETER Group
        Output of Resolve-GroupRecipient.
    .PARAMETER Stats
        Statistics hashtable from Add-TrackingEvent.
    .PARAMETER QueryError
        Hashtable of address to error messages.
    .PARAMETER Start
        Start of the window.
    .PARAMETER End
        End of the window.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Group,
        [Parameter(Mandatory)][hashtable]$Stats,
        [hashtable]$QueryError = @{},
        [datetime]$Start,
        [datetime]$End
    )

    $entry = $null
    if ($Group.PrimarySmtp -and $Stats.ContainsKey($Group.PrimarySmtp)) { $entry = $Stats[$Group.PrimarySmtp] }
    $count = if ($entry) { $entry.MessageKeys.Count } else { 0 }
    $errors = if ($Group.PrimarySmtp -and $QueryError.ContainsKey($Group.PrimarySmtp)) { $QueryError[$Group.PrimarySmtp] -join '; ' } else { $null }

    [pscustomobject][ordered]@{
        InputName            = $Group.InputName
        DisplayName          = $Group.DisplayName
        RecipientType        = $Group.RecipientType
        PrimarySmtpAddress   = $Group.PrimarySmtp
        Resolved             = $Group.Resolved
        ResolveError         = $Group.ResolveError
        WindowStart          = $Start
        WindowEnd            = $End
        HasActivity          = ($count -gt 0)
        UniqueMessageCount   = $count
        LastMessageTimestamp = if ($entry) { $entry.LastReceived } else { $null }
        QueryErrors          = $errors
    }
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if (-not (Get-Command -Name Get-MessageTrackingLog -ErrorAction SilentlyContinue)) {
        throw 'Get-MessageTrackingLog is not available. Run from the Exchange Management Shell.'
    }

    $names = if ($PSCmdlet.ParameterSetName -eq 'Csv') { @(Read-GroupNameCsv -Path $CsvPath -Column $NameColumn) } else { $Identity }
    if (-not $Server) { $Server = @(Get-TransportService | ForEach-Object { [string]$_.Name }) }
    if (-not $Server) { throw 'No transport servers found.' }

    $end = Get-Date
    $start = $end.AddDays(-$DaysBack)
    Write-Verbose "Window $start to $end; servers: $($Server -join ', '); event: $EventId."

    $groups = @(foreach ($name in $names) { Resolve-GroupRecipient -Name $name })
    $resolved = @($groups | Where-Object { $_.Resolved })

    $stats = @{}
    $queryErrors = @{}
    foreach ($transportServer in $Server) {
        foreach ($group in $resolved) {
            Write-Verbose "Searching $transportServer for $($group.PrimarySmtp)."
            try {
                $trackingEvents = @(Get-MessageTrackingLog -Server $transportServer -Start $start -End $end -EventId $EventId `
                        -Recipients $group.PrimarySmtp -ResultSize Unlimited -ErrorAction Stop)
                Add-TrackingEvent -Stats $stats -Address $group.PrimarySmtp -TrackingEvent $trackingEvents
            }
            catch {
                $message = "${transportServer}: $($_.Exception.Message)"
                Write-Warning "Tracking query failed for $($group.PrimarySmtp) on $message"
                if (-not $queryErrors.ContainsKey($group.PrimarySmtp)) { $queryErrors[$group.PrimarySmtp] = @() }
                $queryErrors[$group.PrimarySmtp] += $message
            }
        }
    }

    $report = @(foreach ($group in $groups) {
            ConvertTo-GroupActivityRecord -Group $group -Stats $stats -QueryError $queryErrors -Start $start -End $end
        }) | Sort-Object HasActivity, DisplayName

    if ($OutputPath) {
        $report | Export-Csv -Path $OutputPath -NoTypeInformation -Encoding UTF8
        Write-Verbose "Report written to $OutputPath."
    }
    $report
}
catch {
    throw "Group mail activity report failed: $($_.Exception.Message)"
}
