#Requires -Version 5.1
#Requires -Modules Microsoft.Graph.Users, Microsoft.Graph.Groups

<#
.SYNOPSIS
    Creates Microsoft Entra ID users from a CSV file, adds them to groups and applies
    Exchange Online alias and forwarding settings.

.DESCRIPTION
    For each CSV row the script:

    1. Looks up the user by UserPrincipalName and creates it if it does not exist, with a
       unique, randomly generated temporary password (or the password supplied with
       -InitialPassword) that must be changed at first sign-in.
    2. Adds the user to the groups in the Groups column and in -Group (Entra security or
       Microsoft 365 groups, for example a group used for group-based licensing).
    3. If an Exchange Online session is connected and the mailbox exists, sets the primary
       SMTP address, adds aliases and configures forwarding. Mailboxes appear only after a
       license is assigned and provisioning finishes; rows whose mailbox is not ready are
       reported as MailboxNotReady and can be processed by re-running the script.

    Existing users are not modified apart from missing group memberships and mailbox
    settings, so the script is safe to re-run. Without -Apply it only reports the plan.

    Generated passwords are returned as SecureString values in the TemporaryPassword
    property and are never written to the log file.

    CSV columns: UserPrincipalName (required), GivenName, Surname, DisplayName, MailNickname,
    UsageLocation, Groups, PrimarySmtpAddress, EmailAlias, ForwardingSmtpAddress.
    Groups and EmailAlias accept several values separated by semicolons.

.PARAMETER CsvPath
    CSV file with the columns above.

.PARAMETER Group
    Group display names every user is added to, in addition to the Groups column.

.PARAMETER UsageLocation
    Default two-letter usage location (required before a license can be assigned).

.PARAMETER PasswordLength
    Length of generated passwords (12 to 128). Default: 16.

.PARAMETER InitialPassword
    Use this password for every new user instead of generating one. Pass it from
    Read-Host -AsSecureString or a secret store.

.PARAMETER DeliverToMailboxAndForward
    Keep a copy in the mailbox when forwarding is configured.

.PARAMETER SkipMailboxSettings
    Do not change Exchange Online settings even if a session is connected.

.PARAMETER Apply
    Make the changes. Without it the script reports the plan only.

.PARAMETER LogPath
    Optional CSV file for the results (without passwords).

.EXAMPLE
    Connect-MgGraph -Scopes User.ReadWrite.All, Group.ReadWrite.All
    Connect-ExchangeOnline
    .\New-EntraUserFromCsv.ps1 -CsvPath .\examples\new-entra-users.csv -Group 'Licensing - Standard' -UsageLocation US

    Preview.

.EXAMPLE
    $results = .\New-EntraUserFromCsv.ps1 -CsvPath .\users.csv -UsageLocation US -Apply -LogPath .\new-users.csv
    $results | Where-Object TemporaryPassword | ForEach-Object {
        $plain = [pscredential]::new('x', $_.TemporaryPassword).GetNetworkCredential().Password
    [pscustomobject]@{ User = $_.UserPrincipalName; Password = $plain }
    }

    Creates the users, then shows the temporary passwords for secure hand-over.

.NOTES
    Requires: Microsoft.Graph.Users and Microsoft.Graph.Groups (Microsoft Graph PowerShell
    SDK v2; group membership uses New-MgGroupMember), connected with User.ReadWrite.All and
    Group.ReadWrite.All. Optional: ExchangeOnlineManagement for the mailbox settings.
    External forwarding is blocked by the default outbound spam policy in Exchange Online
    unless automatic forwarding is allowed for the sender.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$CsvPath,

    [ValidateNotNullOrEmpty()]
    [string[]]$Group = @(),

    [ValidatePattern('^[A-Za-z]{2}$')]
    [string]$UsageLocation,

    [ValidateRange(12, 128)]
    [int]$PasswordLength = 16,

    [securestring]$InitialPassword,

    [switch]$DeliverToMailboxAndForward,

    [switch]$SkipMailboxSettings,

    [switch]$Apply,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath
)

