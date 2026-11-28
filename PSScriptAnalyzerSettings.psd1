@{
    # Run all default rules at Error and Warning severity.
    Severity     = @('Error', 'Warning')

    ExcludeRules = @()

    Rules        = @{
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('5.1', '7.4')
        }
    }
}
