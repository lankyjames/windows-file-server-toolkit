@{
    # Run all default rules at Error and Warning severity, plus selected extra rules.
    Severity     = @('Error', 'Warning')
    IncludeDefaultRules = $true
    ExcludeRules = @()
    Rules        = @{
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('5.1', '7.4')
        }
        PSAvoidUsingCmdletAliases = @{ Enable = $true }
    }
}
