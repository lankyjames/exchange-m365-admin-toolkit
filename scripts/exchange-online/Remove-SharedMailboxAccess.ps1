#Requires -Version 5.1
#Requires -Modules ExchangeOnlineManagement

<#
.SYNOPSIS
    Finds and removes one user's Full Access and Send As permissions on shared mailboxes.

.DESCRIPTION
    Scans all shared mailboxes (or the mailboxes in -Identity) for explicit Full Access and
    Send As permissions held by -User and reports them. With -Apply the permissions are
    removed, which also removes the auto-mapped mailboxes from the user's Outlook (Outlook
    can take some time to reflect the change).

    Use it when someone changes role or leaves. Inherited permissions and permissions
    granted through groups are reported by Exchange under the group name and are not changed.

.PARAMETER User
    User whose access is removed (UPN or primary SMTP address).

.PARAMETER Identity
    Mailboxes to check. Default: all shared mailboxes.

.PARAMETER Permission
    Permissions to process. Default: FullAccess and SendAs.

.PARAMETER Apply
    Remove the permissions. Without it the script reports what it found.

.PARAMETER LogPath
    Optional CSV file for the results.

.EXAMPLE
    .\Remove-SharedMailboxAccess.ps1 -User alex.example@contoso.com

.EXAMPLE
    .\Remove-SharedMailboxAccess.ps1 -User alex.example@contoso.com -Apply -LogPath .\access-removal.csv

.NOTES
    Requires: an Exchange Online session (Connect-ExchangeOnline) with the Mail Recipients
    role. Scanning every shared mailbox takes a while in large tenants; pass -Identity to limit it.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$User,

    [ValidateNotNullOrEmpty()]
    [string[]]$Identity,

    [ValidateSet('FullAccess', 'SendAs')]
    [string[]]$Permission = @('FullAccess', 'SendAs'),

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath
)

function Test-TrusteeMatch {
    <#
    .SYNOPSIS
        Tests whether a permission trustee refers to the user.
    .PARAMETER Trustee
        Trustee value from a permission entry.
    .PARAMETER UserName
        Names that identify the user (UPN, SMTP address, alias).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string]$Trustee, [string[]]$UserName)

    if (-not $Trustee) { return $false }
    foreach ($n in $UserName) { if ($n -and $Trustee -ieq $n) { return $true } }
    return $false
}

function Find-UserMailboxAccess {
    <#
    .SYNOPSIS
        Returns the explicit Full Access and Send As entries the user holds on a mailbox.
    .PARAMETER Mailbox
        Mailbox identity.
    .PARAMETER UserName
        Names that identify the user.
    .PARAMETER Permission
        FullAccess and/or SendAs.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Mailbox,
        [Parameter(Mandatory)][string[]]$UserName,
        [Parameter(Mandatory)][string[]]$Permission
    )

    if ($Permission -contains 'FullAccess') {
        foreach ($p in @(Get-EXOMailboxPermission -Identity $Mailbox -ErrorAction Stop)) {
            if ((@($p.AccessRights) -join ',') -match 'FullAccess' -and -not [bool]$p.IsInherited -and -not [bool]$p.Deny -and
                (Test-TrusteeMatch -Trustee ([string]$p.User) -UserName $UserName)) {
                [pscustomobject]@{ Mailbox = $Mailbox; Trustee = [string]$p.User; Permission = 'FullAccess' }
            }
        }
    }
    if ($Permission -contains 'SendAs') {
        foreach ($p in @(Get-EXORecipientPermission -Identity $Mailbox -ErrorAction Stop)) {
            if ((@($p.AccessRights) -join ',') -match 'SendAs' -and -not [bool]$p.IsInherited -and
                (Test-TrusteeMatch -Trustee ([string]$p.Trustee) -UserName $UserName)) {
                [pscustomobject]@{ Mailbox = $Mailbox; Trustee = [string]$p.Trustee; Permission = 'SendAs' }
            }
        }
    }
}

function Remove-UserMailboxAccess {
    <#
    .SYNOPSIS
        Removes the given permission entries and returns one result per entry.
    .PARAMETER Access
        Entries from Find-UserMailboxAccess.
    .PARAMETER Apply
        Make the changes; otherwise report Found.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([AllowEmptyCollection()][object[]]$Access = @(), [switch]$Apply)

    foreach ($a in $Access) {
        $result = [pscustomobject][ordered]@{ Mailbox = $a.Mailbox; Trustee = $a.Trustee; Permission = $a.Permission; Outcome = $null; Error = $null }
        if (-not $Apply) { $result.Outcome = 'Found' }
        elseif ($PSCmdlet.ShouldProcess($a.Mailbox, "Remove $($a.Permission) for $($a.Trustee)")) {
            try {
                if ($a.Permission -eq 'FullAccess') {
                    Remove-MailboxPermission -Identity $a.Mailbox -User $a.Trustee -AccessRights FullAccess -InheritanceType All -Confirm:$false -ErrorAction Stop
                }
                else {
                    Remove-RecipientPermission -Identity $a.Mailbox -Trustee $a.Trustee -AccessRights SendAs -Confirm:$false -ErrorAction Stop
                }
                $result.Outcome = 'Removed'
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
    $recipient = Get-EXORecipient -Identity $User -ErrorAction Stop
    $names = @($User, [string]$recipient.PrimarySmtpAddress, [string]$recipient.Alias, [string]$recipient.Name) | Where-Object { $_ } | Select-Object -Unique

    $mailboxes = if ($Identity) { $Identity } else {
        @(Get-EXOMailbox -RecipientTypeDetails SharedMailbox -ResultSize Unlimited | ForEach-Object { [string]$_.PrimarySmtpAddress })
    }
    $access = @(foreach ($mailbox in $mailboxes) { Find-UserMailboxAccess -Mailbox $mailbox -UserName $names -Permission $Permission })
    $results = @(Remove-UserMailboxAccess -Access $access -Apply:$Apply)
    if (-not $Apply) { Write-Verbose 'Report only. Re-run with -Apply to remove the permissions.' }
    if ($LogPath) { $results | Export-Csv -Path $LogPath -NoTypeInformation -Encoding UTF8 }
    $results
}
catch {
    throw "Remove-SharedMailboxAccess failed: $($_.Exception.Message)"
}