function Get-RandomIndex {
    <#
    .SYNOPSIS
        Returns an unbiased cryptographically random integer from 0 to Maximum - 1.
    .PARAMETER Maximum
        Exclusive upper bound (1 to 256).
    .PARAMETER Generator
        RandomNumberGenerator instance.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][ValidateRange(1, 256)][int]$Maximum,
        [Parameter(Mandatory)][System.Security.Cryptography.RandomNumberGenerator]$Generator
    )

    $limit = 256 - (256 % $Maximum)
    $buffer = New-Object byte[] 1
    do { $Generator.GetBytes($buffer) } while ($buffer[0] -ge $limit)
    return [int]($buffer[0] % $Maximum)
}

function Get-TemporaryPasswordText {
    <#
    .SYNOPSIS
        Generates a random temporary password as plain text.
    .DESCRIPTION
        Uses a cryptographic random number generator. The password always contains at least
        one upper-case letter, one lower-case letter, one digit and one symbol, avoids
        look-alike characters (I, l, O, 0, 1), and is shuffled so the guaranteed characters
        are not in fixed positions. Only call it immediately before the value is needed.
    .PARAMETER Length
        Password length (12 to 128).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([ValidateRange(12, 128)][int]$Length = 16)

    $sets = @(
        'ABCDEFGHJKLMNPQRSTUVWXYZ',
        'abcdefghijkmnopqrstuvwxyz',
        '23456789',
        '!@#$%^&*-_=+?'
    )
    $all = -join $sets
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $chars = New-Object System.Collections.Generic.List[char]
        foreach ($set in $sets) { $chars.Add($set[(Get-RandomIndex -Maximum $set.Length -Generator $rng)]) }
        while ($chars.Count -lt $Length) { $chars.Add($all[(Get-RandomIndex -Maximum $all.Length -Generator $rng)]) }
        for ($i = $chars.Count - 1; $i -gt 0; $i--) {
            $j = Get-RandomIndex -Maximum ($i + 1) -Generator $rng
            $swap = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $swap
        }
        return -join $chars
    }
    finally {
        $rng.Dispose()
    }
}

function ConvertTo-ProtectedString {
    <#
    .SYNOPSIS
        Converts text to a read-only SecureString one character at a time.
    .PARAMETER Text
        Text to protect.
    #>
    [CmdletBinding()]
    [OutputType([securestring])]
    param([Parameter(Mandatory)][string]$Text)

    $secure = New-Object System.Security.SecureString
    foreach ($c in $Text.ToCharArray()) { $secure.AppendChar($c) }
    $secure.MakeReadOnly()
    return $secure
}

function ConvertFrom-ProtectedString {
    <#
    .SYNOPSIS
        Returns the text of a SecureString (needed for the Graph password profile).
    .PARAMETER Value
        SecureString to read.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][securestring]$Value)

    return [pscredential]::new('user', $Value).GetNetworkCredential().Password
}

function Split-ListValue {
    <#
    .SYNOPSIS
        Splits a semicolon-separated value into trimmed, unique items.
    .PARAMETER Value
        Text to split.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][AllowEmptyString()][string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return @() }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    @($Value -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $seen.Add($_) })
}

function ConvertTo-ODataLiteral {
    <#
    .SYNOPSIS
        Escapes a value for use inside single quotes in an OData filter.
    .PARAMETER Value
        Value to escape.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Value)

    return "'" + ($Value -replace "'", "''") + "'"
}

