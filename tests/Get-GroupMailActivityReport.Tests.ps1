BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:ScriptPath = Join-Path $PSScriptRoot '..\scripts\exchange-onprem\Get-GroupMailActivityReport.ps1'
    Add-CommandStub -Name Get-Recipient -Parameter Identity
    . (Get-ScriptFunctionBlock -Path $script:ScriptPath)

    function Get-TrackingEvent {
        param($MessageId, $Timestamp, $Server = 'EX01', $InternalId = 1)
        [pscustomobject]@{ MessageId = $MessageId; Timestamp = [datetime]$Timestamp; ServerHostname = $Server; InternalMessageId = $InternalId }
    }
}

Describe 'Read-GroupNameCsv' {
    It 'returns trimmed, unique, non-empty names' {
        $path = Join-Path $TestDrive 'groups.csv'
        "Name`n All Staff `n`nProject X`nall staff`n""Finance, Reporting""" | Set-Content -Path $path
        $names = @(Read-GroupNameCsv -Path $path -Column 'Name')
        $names | Should -Be @('All Staff', 'Project X', 'Finance, Reporting')
    }
    It 'throws a clear error when the column is missing' {
        $path = Join-Path $TestDrive 'wrong.csv'
        "GroupName`nAll Staff" | Set-Content -Path $path
        { Read-GroupNameCsv -Path $path -Column 'Name' } | Should -Throw "*Column 'Name' not found*"
    }
}

