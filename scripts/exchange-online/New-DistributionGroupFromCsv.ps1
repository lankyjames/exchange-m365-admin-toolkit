#Requires -Version 5.1
#Requires -Modules ExchangeOnlineManagement

<#
.SYNOPSIS
    Creates distribution groups from a CSV file, with owners and members.

.DESCRIPTION
    Each CSV row describes one group:

        Name, PrimarySmtpAddress, Alias (optional), Description (optional),
        ManagedBy (optional), Members (optional)

    Members and ManagedBy can hold several addresses separated by semicolons, commas or
    whitespace. If ManagedBy is empty, -Owner is used.

    Groups that already exist are not recreated; their missing members are added, so the
    script can be re-run after a partial failure. Without -Apply the script only reports
    what it would do.

.PARAMETER CsvPath
    CSV file with the columns above.

.PARAMETER Owner
    Default owner (ManagedBy) for rows that do not specify one.

.PARAMETER Apply
    Create the groups and add members. Without it the script reports the plan only.

.PARAMETER LogPath
    Optional CSV file for the results.

.EXAMPLE
    .\New-DistributionGroupFromCsv.ps1 -CsvPath .\examples\new-distribution-groups.csv -Owner it-admin@contoso.com

.EXAMPLE
    .\New-DistributionGroupFromCsv.ps1 -CsvPath .\groups.csv -Owner it-admin@contoso.com -Apply -LogPath .\dl-create.csv

.NOTES
    Requires: an Exchange Online session (Connect-ExchangeOnline) with the Distribution
    Groups role. -IgnoreNamingPolicy needs an administrator role; it is used so that
    migrated groups keep their names.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$CsvPath,

    [ValidateNotNullOrEmpty()]
    [string]$Owner,

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath
)

function Split-AddressList {
    <#
    .SYNOPSIS
        Splits a list of addresses separated by semicolons, commas or whitespace.
    .PARAMETER Value
        Text to split.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][AllowEmptyString()][string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return @() }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    @($Value -split '[;,\s]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $seen.Add($_) })
}

function Read-GroupDefinition {
    <#
    .SYNOPSIS
        Reads and validates group definitions from the CSV.
    .PARAMETER Path
        CSV path.
    .PARAMETER Owner
        Default owner.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [string]$Owner)

    $rows = @(Import-Csv -LiteralPath $Path)
    if ($rows.Count -eq 0) { throw "No rows found in '$Path'." }
    $columns = $rows[0].PSObject.Properties.Name
    foreach ($required in 'Name', 'PrimarySmtpAddress') {
        if ($columns -notcontains $required) { throw "Required column '$required' not found in '$Path'." }
    }
    $line = 1
    foreach ($row in $rows) {
        $line++
        $get = { param($n) if ($columns -contains $n) { ([string]$row.$n).Trim() } else { '' } }
        $name = & $get 'Name'
        $smtp = & $get 'PrimarySmtpAddress'
        $owners = @(Split-AddressList -Value (& $get 'ManagedBy'))
        if ($owners.Count -eq 0 -and $Owner) { $owners = @($Owner) }
        $problem = $null
        if (-not $name) { $problem = 'Name is empty' }
        elseif ($smtp -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') { $problem = "PrimarySmtpAddress '$smtp' is not valid" }
        elseif ($owners.Count -eq 0) { $problem = 'No owner: set ManagedBy or -Owner' }
        [pscustomobject]@{
            Line               = $line
            Name               = $name
            PrimarySmtpAddress = $smtp
            Alias              = & $get 'Alias'
            Description        = & $get 'Description'
            ManagedBy          = $owners
            Members            = @(Split-AddressList -Value (& $get 'Members'))
            Problem            = $problem
        }
    }
}

function Invoke-GroupProvisioning {
    <#
    .SYNOPSIS
        Creates one distribution group (if missing) and adds its missing members.
    .PARAMETER Definition
        Output of Read-GroupDefinition.
    .PARAMETER Apply
        Make the changes; otherwise report Planned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][object]$Definition, [switch]$Apply)

    $result = [pscustomobject][ordered]@{
        Name = $Definition.Name; PrimarySmtpAddress = $Definition.PrimarySmtpAddress
        GroupOutcome = $null; MembersAdded = 0; MembersExisting = 0; MembersFailed = 0; Errors = $null
    }
    $errors = New-Object System.Collections.Generic.List[string]

    if ($Definition.Problem) {
        $result.GroupOutcome = 'Invalid'
        $result.Errors = "Line $($Definition.Line): $($Definition.Problem)"
        return $result
    }

    $existingGroup = Get-DistributionGroup -Identity $Definition.PrimarySmtpAddress -ErrorAction SilentlyContinue
    $currentMembers = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    if ($existingGroup) {
        $result.GroupOutcome = 'Exists'
        foreach ($m in @(Get-DistributionGroupMember -Identity $Definition.PrimarySmtpAddress -ResultSize Unlimited -ErrorAction Stop)) {
            if ($m.PrimarySmtpAddress) { [void]$currentMembers.Add([string]$m.PrimarySmtpAddress) }
        }
    }
    elseif (-not $Apply) {
        $result.GroupOutcome = 'Planned'
    }
    elseif ($PSCmdlet.ShouldProcess($Definition.PrimarySmtpAddress, 'Create distribution group')) {
        $create = @{
            Name               = $Definition.Name
            PrimarySmtpAddress = $Definition.PrimarySmtpAddress
            Type               = 'Distribution'
            ManagedBy          = $Definition.ManagedBy
            IgnoreNamingPolicy = $true
            ErrorAction        = 'Stop'
        }
        if ($Definition.Alias) { $create.Alias = $Definition.Alias }
        if ($Definition.Description) { $create.Description = $Definition.Description }
        try {
            $null = New-DistributionGroup @create
            $result.GroupOutcome = 'Created'
        }
        catch {
            $result.GroupOutcome = 'Failed'
            $result.Errors = $_.Exception.Message
            return $result
        }
    }
    else {
        $result.GroupOutcome = 'WhatIf'
    }

    foreach ($member in $Definition.Members) {
        if ($currentMembers.Contains($member)) { $result.MembersExisting++; continue }
        if ($result.GroupOutcome -notin 'Created', 'Exists' -or -not $Apply) { continue }
        if (-not $PSCmdlet.ShouldProcess($Definition.PrimarySmtpAddress, "Add member $member")) { continue }
        try {
            Add-DistributionGroupMember -Identity $Definition.PrimarySmtpAddress -Member $member -Confirm:$false -ErrorAction Stop
            $result.MembersAdded++
        }
        catch {
            if ($_.Exception.Message -match 'already a member') { $result.MembersExisting++ }
            else { $result.MembersFailed++; $errors.Add("${member}: $($_.Exception.Message)") }
        }
    }
    if ($errors.Count -gt 0) { $result.Errors = $errors -join '; ' }
    $result
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if (-not (Get-Command -Name New-DistributionGroup -ErrorAction SilentlyContinue)) {
        throw 'Exchange cmdlets are not available. Run Connect-ExchangeOnline first.'
    }
    $results = @(foreach ($definition in Read-GroupDefinition -Path $CsvPath -Owner $Owner) {
            Invoke-GroupProvisioning -Definition $definition -Apply:$Apply
        })
    if (-not $Apply) { Write-Verbose 'Preview only. Re-run with -Apply to create the groups.' }
    if ($LogPath) { $results | Export-Csv -Path $LogPath -NoTypeInformation -Encoding UTF8 }
    $results
}
catch {
    throw "New-DistributionGroupFromCsv failed: $($_.Exception.Message)"
}