function Read-UserDefinition {
    <#
    .SYNOPSIS
        Reads and validates user definitions from the CSV.
    .PARAMETER Path
        CSV path.
    .PARAMETER Group
        Groups added to every user.
    .PARAMETER UsageLocation
        Default usage location.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [string[]]$Group = @(), [string]$UsageLocation)

    $rows = @(Import-Csv -LiteralPath $Path)
    if ($rows.Count -eq 0) { throw "No rows found in '$Path'." }
    $columns = $rows[0].PSObject.Properties.Name
    if ($columns -notcontains 'UserPrincipalName') { throw "Required column 'UserPrincipalName' not found in '$Path'." }
    $line = 1
    foreach ($row in $rows) {
        $line++
        $get = { param($n) if ($columns -contains $n) { ([string]$row.$n).Trim() } else { '' } }
        $upn = (& $get 'UserPrincipalName').ToLowerInvariant()
        $given = & $get 'GivenName'
        $surname = & $get 'Surname'
        $display = & $get 'DisplayName'
        if (-not $display) { $display = ("$given $surname").Trim() }
        $nickname = & $get 'MailNickname'
        if (-not $nickname -and $upn.Contains('@')) { $nickname = ($upn.Split('@')[0] -replace '[^A-Za-z0-9._-]', '') }
        $location = & $get 'UsageLocation'
        if (-not $location) { $location = $UsageLocation }
        $groups = @(@(Split-ListValue -Value (& $get 'Groups')) + @($Group) | Where-Object { $_ } | Select-Object -Unique)

        $problem = $null
        if ($upn -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') { $problem = "UserPrincipalName '$upn' is not valid" }
        elseif (-not $display) { $problem = 'DisplayName (or GivenName/Surname) is required' }

        [pscustomobject]@{
            Line                  = $line
            UserPrincipalName     = $upn
            GivenName             = $given
            Surname               = $surname
            DisplayName           = $display
            MailNickname          = $nickname
            UsageLocation         = $location
            Groups                = $groups
            PrimarySmtpAddress    = & $get 'PrimarySmtpAddress'
            EmailAlias            = @(Split-ListValue -Value (& $get 'EmailAlias'))
            ForwardingSmtpAddress = & $get 'ForwardingSmtpAddress'
            Problem               = $problem
        }
    }
}

function Resolve-GroupId {
    <#
    .SYNOPSIS
        Resolves a group display name to its object id, caching results.
    .PARAMETER DisplayName
        Group display name.
    .PARAMETER Cache
        Hashtable cache.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$DisplayName, [Parameter(Mandatory)][hashtable]$Cache)

    if ($Cache.ContainsKey($DisplayName)) { return $Cache[$DisplayName] }
    $found = @(Get-MgGroup -Filter "displayName eq $(ConvertTo-ODataLiteral -Value $DisplayName)" -Property Id, DisplayName -ErrorAction Stop)
    if ($found.Count -eq 0) { throw "Group '$DisplayName' not found." }
    if ($found.Count -gt 1) { throw "Group name '$DisplayName' is ambiguous ($($found.Count) groups)." }
    $Cache[$DisplayName] = [string]$found[0].Id
    return $Cache[$DisplayName]
}

