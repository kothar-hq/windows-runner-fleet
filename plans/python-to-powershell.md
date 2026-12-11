# Replace all Python with PowerShell

## Goal

Remove every Python file and the whole Python toolchain (`uv`, `pytest`, `pyproject.toml`, `uv.lock`, `setup-python`) from this repository. Every check that ran in Python keeps its assertions and runs in PowerShell 7 and Pester 5, which the repository already needs for the module itself. Do not change `ModuleVersion` in `RunnerFleet.psd1`: a version change on `main` starts the release workflow ([OP-0003](../docs/adr/operational/OP-0003-releases-and-distribution.md)).

## Context

The Python in the repository today:

| File | What it does | Used by |
| --- | --- | --- |
| `scripts/validate-adrs.py` (3.5 KB) | Validates ADR file names, prefixes, `Date`, `Status`, and immutability on `main` | `.github/workflows/adr-governance.yml`, `make adr-validate`, `.claude/commands/lint.md`, `.claude/skills/adr-governance/SKILL.md`, the pull request template |
| `tests/test_compose_files.py` (16.7 KB) | 136 pytest cases (33 test functions) over `compose/*.yaml` and the source of `RunnerFleet.psm1` and `ci.yml` | the `pytest` job in `.github/workflows/ci.yml`, `make pytest` and `make test` |
| `pyproject.toml`, `uv.lock` | pytest 9.2.0 and PyYAML, pinned by uv | the two above |
| `.github/dependabot.yml` | an `uv` ecosystem entry | Dependabot |
| `.gitignore`, `.markdownlintignore` | `.venv/`, `__pycache__/`, `.pytest_cache/` | |
| `README.md`, `.claude/`, `.github/pull_request_template.md` | instructions that name `python3`, `uv` or pytest | people and agents |

`scripts/validate-adrs.py` came from the kothar-hq/repo-template. After this change this repository **diverges from the template** there: a later template sync of `validate-adrs.py`, `adr-governance.yml` and the `Makefile` must keep the PowerShell versions, or port the template's change into `scripts/Test-Adr.ps1`. The ADR numbering, categories and rules stay the template's. [PLT-0004](../docs/adr/platform/PLT-0004-the-repository-uses-powershell-only.md) records the decision so that a sync does not quietly bring Python back.

The module's own tests, `tests/RunnerFleet.Tests.ps1`, are Pester 5 and CI's `pester` job runs everything under `tests/`. The `pytest` job (ubuntu) checks the compose files' safety rules with PyYAML, which reads the `!override` and `!reset` merge tags as plain values.

## Decisions

### Parse YAML with the `powershell-yaml` module, pinned

PowerShell has no built-in YAML parser. Options:

