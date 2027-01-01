<#
.SYNOPSIS
Pester tests for scripts/Test-Adr.ps1, the ADR validator.
.DESCRIPTION
Builds throwaway git repositories in the temp folder, never this checkout, and runs the validator against passing and
failing ADRs: one fixture for each rule, the staged-files mode, and the exit codes. Needs git.
.EXAMPLE
Invoke-Pester -Path ./tests/Adr.Tests.ps1
#>
[CmdletBinding()]
param()

BeforeAll {
    $script:validator = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/Test-Adr.ps1'
    $script:workRoot = Join-Path ([IO.Path]::GetTempPath()) "adr-tests-$([guid]::NewGuid().ToString('n'))"
    New-Item -ItemType Directory -Path $script:workRoot | Out-Null

    function script:Invoke-TestGit([string]$Repository, [string[]]$Argument) {
        $output = git -C $Repository -c user.name=tests -c user.email=tests@example.invalid -c commit.gpgsign=false @Argument 2>&1
        if ($LASTEXITCODE) { throw "git $($Argument -join ' ') failed: $output" }
    }

    # An ADR's text. $Status and $Date can be $null to leave the line out.
    function script:New-AdrText([string]$Title = 'Something', [string]$Status = 'Accepted', [string]$Date = '2026-12-11', [string]$Extra = '') {
        $lines = @("# PLT-0001: $Title", '')
        if ($Date) { $lines += "**Date:** $Date" }
        if ($Status) { $lines += "**Status:** $Status" }
        $dash = [char]0x2014 # an em dash, as the ADR template has it
        $lines += "**Supersedes:** $dash", "**Superseded by:** $dash", '', '## Context', '', "Why. $Extra", ''
        $lines -join "`n"
    }

    function script:Write-TestFile([string]$Repository, [string]$RelativePath, [string]$Text) {
        $path = Join-Path $Repository $RelativePath
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
        [IO.File]::WriteAllText($path, $Text, [Text.UTF8Encoding]::new($false))
    }

    # A repository on branch $Branch with a committed, valid ADR (PLT-0001) and an index that the validator ignores.
    function script:New-AdrRepository([string]$Branch = 'main') {
        $repository = Join-Path $script:workRoot ([guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Path $repository | Out-Null
        script:Invoke-TestGit $repository @('init', '--quiet', '--initial-branch', 'main')
        script:Invoke-TestGit $repository @('config', 'core.autocrlf', 'false')
        script:Write-TestFile $repository 'docs/adr/README.md' "# Index`n"
        script:Write-TestFile $repository 'docs/adr/platform/PLT-0001-something.md' (script:New-AdrText)
        script:Invoke-TestGit $repository @('add', '--all')
        script:Invoke-TestGit $repository @('commit', '--quiet', '--message', 'start')
        if ($Branch -ne 'main') { script:Invoke-TestGit $repository @('switch', '--quiet', '--create', $Branch) }
        $repository
    }

    # Runs the validator and returns its exit code and output lines. $TargetBranch is always passed, so the fixtures
    # don't pick up GITHUB_BASE_REF from the pull request that CI is testing.
    function script:Invoke-Validator([string]$Repository, [string]$TargetBranch = '') {
        $output = @(& $script:validator -RepositoryRoot $Repository -TargetBranch $TargetBranch 2>&1 | ForEach-Object { "$_" })
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output; Text = $output -join "`n" }
    }
}

AfterAll {
    if ($script:workRoot -and (Test-Path -LiteralPath $script:workRoot)) {
        # git marks object files read-only
        Get-ChildItem -LiteralPath $script:workRoot -Recurse -Force -File | ForEach-Object { $_.IsReadOnly = $false }
        Remove-Item -LiteralPath $script:workRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'Test-Adr.ps1' {
    Context 'a valid repository' {
        It 'passes with exit code 0 and says so' {
            $result = script:Invoke-Validator (script:New-AdrRepository)
            $result.ExitCode | Should -Be 0
            $result.Output | Should -Be @('ADR validation passed')
        }

        It 'ignores files under docs/adr whose names are not ADR names' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/notes.md' "no date, no status`n"
            script:Write-TestFile $repository 'docs/adr/templates/platform.md' "# PLT-NNNN`n"
            script:Write-TestFile $repository 'docs/adr/sideways/PLT-0002-other.md' "no date, no status`n"
            (script:Invoke-Validator $repository).ExitCode | Should -Be 0
        }

        It 'passes a repository with no docs/adr folder' {
            $repository = Join-Path $script:workRoot ([guid]::NewGuid().ToString('n'))
            New-Item -ItemType Directory -Path $repository | Out-Null
            script:Invoke-TestGit $repository @('init', '--quiet', '--initial-branch', 'main')
            (script:Invoke-Validator $repository).ExitCode | Should -Be 0
        }

        It 'refuses a folder that does not exist' {
            { & $script:validator -RepositoryRoot (Join-Path $script:workRoot 'missing') } | Should -Throw
        }
    }

    Context 'file name and category' {
        It 'fails a prefix that does not belong to the category' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/security/PLT-0002-wrong-folder.md' (script:New-AdrText)
            $result = script:Invoke-Validator $repository
            $result.ExitCode | Should -Be 1
            $result.Output[0] | Should -Be 'ADR validation failed:'
            $result.Output | Should -Contain '- docs/adr/security/PLT-0002-wrong-folder.md: prefix PLT does not match category security/SEC'
        }

        It 'accepts every category with its prefix' -ForEach @(
            @{ Category = 'operational'; Prefix = 'OP' }
            @{ Category = 'business'; Prefix = 'BIZ' }
            @{ Category = 'product'; Prefix = 'PRD' }
            @{ Category = 'security'; Prefix = 'SEC' }
            @{ Category = 'platform'; Prefix = 'PLT' }
            @{ Category = 'data-governance'; Prefix = 'DAT' }
        ) {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository "docs/adr/$Category/$Prefix-0009-fine.md" (script:New-AdrText)
            (script:Invoke-Validator $repository).ExitCode | Should -Be 0
        }

        It 'ignores a lower-case prefix, because the name pattern is case-sensitive' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/plt-0002-lower.md' "nothing`n"
            (script:Invoke-Validator $repository).ExitCode | Should -Be 0
        }
    }

    Context 'Date and Status lines' {
        It 'fails an ADR without a date' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-no-date.md' (script:New-AdrText -Date '')
            $result = script:Invoke-Validator $repository
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Contain "- docs/adr/platform/PLT-0002-no-date.md: missing '**Date:** YYYY-MM-DD'"
        }

        It 'fails a date that is not YYYY-MM-DD' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-bad-date.md' (script:New-AdrText -Date '11 Dec 2026')
            (script:Invoke-Validator $repository).Output | Should -Contain "- docs/adr/platform/PLT-0002-bad-date.md: missing '**Date:** YYYY-MM-DD'"
        }

        It 'fails an ADR without a status, and reports nothing more about it' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-no-status.md' (script:New-AdrText -Status '')
            $result = script:Invoke-Validator $repository
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Be @('ADR validation failed:', "- docs/adr/platform/PLT-0002-no-status.md: missing '**Status:**'")
        }

        It 'reports every problem of every file' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-no-date.md' (script:New-AdrText -Date '')
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0003-no-status.md' (script:New-AdrText -Status '')
            $result = script:Invoke-Validator $repository
            $result.Output.Count | Should -Be 3
        }

        It 'reads Windows line endings' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-crlf.md' ((script:New-AdrText) -replace "`n", "`r`n")
            (script:Invoke-Validator $repository).ExitCode | Should -Be 0
        }
    }

    Context 'status on main' {
        It 'passes <Status> on main' -ForEach @(
            @{ Status = 'Accepted' }
            @{ Status = 'Superseded' }
            @{ Status = 'accepted' }
        ) {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-new.md' (script:New-AdrText -Status $Status)
            (script:Invoke-Validator $repository).ExitCode | Should -Be 0
        }

        It 'fails <Status> on main' -ForEach @(
            @{ Status = 'Proposed' }
            @{ Status = 'Draft' }
        ) {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-new.md' (script:New-AdrText -Status $Status)
            $result = script:Invoke-Validator $repository
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Contain "- docs/adr/platform/PLT-0002-new.md: on main status must be Accepted or Superseded (got '$Status')"
        }

        It 'allows Proposed on a branch other than main' {
            $repository = script:New-AdrRepository -Branch 'feature'
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-new.md' (script:New-AdrText -Status 'Proposed')
            (script:Invoke-Validator $repository).ExitCode | Should -Be 0
        }

        It 'allows Proposed on a detached HEAD with no target branch' {
            $repository = script:New-AdrRepository
            script:Invoke-TestGit $repository @('checkout', '--quiet', '--detach')
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-new.md' (script:New-AdrText -Status 'Proposed')
            (script:Invoke-Validator $repository).ExitCode | Should -Be 0
        }
    }

    Context 'status in a pull request' {
        BeforeEach {
            # A pull request checkout is a detached HEAD with the ADR committed
            $script:pullRequest = script:New-AdrRepository -Branch 'feature'
            script:Write-TestFile $script:pullRequest 'docs/adr/platform/PLT-0002-new.md' (script:New-AdrText -Status 'Proposed')
            script:Invoke-TestGit $script:pullRequest @('add', '--all')
            script:Invoke-TestGit $script:pullRequest @('commit', '--quiet', '--message', 'propose')
            script:Invoke-TestGit $script:pullRequest @('checkout', '--quiet', '--detach')
        }

        It 'fails Proposed in a pull request into main' {
            $result = script:Invoke-Validator $script:pullRequest -TargetBranch 'main'
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Be @('ADR validation failed:', "- docs/adr/platform/PLT-0002-new.md: status must be Accepted or Superseded before merging into main (got 'Proposed')")
        }

        It 'allows Proposed in a pull request into another branch, as in a stack' {
            (script:Invoke-Validator $script:pullRequest -TargetBranch 'feature').ExitCode | Should -Be 0
        }

        It 'passes Accepted in a pull request into main' {
            (script:Invoke-Validator (script:New-AdrRepository -Branch 'feature') -TargetBranch 'main').ExitCode | Should -Be 0
        }

        It 'reads the target branch from GITHUB_BASE_REF by default' {
            $before = $env:GITHUB_BASE_REF
            try {
                $env:GITHUB_BASE_REF = 'main'
                $output = @(& $script:validator -RepositoryRoot $script:pullRequest)
                $LASTEXITCODE | Should -Be 1
                $output[1] | Should -BeLike '*before merging into main*'
            }
            finally { $env:GITHUB_BASE_REF = $before }
        }
    }

    Context 'immutability of an ADR that exists at HEAD' {
        It 'fails a changed body' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0001-something.md' (script:New-AdrText -Extra 'Quietly rewritten.')
            $result = script:Invoke-Validator $repository
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Contain '- docs/adr/platform/PLT-0001-something.md: ADR body is immutable on main/history; only Status/Superseded by may change'
        }

        It 'fails a changed title' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0001-something.md' (script:New-AdrText -Title 'Renamed')
            (script:Invoke-Validator $repository).ExitCode | Should -Be 1
        }

        It 'allows a change to Superseded with a Superseded by line' {
            $repository = script:New-AdrRepository
            $text = (script:New-AdrText -Status 'Superseded') -replace '\*\*Superseded by:\*\* \u2014', '**Superseded by:** [PLT-0002](PLT-0002-new.md)'
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0001-something.md' $text
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-new.md' (script:New-AdrText -Title 'New')
            $result = script:Invoke-Validator $repository
            $result.Output | Should -Be @('ADR validation passed')
            $result.ExitCode | Should -Be 0
        }

        It 'ignores extra blank lines in the body' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0001-something.md' ((script:New-AdrText) -replace '## Context', "`n`n## Context")
            (script:Invoke-Validator $repository).ExitCode | Should -Be 0
        }

        It 'fails a status that changes to anything but Superseded' {
            $repository = script:New-AdrRepository -Branch 'feature'
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0001-something.md' (script:New-AdrText -Status 'Proposed')
            $result = script:Invoke-Validator $repository
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Contain '- docs/adr/platform/PLT-0001-something.md: existing ADR status may only change to Superseded'
        }

        It 'does not apply to a file that is new' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-new.md' (script:New-AdrText -Title 'Anything goes')
            (script:Invoke-Validator $repository).ExitCode | Should -Be 0
        }
    }

    Context 'staged files' {
        It 'checks only the staged ADRs when any are staged' {
            $repository = script:New-AdrRepository
            # An unstaged problem the staged run must not see
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0003-unstaged-bad.md' (script:New-AdrText -Status '')
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-staged-good.md' (script:New-AdrText -Title 'Good')
            script:Invoke-TestGit $repository @('add', 'docs/adr/platform/PLT-0002-staged-good.md')
            $result = script:Invoke-Validator $repository
            $result.ExitCode | Should -Be 0
            $result.Output | Should -Be @('ADR validation passed')
        }

        It 'checks the staged content, not the working tree' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-new.md' (script:New-AdrText -Date '')
            script:Invoke-TestGit $repository @('add', 'docs/adr/platform/PLT-0002-new.md')
            # Fix it in the working tree only
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0002-new.md' (script:New-AdrText)
            $result = script:Invoke-Validator $repository
            $result.ExitCode | Should -Be 1
            $result.Output | Should -Contain "- docs/adr/platform/PLT-0002-new.md: missing '**Date:** YYYY-MM-DD'"
        }

        It 'fails a staged change to an existing body' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0001-something.md' (script:New-AdrText -Extra 'Rewritten.')
            script:Invoke-TestGit $repository @('add', 'docs/adr/platform/PLT-0001-something.md')
            (script:Invoke-Validator $repository).ExitCode | Should -Be 1
        }

        It 'ignores a staged file that is not an ADR' {
            $repository = script:New-AdrRepository
            script:Write-TestFile $repository 'docs/adr/platform/PLT-0003-unstaged-bad.md' (script:New-AdrText -Status '')
            script:Write-TestFile $repository 'notes.md' "hello`n"
            script:Invoke-TestGit $repository @('add', 'notes.md')
            # Nothing staged is an ADR, so the whole tree is checked
            (script:Invoke-Validator $repository).ExitCode | Should -Be 1
        }
    }

    Context 'this repository' {
        It 'passes its own ADRs' {
            $repositoryRoot = Split-Path -Parent $PSScriptRoot
            $result = script:Invoke-Validator $repositoryRoot -TargetBranch $env:GITHUB_BASE_REF
            $result.ExitCode | Should -Be 0 -Because "Test-Adr.ps1 reported:`n$($result.Text)`n"
        }
    }
}
