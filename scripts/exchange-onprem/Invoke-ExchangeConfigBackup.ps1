#Requires -Version 5.1

<#
.SYNOPSIS
    Backs up, compares and restores Exchange configuration files that cumulative updates overwrite.

.DESCRIPTION
    Exchange cumulative updates replace web.config and *.exe.config files, which removes any
    customizations (for example EWS or OWA throttling, ActiveSync limits, or Mailbox
    Replication service settings).

    Backup   Copies each file to a backup folder, keeping the relative path, and writes a
             manifest (relative path, SHA-256 hash, size, Exchange build).
    Compare  Compares the current files with a backup by hash and reports Same, Different,
             MissingCurrent or MissingBackup. Read-only.
    Restore  Copies backed-up files back over the current ones. Without -Apply it only
             reports which files would be restored (Planned). Each current file is first
             saved as <file>.pre-restore-<timestamp>. Only files that differ are restored.
             A file is never removed or renamed unless its backup exists.

    Backup writes only to -BackupPath and Compare is read-only, so neither needs -Apply.

    Restoring a whole pre-update file onto a newer build can undo settings the update
    introduced. Prefer Compare, then merge the specific settings, and use Restore only when
    the build is unchanged or the files are known to be compatible.

.PARAMETER Action
    Backup, Compare or Restore.

.PARAMETER BackupPath
    Folder for the backup. For Backup it is created if needed.

.PARAMETER ExchangeInstallPath
    Exchange installation folder. Default: the ExchangeInstallPath environment variable.

.PARAMETER Apply
    Restore only. Overwrite the files. Without it Restore reports the plan only.

.PARAMETER RelativePath
    Files to process, relative to the installation folder. Defaults to the common set of
    customized files (see the parameter default).

.EXAMPLE
    .\Invoke-ExchangeConfigBackup.ps1 -Action Backup -BackupPath "D:\ExchangeConfigBackup\$(Get-Date -Format yyyyMMdd)"

.EXAMPLE
    .\Invoke-ExchangeConfigBackup.ps1 -Action Compare -BackupPath D:\ExchangeConfigBackup\20260101

.EXAMPLE
    .\Invoke-ExchangeConfigBackup.ps1 -Action Restore -BackupPath D:\ExchangeConfigBackup\20260101

    Preview of the restore.

.EXAMPLE
    .\Invoke-ExchangeConfigBackup.ps1 -Action Restore -BackupPath D:\ExchangeConfigBackup\20260101 -Apply

.NOTES
    Requires: local administrator on the Exchange server. Restart the affected application
    pools or services (or run iisreset) after a restore so the settings take effect.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Backup', 'Compare', 'Restore')]
    [string]$Action,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$BackupPath,

    [ValidateNotNullOrEmpty()]
    [string]$ExchangeInstallPath = $env:ExchangeInstallPath,

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string[]]$RelativePath = @(
        'Bin\MSExchangeMailboxReplication.exe.config',
        'FrontEnd\HttpProxy\Sync\web.config',
        'ClientAccess\Sync\web.config',
        'FrontEnd\HttpProxy\ews\web.config',
        'ClientAccess\exchweb\ews\web.config',
        'FrontEnd\HttpProxy\owa\web.config',
        'ClientAccess\Owa\web.config'
    )
)

function Get-FileHashValue {
    <#
    .SYNOPSIS
        Returns the SHA-256 hash of a file, or $null if it does not exist.
    .PARAMETER Path
        File path.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Join-RelativePath {
    <#
    .SYNOPSIS
        Joins a base folder and a relative path written with backslashes, on any platform.
    .PARAMETER Base
        Base folder.
    .PARAMETER Relative
        Relative path.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Base, [Parameter(Mandatory)][string]$Relative)

    $parts = $Relative -split '[\\/]' | Where-Object { $_ }
    $path = $Base
    foreach ($part in $parts) { $path = Join-Path -Path $path -ChildPath $part }
    $path
}

function Get-ExchangeBuild {
    <#
    .SYNOPSIS
        Returns the file version of ExSetup.exe, or $null.
    .PARAMETER InstallPath
        Exchange installation folder.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$InstallPath)

    $exSetup = Join-RelativePath -Base $InstallPath -Relative 'Bin\ExSetup.exe'
    if (Test-Path -LiteralPath $exSetup) { return (Get-Item -LiteralPath $exSetup).VersionInfo.FileVersion }
    return $null
}

function Backup-ConfigFile {
    <#
    .SYNOPSIS
        Copies configuration files to a backup folder and writes manifest.csv.
    .PARAMETER InstallPath
        Exchange installation folder.
    .PARAMETER BackupPath
        Destination folder.
    .PARAMETER RelativePath
        Files to copy.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][string]$BackupPath,
        [Parameter(Mandatory)][string[]]$RelativePath
    )

    $build = Get-ExchangeBuild -InstallPath $InstallPath
    $rows = foreach ($relative in $RelativePath) {
        $source = Join-RelativePath -Base $InstallPath -Relative $relative
        $destination = Join-RelativePath -Base $BackupPath -Relative $relative
        $row = [pscustomobject][ordered]@{ RelativePath = $relative; Outcome = $null; Sha256 = $null; Length = $null; ExchangeBuild = $build }
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
            $row.Outcome = 'MissingCurrent'
            Write-Warning "Not found, skipped: $source"
        }
        elseif ($PSCmdlet.ShouldProcess($source, "Copy to $destination")) {
            $null = New-Item -ItemType Directory -Path (Split-Path -Path $destination -Parent) -Force
            Copy-Item -LiteralPath $source -Destination $destination -Force
            $row.Outcome = 'BackedUp'
            $row.Sha256 = Get-FileHashValue -Path $destination
            $row.Length = (Get-Item -LiteralPath $destination).Length
        }
        else {
            $row.Outcome = 'WhatIf'
        }
        $row
    }
    $rows = @($rows)
    if (@($rows | Where-Object Outcome -EQ 'BackedUp').Count -gt 0) {
        $rows | Export-Csv -LiteralPath (Join-Path -Path $BackupPath -ChildPath 'manifest.csv') -NoTypeInformation -Encoding UTF8
    }
    $rows
}

