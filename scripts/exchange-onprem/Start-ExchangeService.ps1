#Requires -Version 5.1

<#
.SYNOPSIS
    Starts the Microsoft Exchange services on the local server in dependency order and
    explains any that fail.

.DESCRIPTION
    Finds every service named MSExchange* or displayed as "Microsoft Exchange*", orders
    them so that each service starts after the Exchange services it depends on (Active
    Directory Topology first), and starts the ones that are not running.

    Services with start type Disabled are never started; services with start type Manual
    are skipped unless -IncludeManual is used (POP3 and IMAP4 are Manual by default and
    are often meant to stay stopped). A service whose Exchange dependency failed is not
    attempted.

    When a start fails, the result records the exception message, the inner exception, the
    Win32 exit code reported by the Service Control Manager and a short hint for common
    codes (for example 5 = access denied, usually a non-elevated shell).

    Without -Apply the script only previews: it lists, in start order, which services it
    would start (Planned) and which it would skip. With -Apply it starts them; -WhatIf and
    -Confirm also work.

    Run it after a reboot, a failed cumulative update or maintenance when services are left
    stopped.

.PARAMETER IncludeManual
    Also start services whose start type is Manual.

.PARAMETER Apply
    Start the services. Without it the script reports the plan only.

.PARAMETER LogPath
    Optional CSV file for the per-service results.

.EXAMPLE
    .\Start-ExchangeService.ps1

    Preview: lists the services that would be started, in order.

.EXAMPLE
    .\Start-ExchangeService.ps1 -Apply -LogPath C:\Logs\exchange-service-start.csv | Where-Object Outcome -EQ 'Failed'

.NOTES
    Requires: an elevated PowerShell session on the Exchange server. Does not need the
    Exchange Management Shell. Services left Disabled by a failed setup must be
    re-enabled deliberately (Set-Service -StartupType Automatic) before they can start.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$IncludeManual,

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath
)

function Test-IsAdministrator {
    <#
    .SYNOPSIS
        Returns $true when the current Windows session is elevated.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-ExchangeServiceList {
    <#
    .SYNOPSIS
        Returns the Exchange services on the local computer.
    #>
    [CmdletBinding()]
    param()

    Get-Service | Where-Object { $_.Name -like 'MSExchange*' -or $_.DisplayName -like 'Microsoft Exchange*' }
}

function Get-ServiceDependencyName {
    <#
    .SYNOPSIS
        Returns the names of the services a service depends on.
    .PARAMETER Service
        Service object (ServiceController or equivalent with ServicesDependedOn).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][object]$Service)

    $property = $Service.PSObject.Properties['ServicesDependedOn']
    if (-not $property -or -not $property.Value) { return @() }
    @($property.Value | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_.Name } })
}

function Get-ServiceStartOrder {
    <#
    .SYNOPSIS
        Orders services so each comes after the services (within the set) it depends on.
    .DESCRIPTION
        Topological sort. Among services that are ready at the same time, the ones in
        -Priority come first in that order, then the rest alphabetically. Services in a
        dependency cycle are appended at the end alphabetically.
    .PARAMETER Service
        Services to order.
    .PARAMETER Priority
        Names that should start as early as their dependencies allow.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Service,
        [string[]]$Priority = @('MSExchangeADTopology', 'MSExchangeServiceHost', 'MSExchangeIS', 'MSExchangeTransport')
    )

    $byName = @{}
    foreach ($svc in $Service) { $byName[[string]$svc.Name] = $svc }

    $pending = @{}
    foreach ($name in $byName.Keys) {
        $pending[$name] = @(Get-ServiceDependencyName -Service $byName[$name] | Where-Object { $byName.ContainsKey($_) -and $_ -ne $name })
    }

    $rankOf = @{}
    for ($i = 0; $i -lt @($Priority).Count; $i++) { $rankOf[[string]$Priority[$i]] = $i }

    $started = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $ordered = New-Object System.Collections.Generic.List[object]
    while ($pending.Count -gt 0) {
        $ready = @($pending.Keys | Where-Object {
                $deps = $pending[$_]
                @($deps | Where-Object { -not $started.Contains($_) }).Count -eq 0
            } | Sort-Object @{ Expression = { if ($rankOf.ContainsKey($_)) { $rankOf[$_] } else { [int]::MaxValue } } }, @{ Expression = { $_ } })
        if ($ready.Count -eq 0) {
            Write-Warning "Dependency cycle among: $(@($pending.Keys | Sort-Object) -join ', ')"
            $ready = @($pending.Keys | Sort-Object)
        }
        $next = $ready[0]
        $ordered.Add($byName[$next])
        [void]$started.Add($next)
        $pending.Remove($next)
    }
    $ordered.ToArray()
}

function Get-ServiceFailureHint {
    <#
    .SYNOPSIS
        Returns a short explanation for common Win32 service exit codes.
    .PARAMETER ExitCode
        Win32 exit code.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][Nullable[int]]$ExitCode)

    switch ($ExitCode) {
        5 { 'Access denied: run the script from an elevated PowerShell session.' }
        1053 { 'The service did not respond in time: check the Application event log and server load.' }
        1058 { 'The service is disabled: set its start type before starting it.' }
        1068 { 'A dependency service failed to start: fix the dependency first.' }
        1069 { 'The service account could not log on: check the account and password.' }
        1075 { 'A dependency service does not exist: the installation may be damaged.' }
        1079 { 'The service account differs from other services in the same process.' }
        default { $null }
    }
}