function Set-UserMailboxSetting {
    <#
    .SYNOPSIS
        Applies primary address, aliases and forwarding to an existing Exchange Online mailbox.
    .PARAMETER Definition
        User definition.
    .PARAMETER DeliverToMailboxAndForward
        Keep a copy when forwarding.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Definition, [switch]$DeliverToMailboxAndForward)

    $mailbox = Get-EXOMailbox -Identity $Definition.UserPrincipalName -Properties EmailAddresses, ForwardingSmtpAddress -ErrorAction SilentlyContinue
    if (-not $mailbox) { return 'MailboxNotReady' }

    $changes = New-Object System.Collections.Generic.List[string]
    $current = @($mailbox.EmailAddresses | ForEach-Object { ([string]$_) -replace '^(?i)smtp:', '' })
    $upn = $Definition.UserPrincipalName

    if ($Definition.PrimarySmtpAddress -and [string]$mailbox.PrimarySmtpAddress -ine $Definition.PrimarySmtpAddress -and
        $PSCmdlet.ShouldProcess($upn, "Set primary SMTP address to $($Definition.PrimarySmtpAddress)")) {
        Set-Mailbox -Identity $upn -WindowsEmailAddress $Definition.PrimarySmtpAddress -ErrorAction Stop
        $changes.Add('PrimarySmtpAddress')
    }
    $newAliases = @($Definition.EmailAlias | Where-Object { $alias = $_; -not ($current | Where-Object { $_ -ieq $alias }) })
    if ($newAliases.Count -gt 0 -and $PSCmdlet.ShouldProcess($upn, "Add aliases $($newAliases -join ', ')")) {
        Set-Mailbox -Identity $upn -EmailAddresses @{ Add = @($newAliases | ForEach-Object { "smtp:$_" }) } -ErrorAction Stop
        $changes.Add('Aliases')
    }
    $currentForward = ([string]$mailbox.ForwardingSmtpAddress) -replace '^(?i)smtp:', ''
    if ($Definition.ForwardingSmtpAddress -and $currentForward -ine $Definition.ForwardingSmtpAddress -and
        $PSCmdlet.ShouldProcess($upn, "Forward to $($Definition.ForwardingSmtpAddress)")) {
        Set-Mailbox -Identity $upn -ForwardingSmtpAddress "smtp:$($Definition.ForwardingSmtpAddress)" -DeliverToMailboxAndForward ([bool]$DeliverToMailboxAndForward) -ErrorAction Stop
        $changes.Add('Forwarding')
    }
    if ($changes.Count -eq 0) { return 'NoChange' }
    return "Updated: $($changes -join ', ')"
}

