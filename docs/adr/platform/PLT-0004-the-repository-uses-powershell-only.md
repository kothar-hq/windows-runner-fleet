# PLT-0004: The repository uses PowerShell only

**Date:** 2026-12-11
**Status:** Accepted
**Supersedes:** —
**Superseded by:** —
**Amended by:** [OP-0006](../operational/OP-0006-the-shared-adr-governance-action-checks-adrs.md), as to the ADR validator

## Context

The module, its release script, the analyzer rules and `tests/RunnerFleet.Tests.ps1` are PowerShell 7. Two checks were Python: the ADR validator, `scripts/validate-adrs.py`, which came from kothar-hq/repo-template, and `tests/test_compose_files.py`, pytest cases over the compose files. They needed Python 3.14, `uv`, a lock file, `setup-uv` and `setup-python` steps, and a Dependabot `uv` entry, in a repository whose users and maintainers otherwise only need PowerShell and Docker. The Python version also had to be pinned by hand because the newest release had no PyYAML wheel.

## Decision

- **The repository uses PowerShell 7.4 or later only.** Scripts, tests, CI helpers and tooling are `.ps1`, `.psm1` or `.psd1` files, tested with Pester 5 and analyzed with PSScriptAnalyzer. No Python, no `uv`, no `pyproject.toml`, no `uv.lock`, no pip or `uv` Dependabot entries, no `setup-python` or `setup-uv` workflow steps.
- **YAML is read with the `powershell-yaml` module**, pinned to an exact version in `ci.yml`, in tests only. The module itself does not depend on it.
- **The ADR validator is `scripts/Test-Adr.ps1`**, with the template's rules and exit codes unchanged. This repository diverges from kothar-hq/repo-template on that file, on `adr-governance.yml` and on the `Makefile`; a template sync must keep the PowerShell versions or port its change into the script.
- **The old Python checks were ported case for case** to `tests/ComposeFiles.Tests.ps1` and `tests/Adr.Tests.ps1` (see [plans/python-to-powershell.md](../../../plans/python-to-powershell.md)).

## Alternatives Considered

### Keep the Python checks

- Pros: no work; stays in step with the template.
- Cons: a second toolchain to pin, lock, update and document; a Python version that has to be forced; contributors need it only to run two checks.
- Rejected because: the checks fit PowerShell and Pester, which every contributor already has.

### Compare `docker compose config` output instead of parsing YAML

- Pros: no third-party module.
- Cons: needs a compose binary and variables in every job, and the resolved output drops the required-variable syntax, defaults, tags and comments that the tests check.
- Rejected because: it tests a different artifact.

### Write a YAML parser

- Pros: no dependency.
- Cons: the files use anchors, merge keys, flow collections and tags; a homemade parser needs its own tests and drifts from YAML.
- Rejected because: a maintained, MIT-licensed module does it.

## Consequences

- Contributors need PowerShell 7.4, Pester 5 and PSScriptAnalyzer, and `powershell-yaml` to run the compose tests (`Install-PSResource powershell-yaml -Version 0.4.12 -TrustRepository`).
- Dependabot does not track PowerShell Gallery modules, so the `powershell-yaml` and Pester versions in `ci.yml` are bumped by hand.
- A new check is written in PowerShell. A pull request that adds Python files, or a pytest case to a branch that still has the old file, must port it.
- The `pytest` job is gone; the `pester` job runs the compose rules and the ADR tests, and the `ci` job still gates merges.