function Start-ServiceWithDiagnostic {
    <#
    .SYNOPSIS
        Starts one service and returns a result object with diagnostic detail on failure.
    .PARAMETER Service
        Service to start.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][object]$Service)

    $result = [pscustomobject][ordered]@{
        Name         = [string]$Service.Name
        DisplayName  = [string]$Service.DisplayName
        StartType    = [string]$Service.StartType
        StatusBefore = [string]$Service.Status
        Outcome      = $null
        Message      = $null
        InnerMessage = $null
        ExitCode     = $null
        Hint         = $null
    }

    if (-not $PSCmdlet.ShouldProcess($result.Name, 'Start service')) {
        $result.Outcome = 'WhatIf'
        return $result
    }

    try {
        Start-Service -Name $result.Name -ErrorAction Stop
        $result.Outcome = 'Started'
    }
    catch {
        $result.Outcome = 'Failed'
        $result.Message = $_.Exception.Message
        if ($_.Exception.InnerException) { $result.InnerMessage = $_.Exception.InnerException.Message }
        try {
            $wmi = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($result.Name)'" -ErrorAction Stop
            if ($wmi) { $result.ExitCode = [int]$wmi.ExitCode }
        }
        catch {
            Write-Verbose "Could not read the exit code for $($result.Name): $($_.Exception.Message)"
        }
        if ($null -eq $result.ExitCode -and $result.InnerMessage -match 'Access is denied|cannot open') { $result.ExitCode = 5 }
        $result.Hint = Get-ServiceFailureHint -ExitCode $result.ExitCode
    }
    $result
}

function Invoke-ExchangeServiceStart {
    <#
    .SYNOPSIS
        Starts the given services in dependency order and returns one result per service.
    .PARAMETER Service
        Services to process.
    .PARAMETER IncludeManual
        Also start services with start type Manual.
    .PARAMETER Apply
        Start the services; otherwise report Planned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Service,
        [switch]$IncludeManual,
        [switch]$Apply
    )

    $failed = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($svc in (Get-ServiceStartOrder -Service $Service)) {
        $name = [string]$svc.Name
        $skip = $null
        $brokenDependency = @(Get-ServiceDependencyName -Service $svc | Where-Object { $failed.Contains($_) })
        if ([string]$svc.Status -eq 'Running') { $skip = 'AlreadyRunning' }
        elseif ([string]$svc.StartType -eq 'Disabled') { $skip = 'SkippedDisabled' }
        elseif ([string]$svc.StartType -eq 'Manual' -and -not $IncludeManual) { $skip = 'SkippedManual' }
        elseif ($brokenDependency.Count -gt 0) { $skip = 'SkippedDependencyFailed' }

        if ($skip) {
            if ($skip -eq 'SkippedDependencyFailed') { [void]$failed.Add($name) }
            [pscustomobject][ordered]@{
                Name = $name; DisplayName = [string]$svc.DisplayName; StartType = [string]$svc.StartType
                StatusBefore = [string]$svc.Status; Outcome = $skip
                Message = if ($brokenDependency) { "Failed dependency: $($brokenDependency -join ', ')" } else { $null }
                InnerMessage = $null; ExitCode = $null; Hint = $null
            }
            continue
        }

        if (-not $Apply) {
            [pscustomobject][ordered]@{
                Name = $name; DisplayName = [string]$svc.DisplayName; StartType = [string]$svc.StartType
                StatusBefore = [string]$svc.Status; Outcome = 'Planned'; Message = $null
                InnerMessage = $null; ExitCode = $null; Hint = $null
            }
            continue
        }

        $result = Start-ServiceWithDiagnostic -Service $svc
        if ($result.Outcome -eq 'Failed') {
            [void]$failed.Add($name)
            Write-Warning "Failed to start ${name}: $($result.Message) $($result.Hint)"
        }
        $result
    }
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if ($Apply -and -not (Test-IsAdministrator)) {
        throw 'Run this script from an elevated PowerShell session (Run as administrator).'
    }

    $services = @(Get-ExchangeServiceList)
    if ($services.Count -eq 0) { throw 'No Exchange services were found on this computer.' }

    $results = @(Invoke-ExchangeServiceStart -Service $services -IncludeManual:$IncludeManual -Apply:$Apply)
    if (-not $Apply) { Write-Verbose 'Preview only. Re-run with -Apply to start the services.' }

    if ($LogPath) {
        $results | Export-Csv -Path $LogPath -NoTypeInformation -Encoding UTF8
        Write-Verbose "Results written to $LogPath."
    }
    $results

    $failures = @($results | Where-Object Outcome -EQ 'Failed')
    if ($failures.Count -gt 0) {
        Write-Warning "$($failures.Count) service(s) failed to start: $($failures.Name -join ', ')"
    }
}
catch {
    throw "Start-ExchangeService failed: $($_.Exception.Message)"
}
