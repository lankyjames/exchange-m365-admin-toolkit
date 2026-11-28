#Requires -Version 5.1
#Requires -Modules ExchangeOnlineManagement

<#
.SYNOPSIS
    Grants Send As on shared mailboxes to every user who already has Full Access.

.DESCRIPTION
    For each shared mailbox (or the mailboxes in -Identity), reads the explicit, non-denied
    Full Access permissions and grants Send As to the same trustees when they do not have it
    yet. System accounts (NT AUTHORITY\..., S-1-5-... orphaned SIDs and similar) are ignored.

    Without -Apply the script only reports the grants it would make.

.PARAMETER Identity
    Shared mailboxes to process. Default: all shared mailboxes.

.PARAMETER Apply
    Grant the permissions. Without it the script reports the plan only.

.PARAMETER LogPath
    Optional CSV file for the results.

.EXAMPLE
    .\Grant-SharedMailboxSendAs.ps1

    Lists the Send As grants that are missing.

.EXAMPLE
    .\Grant-SharedMailboxSendAs.ps1 -Identity helpdesk@contoso.com -Apply

.NOTES
    Requires: an Exchange Online session (Connect-ExchangeOnline) with the Mail Recipients
    role. Uses Get-EXOMailboxPermission and Get-EXORecipientPermission (REST cmdlets).
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateNotNullOrEmpty()]
    [string[]]$Identity,

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath
)

function Test-SystemTrustee {
    <#
    .SYNOPSIS
        Returns $true for trustees that are system accounts or unresolved SIDs.
    .PARAMETER Trustee
        Trustee name.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string]$Trustee)

    if ([string]::IsNullOrWhiteSpace($Trustee)) { return $true }
    # Well-known account domains, including localized forms on German and French Windows
    # (NT-AUTORIT followed by an umlaut and T, AUTORITE NT, VORDEFINIERT). \S* also tolerates
    # an umlaut mangled by console encoding.
    $systemDomain = '^(NT AUTHORITY|NT-AUTORIT\S*|AUTORITE NT|BUILTIN|VORDEFINIERT)\\'
    return ($Trustee -match $systemDomain -or $Trustee -match '^S-1-5-' -or $Trustee -match '^(SELF|Everyone)$')
}

function Select-SendAsCandidate {
    <#
    .SYNOPSIS
        Returns Full Access trustees that are missing Send As.
    .PARAMETER FullAccess
        Permission objects from Get-EXOMailboxPermission.
    .PARAMETER SendAs
        Permission objects from Get-EXORecipientPermission.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object[]]$FullAccess, [AllowNull()][object[]]$SendAs)

    $haveSendAs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in @($SendAs)) {
        if ($null -eq $p) { continue }
        if ((@($p.AccessRights) -join ',') -match 'SendAs' -and [string]$p.AccessControlType -ne 'Deny') { [void]$haveSendAs.Add([string]$p.Trustee) }
    }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in @($FullAccess)) {
        if ($null -eq $p) { continue }
        $user = [string]$p.User
        if ((@($p.AccessRights) -join ',') -notmatch 'FullAccess') { continue }
        if ([bool]$p.IsInherited -or [bool]$p.Deny) { continue }
        if (Test-SystemTrustee -Trustee $user) { continue }
        if ($haveSendAs.Contains($user)) { continue }
        if ($seen.Add($user)) { $user }
    }
}

function Grant-SendAsPermission {
    <#
    .SYNOPSIS
        Grants Send As to the given trustees on one mailbox.
    .PARAMETER Mailbox
        Mailbox identity.
    .PARAMETER Trustee
        Trustees to grant.
    .PARAMETER Apply
        Make the changes; otherwise report Planned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Mailbox,
        [AllowEmptyCollection()][string[]]$Trustee = @(),
        [switch]$Apply
    )

    foreach ($t in $Trustee) {
        $result = [pscustomobject][ordered]@{ Mailbox = $Mailbox; Trustee = $t; Outcome = $null; Error = $null }
        if (-not $Apply) { $result.Outcome = 'Planned' }
        elseif ($PSCmdlet.ShouldProcess($Mailbox, "Grant Send As to $t")) {
            try {
                $null = Add-RecipientPermission -Identity $Mailbox -Trustee $t -AccessRights SendAs -Confirm:$false -ErrorAction Stop
                $result.Outcome = 'Granted'
            }
            catch { $result.Outcome = 'Failed'; $result.Error = $_.Exception.Message }
        }
        else { $result.Outcome = 'WhatIf' }
        $result
    }
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if (-not (Get-Command -Name Get-EXOMailboxPermission -ErrorAction SilentlyContinue)) {
        throw 'Exchange Online cmdlets are not available. Run Connect-ExchangeOnline first.'
    }
    $mailboxes = if ($Identity) { $Identity } else {
        @(Get-EXOMailbox -RecipientTypeDetails SharedMailbox -ResultSize Unlimited | ForEach-Object { [string]$_.PrimarySmtpAddress })
    }

    $results = @(foreach ($mailbox in $mailboxes) {
            Write-Verbose "Checking $mailbox."
            $fullAccess = @(Get-EXOMailboxPermission -Identity $mailbox -ErrorAction Stop)
            $sendAs = @(Get-EXORecipientPermission -Identity $mailbox -ErrorAction Stop)
            $candidates = @(Select-SendAsCandidate -FullAccess $fullAccess -SendAs $sendAs)
            Grant-SendAsPermission -Mailbox $mailbox -Trustee $candidates -Apply:$Apply
        })
    if (-not $Apply) { Write-Verbose 'Preview only. Re-run with -Apply to grant Send As.' }
    if ($LogPath) { $results | Export-Csv -Path $LogPath -NoTypeInformation -Encoding UTF8 }
    $results
}
catch {
    throw "Grant-SharedMailboxSendAs failed: $($_.Exception.Message)"
}