Describe 'Add-TrackingEvent (aggregation)' {
    It 'counts unique messages across servers and keeps the latest timestamp' {
        $stats = @{}
        Add-TrackingEvent -Stats $stats -Address 'Group@Contoso.com' -TrackingEvent @(
            (Get-TrackingEvent -MessageId '<m1@contoso.com>' -Timestamp '2026-01-01T10:00:00'),
            (Get-TrackingEvent -MessageId '<m2@contoso.com>' -Timestamp '2026-01-03T09:00:00')
        )
        Add-TrackingEvent -Stats $stats -Address 'group@contoso.com' -TrackingEvent @(
            (Get-TrackingEvent -MessageId '<m1@contoso.com>' -Timestamp '2026-01-01T10:00:05' -Server 'EX02'),
            (Get-TrackingEvent -MessageId '<m3@contoso.com>' -Timestamp '2026-01-02T08:00:00' -Server 'EX02')
        )
        $stats.Keys | Should -Be @('group@contoso.com')
        $stats['group@contoso.com'].MessageKeys.Count | Should -Be 3
        $stats['group@contoso.com'].LastReceived | Should -Be ([datetime]'2026-01-03T09:00:00')
    }

    It 'falls back to server and internal id when MessageId is empty' {
        $stats = @{}
        Add-TrackingEvent -Stats $stats -Address 'g@contoso.com' -TrackingEvent @(
            (Get-TrackingEvent -MessageId '' -Timestamp '2026-01-01' -Server 'EX01' -InternalId 10),
            (Get-TrackingEvent -MessageId '' -Timestamp '2026-01-01' -Server 'EX02' -InternalId 10)
        )
        $stats['g@contoso.com'].MessageKeys.Count | Should -Be 2
    }

    It 'creates an empty entry when there are no events' {
        $stats = @{}
        Add-TrackingEvent -Stats $stats -Address 'quiet@contoso.com' -TrackingEvent @()
        $stats['quiet@contoso.com'].MessageKeys.Count | Should -Be 0
        $stats['quiet@contoso.com'].LastReceived | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-GroupRecipient' {
    It 'returns the lower-case primary SMTP address' {
        Mock Get-Recipient { [pscustomobject]@{ DisplayName = 'All Staff'; PrimarySmtpAddress = 'All.Staff@Contoso.com'; RecipientTypeDetails = 'MailUniversalDistributionGroup' } }
        $group = Resolve-GroupRecipient -Name 'All Staff'
        $group.PrimarySmtp | Should -Be 'all.staff@contoso.com'
        $group.Resolved | Should -BeTrue
    }
    It 'records the error when the group does not exist' {
        Mock Get-Recipient { throw "couldn't be found" }
        $group = Resolve-GroupRecipient -Name 'Missing'
        $group.Resolved | Should -BeFalse
        $group.ResolveError | Should -Match "couldn't be found"
    }
}

Describe 'ConvertTo-GroupActivityRecord' {
    BeforeAll {
        $script:Start = [datetime]'2026-01-01'
        $script:End = [datetime]'2026-01-31'
    }
    It 'reports activity, count and last timestamp' {
        $stats = @{}
        Add-TrackingEvent -Stats $stats -Address 'g@contoso.com' -TrackingEvent @((Get-TrackingEvent -MessageId 'a' -Timestamp '2026-01-05'))
        $group = [pscustomobject]@{ InputName = 'G'; DisplayName = 'G'; RecipientType = 'MailUniversalDistributionGroup'; PrimarySmtp = 'g@contoso.com'; Resolved = $true; ResolveError = $null }
        $row = ConvertTo-GroupActivityRecord -Group $group -Stats $stats -Start $script:Start -End $script:End
        $row.HasActivity | Should -BeTrue
        $row.UniqueMessageCount | Should -Be 1
        $row.LastMessageTimestamp | Should -Be ([datetime]'2026-01-05')
        $row.WindowStart | Should -Be $script:Start
    }
    It 'reports zero for unresolved groups and includes query errors' {
        $group = [pscustomobject]@{ InputName = 'X'; DisplayName = $null; RecipientType = $null; PrimarySmtp = $null; Resolved = $false; ResolveError = 'not found' }
        $row = ConvertTo-GroupActivityRecord -Group $group -Stats @{} -Start $script:Start -End $script:End
        $row.HasActivity | Should -BeFalse
        $row.UniqueMessageCount | Should -Be 0

        $group2 = [pscustomobject]@{ InputName = 'Y'; DisplayName = 'Y'; RecipientType = 'x'; PrimarySmtp = 'y@contoso.com'; Resolved = $true; ResolveError = $null }
        $row2 = ConvertTo-GroupActivityRecord -Group $group2 -Stats @{} -QueryError @{ 'y@contoso.com' = @('EX01: RPC error') } -Start $script:Start -End $script:End
        $row2.QueryErrors | Should -Be 'EX01: RPC error'
    }
}

Describe 'Get-GroupMailActivityReport.ps1 end to end (stubbed Exchange)' {
    BeforeAll {
        Add-CommandStub -Name Get-TransportService
        Add-CommandStub -Name Get-MessageTrackingLog -Parameter Server, Start, End, EventId, Recipients, ResultSize
    }
    It 'merges both transport servers and lists unused groups first' {
        Mock Get-TransportService { @([pscustomobject]@{ Name = 'EX01' }, [pscustomobject]@{ Name = 'EX02' }) }
        Mock Get-Recipient { [pscustomobject]@{ DisplayName = $Identity; PrimarySmtpAddress = "$($Identity.Replace(' ', '.'))@contoso.com"; RecipientTypeDetails = 'MailUniversalDistributionGroup' } }
        Mock Get-MessageTrackingLog { @((Get-TrackingEvent -MessageId '<same@contoso.com>' -Timestamp '2026-01-02' -Server $Server)) } -ParameterFilter { $Recipients -eq 'busy@contoso.com' }
        Mock Get-MessageTrackingLog { @() } -ParameterFilter { $Recipients -eq 'quiet@contoso.com' }
        $report = @(& $script:ScriptPath -Identity 'busy', 'quiet' -DaysBack 10)
        $report[0].PrimarySmtpAddress | Should -Be 'quiet@contoso.com'
        $report[0].HasActivity | Should -BeFalse
        $report[1].UniqueMessageCount | Should -Be 1
        Should -Invoke Get-MessageTrackingLog -Times 4 -ParameterFilter { $EventId -eq 'RECEIVE' -and $ResultSize -eq 'Unlimited' }
    }
}