1. **`powershell-yaml` 0.4.12**, a thin wrapper over YamlDotNet. MIT-licensed (cloudbase/powershell-yaml; YamlDotNet is MIT too). It is the widely used YAML module for PowerShell (maintained by Cloudbase Solutions) and installs from the PowerShell Gallery with `Install-PSResource -TrustRepository`, which ships with PowerShell 7.4. I checked it against the four compose files: it reads all of them, including the `!override` and `!reset` tags (ignored as unknown tags, so their values come back as plain values, like PyYAML's loader in the Python test). It does **not** resolve `<<:` merge keys, so the tests resolve them in a small helper, with YAML's rule: explicit keys win over merged ones, and a merge applies one level. The pinned version goes in `ci.yml` as `POWERSHELL_YAML_VERSION`, next to `PESTER_VERSION`.
2. **Compare `docker compose config --format json`.** Rejected. It needs a compose binary in every job (`Install-Compose` exists but downloads a binary and needs `FLEET_*` variables set), it resolves variables and drops the very things the tests check: the `${VAR:?}` required-variable syntax, the absence of defaults, the `!reset` and `!override` tags and the comments. It would test a different artifact.
3. **A hand-written YAML subset parser.** Rejected. The files use anchors, merge keys, flow sequences, plain scalars with colons and tags. A homemade parser would need its own tests and would drift from real YAML.
4. **Regex over the raw text only.** Rejected for the structural checks (service sets, volume types, networks), which are the point of the tests. Raw text is still used where the Python test used it (`${VAR:?` is present, no `${VAR:-` default, the tags are present).

`ci.yml` is also parsed (the Python test read `jobs.compose-e2e.steps`); `powershell-yaml` reads it, with the `on:` key staying a plain string. The `-Ordered` switch keeps keys in file order.

The tests fail with a clear message if the module is missing and never install it themselves. Developers install it once: `Install-PSResource powershell-yaml -Version 0.4.12 -TrustRepository`. Dependabot cannot track the PowerShell Gallery, so the version bump is manual, in `ci.yml`, like Pester's.

### One Pester test per pytest case, same assertions

Every pytest case becomes one Pester `It` with the same assertion. Parametrised tests become `-ForEach` data; the `TestRunner`, `TestRepoRunner` and `TestDiskProbe` classes become `Context` blocks per runner. PowerShell's `-eq`, `-match` and `-contains` ignore case, so the ported tests use the case-sensitive operators (`-ceq`, `-cmatch`, `-ccontains`) and `Should -BeExactly`, to keep Python's exactness. The counts must match: **136 before, 136 after** (the final PR body states the count Pester reports). PLT-0003's pull request (#13) merged first and added 5 pytest functions (24 cases: the warning level and RUNNER_COUNT for each of the 10 runner services, the same settings across a file's runners for 2 files, the CI runner's report, and `Get-FleetComposeEnvironment`), so the rebase ported them too: **160 before, 160 after**.

| pytest function | Cases | Pester block |
| --- | --- | --- |
| `test_fleet_has_the_cache_and_five_runners` | 1 | `compose.yaml` / fleet has the cache and five runners |
| `test_fleet_requires_the_owner_specific_settings` | 4 | per variable |
| `test_compose_files_name_no_owner` | 4 | per file |
| `TestRunner` (7 tests: isolation and pipe, no bind mounts, restarts and waits for the cache, token from the environment, cache address, name from the module, runner group) | 35 | per runner, per test |
| `test_cache_has_a_fixed_address_inside_the_fleet_subnet` | 1 | |
| `test_cache_has_a_healthcheck_on_healthz` | 1 | |
| `test_cache_keeps_its_folders_on_the_host` | 2 | per target |
| `test_nocache_override_drops_every_runners_cache_dependency` | 5 | per runner; also checks the `!reset` tag in the raw text, which the Python loader's `{"!reset": {}}` result encoded |
| `test_nocache_override_only_touches_runners` | 1 | |
| `test_ci_overrides_never_restart` | 2 | per service in `compose.ci.yaml` |
| `test_ci_cache_uses_throwaway_volumes_not_host_folders` | 1 | |
| `test_ci_runner_checks_connectivity_instead_of_registering` | 1 | |
| `test_ci_starts_only_runner1` | 1 | |
| `test_ci_test_uses_a_different_subnet_from_the_default_fleet` | 1 | |
| `test_ci_test_removes_stale_projects_before_starting` | 1 | |
| `test_ci_test_has_a_cleanup_only_mode_for_test_projects` | 1 | |
| `test_ci_test_cleanup_only_touches_test_projects` | 2 | per cleanup function |
| `test_compose_binary_is_pinned_by_version_and_sha256` | 1 | |
| `test_e2e_cleans_up_even_when_cancelled` | 1 | reads `ci.yml` |
| `test_e2e_project_names_differ_between_attempts` | 1 | reads `ci.yml` |
| `test_repo_runners_file_starts_only_runners` | 1 | |
| `test_repo_runners_join_the_fleet_network` | 1 | |
| `test_repo_runners_require_their_settings` | 5 | per variable |
| `TestRepoRunner` (5 tests) | 25 | per runner, per test |
| `test_set_runner_count_matches_every_runner_service_and_nothing_else` | 2 | per file |
| `test_set_runner_count_stops_through_the_draining_stop_function` | 1 | |
| `test_scaling_and_stopping_keep_to_the_configured_prefix` | 2 | per function |
| `TestDiskProbe` (2 tests, over 2 files and 5 runners) | 20 | per file, per runner, per test |
| `test_probe_is_a_named_volume_of_the_project` | 2 | per file |
| `test_ci_runner_checks_the_disk_probe` | 1 | |
| `test_start_and_scale_functions_check_the_disk` | 3 | per function |
| `test_disk_check_never_prunes_or_deletes` | 5 | per function |
| `test_module_never_prunes` | 1 | |
| **Total** | **136** | |

The helpers port too: `default()` (`${VAR:-x}` becomes `x`), `required()`, `_function()` (a function's source out of `RunnerFleet.psm1`, same regex), `_ps_default()`, `_code()` (comments stripped), and the IPv4 and CIDR checks, which PowerShell lacks (`[ipaddress]` parses; containment and overlap are a few lines of integer arithmetic).

### The ADR validator keeps its exact rules

`scripts/Test-Adr.ps1` ports `validate-adrs.py` rule for rule, with the same messages and exit codes (0 passed, 1 failed), the same patterns, categories and staged-files-first behaviour:

- the path must match `docs/adr/<category>/<PREFIX>-NNNN-kebab.md` (other files are ignored), and the prefix must belong to the category (`operational` `OP`, `business` `BIZ`, `product` `PRD`, `security` `SEC`, `platform` `PLT`, `data-governance` `DAT`);
- `**Date:** YYYY-MM-DD` must be present; `**Status:**` must be present;
- on a branch named `main`, status must be `Accepted` or `Superseded`;
- if the file exists at `HEAD`, the body (without `Status` and `Superseded by` lines, blank lines collapsed) must not change, and the status may only change to `Superseded`;
- with staged ADR files it checks the staged content only; otherwise every ADR under `docs/adr`.

It takes `-RepositoryRoot` (default: this repository), runs git through a process so output keeps its bytes, and writes its report to the output stream. `tests/Adr.Tests.ps1` builds throwaway git repositories (in the temp folder, never this checkout) and runs the script against passing and failing fixtures: one per rule, plus the exit codes. The name `Test-Adr` follows `Test-ComposeConfig.ps1`.

### CI and Makefile

- `ci.yml`: remove the `pytest` job and the `UV_*` variables; add `POWERSHELL_YAML_VERSION`; the `pester` job (windows-latest) installs `powershell-yaml` and runs everything under `tests/`, so the compose rules and the ADR tests run there. Update the `ci` aggregate job's `needs` (it is the only required status check, so no branch protection rule changes; `pytest` was not a required context by itself). The check name `pytest` disappears; the compose rules show up as Pester tests.
- `adr-governance.yml`: drop `setup-python`, run `./scripts/Test-Adr.ps1` with `shell: pwsh` (preinstalled on `ubuntu-latest`), and watch `scripts/Test-Adr.ps1` instead of the `.py` file.
- `Makefile`: `adr-validate` runs `pwsh -NoProfile -File scripts/Test-Adr.ps1`; the `pytest` target goes, `test` is `pester`.
- `.github/dependabot.yml`: remove the `uv` entry.
- Delete `scripts/validate-adrs.py`, `tests/test_compose_files.py`, `pyproject.toml`, `uv.lock`; remove the Python lines from `.gitignore` and `.markdownlintignore`.
- Docs: README (Development and Files), `CLAUDE.md` and `AGENTS.md` together (a "PowerShell only" rule), `.claude/commands/lint.md`, `.claude/skills/adr-governance/SKILL.md`, the pull request template, and the ADR index.

### ADR

[PLT-0004](../docs/adr/platform/PLT-0004-the-repository-uses-powershell-only.md), `Accepted`: the repository uses PowerShell only, with no Python toolchain.

## Plan

### Phase 1: plan and ADR

- [x] **author**: write this plan and PLT-0004, update the ADR index. Accept: `npx -y markdownlint-cli@0.50.0 --dot '**/*.md'` passes. (The Python validator fails on a Windows host before any change: it decodes `git show` output with the console code page and compares it with UTF-8 files, so the em dash in `**Supersedes:** —` differs. On Linux CI it passes. `Test-Adr.ps1` decodes git output as UTF-8 and has no such failure.)

### Phase 2: the ADR validator

- [x] **author**: write `scripts/Test-Adr.ps1` and `tests/Adr.Tests.ps1` (35 cases). Accept: Pester passes, with failing fixtures for each rule, and `./scripts/Test-Adr.ps1` prints `ADR validation passed` with exit code 0 on this branch.
- [x] **author**: point `adr-governance.yml`, the Makefile, `lint.md`, the ADR skill and the pull request template at it. Accept: no reference to `validate-adrs.py` remains.

### Phase 3: the compose rules

- [x] **author**: write `tests/ComposeFiles.Tests.ps1` and its helpers, `tests/ComposeFiles.Helpers.ps1`, porting every case. Accept: Pester reports 136 passing cases from this file, the same as pytest reported before; a deliberate edit to a compose file (for example a missing `isolation: process`) fails the matching test.
- [x] **author**: update `ci.yml`. Accept: `actionlint` is clean, the `ci` job's `needs` has no `pytest`, and the `pester` job installs `powershell-yaml` at the pinned version.

### Phase 4: remove Python

- [x] **author**: delete the Python files, `pyproject.toml`, `uv.lock` and the Dependabot `uv` entry; update README, `CLAUDE.md`, `AGENTS.md`, `.gitignore` and `.markdownlintignore`. Accept: `git grep -i -E 'python|pytest|uv run|uv\.lock|pyproject|setup-uv|venv'` finds only this plan, PLT-0004 and the "no Python" rule in `CLAUDE.md` and `AGENTS.md`.
- [x] **author**: run the analyzers. Accept: `./scripts/Invoke-ScriptAnalyzer.ps1` reports no findings; `Invoke-Pester -Path ./tests` passes; markdownlint passes.

### Phase 5: merge

- [ ] **reviewer**: review and squash-merge the pull request. Accept: `ci` is green on the head commit, and `ModuleVersion` is unchanged, so no release starts.

## Risks

- **A parallel pull request** (`feature/per-container-and-warn`) may add pytest cases to `tests/test_compose_files.py` or compose variables. This plan ports `main` at the time it started. Whichever pull request merges second must port or rebase the other's tests: a case added to the `.py` file after this merges has to be written as a Pester case in `tests/ComposeFiles.Tests.ps1`, and the deleted file will show as a modify/delete conflict.
- **`powershell-yaml` behaviour** on YAML features the files might use later (merge keys are not resolved; duplicate keys; YAML 1.1 booleans such as `yes` and `no`). The helper resolves merge keys, and a test that reads every compose file fails loudly when the parse breaks.
- **A third-party module in CI** is a supply-chain dependency. It is pinned to an exact version, and the job runs with `contents: read`; the tests only read files. Pester is installed the same way.
- **Case sensitivity**: a port that uses `-eq` instead of `-ceq` would pass strings Python rejected. The tests use the case-sensitive operators throughout.
- **Template drift**: the next sync from kothar-hq/repo-template can restore `validate-adrs.py`. PLT-0004 and the pull request note say not to.
- **Dropping the `pytest` check name**: anything that listed it as required would block merges. Only `ci` is required; check the branch protection rule before merging.

## Owners

- Author: the agent that opens the pull request.
- Reviewer: a repository maintainer.