function Invoke-UserProvisioning {
    <#
    .SYNOPSIS
        Creates or updates one user and returns a result object.
    .PARAMETER Definition
        User definition from Read-UserDefinition.
    .PARAMETER GroupCache
        Cache for Resolve-GroupId.
    .PARAMETER PasswordLength
        Length of generated passwords.
    .PARAMETER InitialPassword
        Optional fixed initial password.
    .PARAMETER MailboxSettings
        Apply Exchange Online settings.
    .PARAMETER DeliverToMailboxAndForward
        Keep a copy when forwarding.
    .PARAMETER Apply
        Make the changes; otherwise report Planned.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][object]$Definition,
        [Parameter(Mandatory)][hashtable]$GroupCache,
        [int]$PasswordLength = 16,
        [securestring]$InitialPassword,
        [switch]$MailboxSettings,
        [switch]$DeliverToMailboxAndForward,
        [switch]$Apply
    )

    $result = [pscustomobject][ordered]@{
        UserPrincipalName = $Definition.UserPrincipalName
        UserOutcome       = $null
        GroupsAdded       = 0
        GroupsExisting    = 0
        MailboxOutcome    = $null
        Errors            = $null
        TemporaryPassword = $null
    }
    $errors = New-Object System.Collections.Generic.List[string]

    if ($Definition.Problem) {
        $result.UserOutcome = 'Invalid'
        $result.Errors = "Line $($Definition.Line): $($Definition.Problem)"
        return $result
    }

    try {
        $user = @(Get-MgUser -Filter "userPrincipalName eq $(ConvertTo-ODataLiteral -Value $Definition.UserPrincipalName)" -Property Id, UserPrincipalName -ErrorAction Stop) | Select-Object -First 1
    }
    catch {
        $result.UserOutcome = 'Failed'
        $result.Errors = "Lookup failed: $($_.Exception.Message)"
        return $result
    }

    if ($user) {
        $result.UserOutcome = 'Exists'
    }
    elseif (-not $Apply) {
        $result.UserOutcome = 'Planned'
    }
    elseif ($PSCmdlet.ShouldProcess($Definition.UserPrincipalName, 'Create Entra ID user')) {
        $secret = if ($InitialPassword) { $InitialPassword } else { ConvertTo-ProtectedString -Text (Get-TemporaryPasswordText -Length $PasswordLength) }
        $create = @{
            UserPrincipalName = $Definition.UserPrincipalName
            DisplayName       = $Definition.DisplayName
            MailNickname      = $Definition.MailNickname
            AccountEnabled    = $true
            PasswordProfile   = @{ Password = (ConvertFrom-ProtectedString -Value $secret); ForceChangePasswordNextSignIn = $true }
            ErrorAction       = 'Stop'
        }
        if ($Definition.GivenName) { $create.GivenName = $Definition.GivenName }
        if ($Definition.Surname) { $create.Surname = $Definition.Surname }
        if ($Definition.UsageLocation) { $create.UsageLocation = $Definition.UsageLocation.ToUpperInvariant() }
        try {
            $user = New-MgUser @create
            $result.UserOutcome = 'Created'
            if (-not $InitialPassword) { $result.TemporaryPassword = $secret }
        }
        catch {
            $result.UserOutcome = 'Failed'
            $result.Errors = "Create failed: $($_.Exception.Message)"
            return $result
        }
        finally {
            $create.PasswordProfile.Password = $null
        }
    }
    else {
        $result.UserOutcome = 'WhatIf'
    }

    if ($user -and $Apply) {
        foreach ($groupName in $Definition.Groups) {
            try {
                $groupId = Resolve-GroupId -DisplayName $groupName -Cache $GroupCache
                if ($PSCmdlet.ShouldProcess($Definition.UserPrincipalName, "Add to group $groupName")) {
                    New-MgGroupMember -GroupId $groupId -DirectoryObjectId $user.Id -ErrorAction Stop
                    $result.GroupsAdded++
                }
            }
            catch {
                if ($_.Exception.Message -match 'already exist') { $result.GroupsExisting++ }
                else { $errors.Add("Group '$groupName': $($_.Exception.Message)") }
            }
        }

        if ($MailboxSettings) {
            try { $result.MailboxOutcome = Set-UserMailboxSetting -Definition $Definition -DeliverToMailboxAndForward:$DeliverToMailboxAndForward }
            catch { $result.MailboxOutcome = 'Failed'; $errors.Add("Mailbox: $($_.Exception.Message)") }
        }
    }
    if ($errors.Count -gt 0) { $result.Errors = $errors -join '; ' }
    $result
}

# ---------------------------------------------------------------- main
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if (-not (Get-MgContext)) {
        throw 'Not connected to Microsoft Graph. Run Connect-MgGraph -Scopes User.ReadWrite.All, Group.ReadWrite.All first.'
    }
    $mailboxSettings = -not $SkipMailboxSettings -and [bool](Get-Command -Name Get-EXOMailbox -ErrorAction SilentlyContinue)
    if (-not $SkipMailboxSettings -and -not $mailboxSettings) {
        Write-Warning 'Exchange Online is not connected; mailbox settings (aliases, forwarding) will be skipped.'
    }

    $cache = @{}
    $results = @(foreach ($definition in Read-UserDefinition -Path $CsvPath -Group $Group -UsageLocation $UsageLocation) {
            Invoke-UserProvisioning -Definition $definition -GroupCache $cache -PasswordLength $PasswordLength -InitialPassword $InitialPassword `
                -MailboxSettings:$mailboxSettings -DeliverToMailboxAndForward:$DeliverToMailboxAndForward -Apply:$Apply
        })
    if (-not $Apply) { Write-Verbose 'Preview only. Re-run with -Apply to create the users.' }
    if ($LogPath) {
        $results | Select-Object -Property * -ExcludeProperty TemporaryPassword | Export-Csv -Path $LogPath -NoTypeInformation -Encoding UTF8
    }
    $results
}
catch {
    throw "New-EntraUserFromCsv failed: $($_.Exception.Message)"
}