function Compare-ConfigFile {
    <#
    .SYNOPSIS
        Compares current configuration files with a backup by SHA-256 hash.
    .PARAMETER InstallPath
        Exchange installation folder.
    .PARAMETER BackupPath
        Backup folder.
    .PARAMETER RelativePath
        Files to compare.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][string]$BackupPath,
        [Parameter(Mandatory)][string[]]$RelativePath
    )

    foreach ($relative in $RelativePath) {
        $currentPath = Join-RelativePath -Base $InstallPath -Relative $relative
        $backupFile = Join-RelativePath -Base $BackupPath -Relative $relative
        $currentHash = Get-FileHashValue -Path $currentPath
        $backupHash = Get-FileHashValue -Path $backupFile
        $state = if (-not $backupHash) { 'MissingBackup' }
        elseif (-not $currentHash) { 'MissingCurrent' }
        elseif ($currentHash -eq $backupHash) { 'Same' }
        else { 'Different' }
        [pscustomobject][ordered]@{
            RelativePath = $relative
            State        = $state
            CurrentPath  = $currentPath
            BackupFile   = $backupFile
            CurrentHash  = $currentHash
            BackupHash   = $backupHash
        }
    }
}

function Restore-ConfigFile {
    <#
    .SYNOPSIS
        Restores backed-up configuration files that differ from the current ones.
    .DESCRIPTION
        Saves each current file as <file>.pre-restore-<timestamp> before overwriting it.
        Files without a backup are left untouched.
    .PARAMETER InstallPath
        Exchange installation folder.
    .PARAMETER BackupPath
        Backup folder.
    .PARAMETER RelativePath
        Files to restore.
    .PARAMETER Timestamp
        Suffix for the safety copies. Default: current time.
    .PARAMETER Apply
        Overwrite the files; otherwise report Planned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][string]$BackupPath,
        [Parameter(Mandatory)][string[]]$RelativePath,
        [string]$Timestamp = (Get-Date -Format 'yyyyMMdd-HHmmss'),
        [switch]$Apply
    )

    foreach ($item in Compare-ConfigFile -InstallPath $InstallPath -BackupPath $BackupPath -RelativePath $RelativePath) {
        $result = [pscustomobject][ordered]@{ RelativePath = $item.RelativePath; Outcome = $null; SafetyCopy = $null }
        switch ($item.State) {
            'MissingBackup' { $result.Outcome = 'SkippedNoBackup' }
            'Same' { $result.Outcome = 'SkippedUnchanged' }
            default {
                if (-not $Apply) {
                    $result.Outcome = 'Planned'
                }
                elseif ($PSCmdlet.ShouldProcess($item.CurrentPath, "Restore from $($item.BackupFile)")) {
                    if ($item.State -eq 'Different') {
                        $result.SafetyCopy = "$($item.CurrentPath).pre-restore-$Timestamp"
                        Copy-Item -LiteralPath $item.CurrentPath -Destination $result.SafetyCopy -Force
                    }
                    else {
                        $null = New-Item -ItemType Directory -Path (Split-Path -Path $item.CurrentPath -Parent) -Force
                    }
                    Copy-Item -LiteralPath $item.BackupFile -Destination $item.CurrentPath -Force
                    $result.Outcome = 'Restored'
                }
                else {
                    $result.Outcome = 'WhatIf'
                }
            }
        }
        $result
    }
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if (-not $ExchangeInstallPath -or -not (Test-Path -LiteralPath $ExchangeInstallPath -PathType Container)) {
        throw 'Exchange installation folder not found. Run on an Exchange server or pass -ExchangeInstallPath.'
    }
    if ($Action -ne 'Backup' -and -not (Test-Path -LiteralPath $BackupPath -PathType Container)) {
        throw "Backup folder '$BackupPath' does not exist."
    }

    switch ($Action) {
        'Backup' { Backup-ConfigFile -InstallPath $ExchangeInstallPath -BackupPath $BackupPath -RelativePath $RelativePath }
        'Compare' { Compare-ConfigFile -InstallPath $ExchangeInstallPath -BackupPath $BackupPath -RelativePath $RelativePath }
        'Restore' {
            $manifest = Join-Path -Path $BackupPath -ChildPath 'manifest.csv'
            $currentBuild = Get-ExchangeBuild -InstallPath $ExchangeInstallPath
            if ((Test-Path -LiteralPath $manifest) -and $currentBuild) {
                $backupBuild = @(Import-Csv -LiteralPath $manifest | Where-Object { $_.ExchangeBuild } | Select-Object -First 1 -ExpandProperty ExchangeBuild)
                if ($backupBuild -and $backupBuild[0] -ne $currentBuild) {
                    Write-Warning "Backup was taken on build $($backupBuild[0]); this server runs $currentBuild. Compare and merge settings instead of restoring whole files where possible."
                }
            }
            Restore-ConfigFile -InstallPath $ExchangeInstallPath -BackupPath $BackupPath -RelativePath $RelativePath -Apply:$Apply
            if (-not $Apply) { Write-Verbose 'Preview only. Re-run with -Apply to restore the files.' }
            Write-Verbose 'Restart the affected application pools or services so restored settings take effect.'
        }
    }
}
catch {
    throw "Invoke-ExchangeConfigBackup failed: $($_.Exception.Message)"
}
