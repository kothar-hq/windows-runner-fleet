# OP-0003: Releases and distribution

**Date:** 2026-12-10
**Status:** Accepted
**Supersedes:** —
**Superseded by:** —

## Context

The module runs as an administrator with the Docker pipe, so whoever can change the copy a host imports controls that host. windows-nano-demos, where it came from, needs a way to run a known version; outside owners need a way to install it at all. `kothar-hq/host-container-capabilities` already releases a package when a merged pull request changes its version.

## Decision

- **Versions are SemVer, from `ModuleVersion` in `RunnerFleet.psd1`.** The module stays on 0.x until the configuration schema is stable. The schema has its own `SchemaVersion`; a breaking change to it is a new major version (a new minor one while on 0.x), and `Get-FleetConfig` refuses a file written for a schema it doesn't read.
- **A release is a merged pull request that changes `ModuleVersion`.** `.github/workflows/release.yml` notices that `vX.Y.Z` doesn't exist yet, runs the tests, builds `RunnerFleet-X.Y.Z.zip` (a `RunnerFleet/` folder with the manifest, module, compose files, README, LICENSE and CHANGELOG) and `SHA256SUMS`, and creates the tag and the GitHub release with the changelog's section as notes.
- **Owners who run it from a script pin a version and its SHA-256**, and check the zip before importing it. windows-nano-demos does this with `ci/runner-fleet/Install-RunnerFleet.ps1`, the same pattern it uses for `docker-compose.exe`.
- **The PowerShell Gallery comes later.** The release workflow has a Gallery job, but it only runs when the repository variable `PSGALLERY_PUBLISH` is `true`, from a `release` environment that needs the owner's approval and holds `PSGALLERY_API_KEY`. Until the Gallery account's owner is decided, it stays off.
- **`CHANGELOG.md` records every version**, and the release fails if it has no section for the version.

## Alternatives Considered

### Git submodule in each consumer

- Pros: no release process.
- Cons: every clone, worktree and CI checkout needs `--recurse-submodules`; it pins a commit, not a release.
- Rejected because: it breaks the worktree workflow and gives no checksum.

### PowerShell Gallery only

- Pros: `Install-PSResource RunnerFleet`.
- Cons: packages aren't signed, and a consumer trusts whatever the account publishes.
- Rejected because: a pinned hash is a stronger guarantee for a module with administrator rights. The Gallery is added for convenience, not instead.

### Tag by hand

- Pros: simple.
- Cons: tags drift from the manifest and the changelog.
- Rejected because: the version in the manifest is the single source.

## Consequences

- Releasing is a reviewed pull request; nobody pushes tags.
- While the repository is private, release assets need a token to download, so consumers can only switch to the pinned release once it is public.
- Packages aren't Authenticode-signed yet; the pinned SHA-256 is the integrity check.
