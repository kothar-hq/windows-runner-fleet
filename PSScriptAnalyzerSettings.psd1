# PSScriptAnalyzer settings for every PowerShell file in this repository. CI runs them through
# scripts/Invoke-ScriptAnalyzer.ps1 (the lint job in .github/workflows/ci.yml). VS Code's PowerShell extension also
# picks this file up from the repository root. The rules came from zippy1981/windows-nano-demos with the module.
@{
    Severity            = @('Error', 'Warning')
    IncludeDefaultRules = $true
    # Every script has [CmdletBinding()] and comment-based help
    CustomRulePath      = @('./tools/psscriptanalyzer/RepoRules.psm1')
    ExcludeRules        = @(
        # CI helpers write progress to the CI log on purpose
        'PSAvoidUsingWriteHost'
    )
}
