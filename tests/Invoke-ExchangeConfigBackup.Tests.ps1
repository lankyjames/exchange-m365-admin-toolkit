BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:ScriptPath = Join-Path $PSScriptRoot '..\scripts\exchange-onprem\Invoke-ExchangeConfigBackup.ps1'
    . (Get-ScriptFunctionBlock -Path $script:ScriptPath)
    $script:Files = @('FrontEnd\HttpProxy\owa\web.config', 'Bin\Example.exe.config', 'ClientAccess\Missing\web.config')
}

Describe 'Backup, compare and restore' {
    BeforeEach {
        $script:Install = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Backup = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        foreach ($relative in $script:Files[0..1]) {
            $path = Join-RelativePath -Base $script:Install -Relative $relative
            $null = New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force
            Set-Content -LiteralPath $path -Value "<configuration custom='$relative' />"
        }
    }

    It 'backs up existing files, reports missing ones and writes a manifest' {
        $rows = @(Backup-ConfigFile -InstallPath $script:Install -BackupPath $script:Backup -RelativePath $script:Files 3>$null)
        ($rows | Where-Object Outcome -EQ 'BackedUp').Count | Should -Be 2
        ($rows | Where-Object RelativePath -EQ 'ClientAccess\Missing\web.config').Outcome | Should -Be 'MissingCurrent'
        Test-Path (Join-RelativePath -Base $script:Backup -Relative $script:Files[0]) | Should -BeTrue
        Test-Path (Join-Path $script:Backup 'manifest.csv') | Should -BeTrue
    }

    It 'copies nothing under -WhatIf' {
        $rows = @(Backup-ConfigFile -InstallPath $script:Install -BackupPath $script:Backup -RelativePath $script:Files[0] -WhatIf)
        $rows[0].Outcome | Should -Be 'WhatIf'
        Test-Path $script:Backup | Should -BeFalse
    }

    It 'detects files changed after the backup (for example by an update)' {
        $null = Backup-ConfigFile -InstallPath $script:Install -BackupPath $script:Backup -RelativePath $script:Files 3>$null
        Set-Content -LiteralPath (Join-RelativePath -Base $script:Install -Relative $script:Files[0]) -Value '<configuration />'
        $states = Compare-ConfigFile -InstallPath $script:Install -BackupPath $script:Backup -RelativePath $script:Files
        ($states | Where-Object RelativePath -EQ $script:Files[0]).State | Should -Be 'Different'
        ($states | Where-Object RelativePath -EQ $script:Files[1]).State | Should -Be 'Same'
        ($states | Where-Object RelativePath -EQ $script:Files[2]).State | Should -Be 'MissingBackup'
    }

    It 'restores only changed files and keeps a safety copy of the current file' {
        $null = Backup-ConfigFile -InstallPath $script:Install -BackupPath $script:Backup -RelativePath $script:Files 3>$null
        $target = Join-RelativePath -Base $script:Install -Relative $script:Files[0]
        Set-Content -LiteralPath $target -Value '<configuration updated="true" />'
        $results = @(Restore-ConfigFile -InstallPath $script:Install -BackupPath $script:Backup -RelativePath $script:Files -Timestamp 'T1' -Apply -Confirm:$false)
        ($results | Where-Object RelativePath -EQ $script:Files[0]).Outcome | Should -Be 'Restored'
        ($results | Where-Object RelativePath -EQ $script:Files[1]).Outcome | Should -Be 'SkippedUnchanged'
        ($results | Where-Object RelativePath -EQ $script:Files[2]).Outcome | Should -Be 'SkippedNoBackup'
        Get-Content -LiteralPath $target | Should -Match 'custom='
        Get-Content -LiteralPath "$target.pre-restore-T1" | Should -Match 'updated="true"'
    }

    It 'only previews a restore without -Apply' {
        $null = Backup-ConfigFile -InstallPath $script:Install -BackupPath $script:Backup -RelativePath $script:Files 3>$null
        $target = Join-RelativePath -Base $script:Install -Relative $script:Files[0]
        Set-Content -LiteralPath $target -Value '<configuration updated="true" />'
        $results = @(Restore-ConfigFile -InstallPath $script:Install -BackupPath $script:Backup -RelativePath $script:Files -Timestamp 'T2')
        ($results | Where-Object RelativePath -EQ $script:Files[0]).Outcome | Should -Be 'Planned'
        Get-Content -LiteralPath $target | Should -Match 'updated="true"'
        Test-Path -LiteralPath "$target.pre-restore-T2" | Should -BeFalse
    }

    It 'never touches a current file when its backup is missing' {
        $target = Join-RelativePath -Base $script:Install -Relative $script:Files[0]
        $null = New-Item -ItemType Directory -Path $script:Backup -Force
        $results = @(Restore-ConfigFile -InstallPath $script:Install -BackupPath $script:Backup -RelativePath $script:Files[0] -Apply -Confirm:$false)
        $results[0].Outcome | Should -Be 'SkippedNoBackup'
        Test-Path -LiteralPath $target | Should -BeTrue
    }
}
