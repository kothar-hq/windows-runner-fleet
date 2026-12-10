# PLT-0002: The fleet is configured per owner

**Date:** 2026-12-10
**Status:** Accepted
**Supersedes:** —
**Superseded by:** —

## Context

The module began as windows-nano-demos' fleet scripts and assumed that repository everywhere: owner, repository, runner names, labels, images, subnet, cache folder, Compose folder, Docker pipe. Other owners need the same thing with their own values ([windows-nano-demos ADR 0022](https://github.com/zippy1981/windows-nano-demos/blob/main/docs/adr/0022-the-runner-fleet-module-is-configured-per-owner.md)).

## Decision

- **A PowerShell data file (`.psd1`) configures a fleet.** `Import-PowerShellDataFile` reads it, so it takes comments and can't run code. The schema is fixed: an unknown key is an error.
- **Precedence, lowest first:** the module's generic defaults, the file (`-ConfigPath` or `RUNNER_FLEET_CONFIG`), environment variables (`FLEET_SUBNET` and the rest), then function parameters. `Get-FleetConfig` reports every problem at once; `Test-FleetConfig` returns them.
- **`GitHub.Scope` is `Repo` or `Org`**, and organization runners can join a runner group.
- **The compose files have no owner in them.** Owner-specific variables are required (`${VAR:?}`), so a raw `compose up` fails instead of guessing. The compose files ship inside the module.
- **`Prefix` bounds what the module touches** ([SEC-0001](../security/SEC-0001-security-model.md)).
- **Tokens are never configuration.** A key that looks like a secret is rejected.
- **The schema has a version**, `SchemaVersion`, so a release can refuse a file written for another schema ([OP-0003](../operational/OP-0003-releases-and-distribution.md)).

## Alternatives Considered

### JSON or YAML

- Pros: familiar.
- Cons: JSON has no comments; YAML needs a third-party module in PowerShell.
- Rejected because: a `.psd1` needs nothing extra and can't execute code.

### Parameters only

- Pros: no file.
- Cons: every call repeats a dozen settings.
- Rejected because: wrappers would hard-code them again.

### Generating the compose file

- Pros: no five-runner limit.
- Cons: the file is no longer reviewable or testable as it stands.
- Rejected because: the compose files' safety rules are tested as written.

## Consequences

- An owner keeps a small configuration file and thin wrappers in their own repository, as windows-nano-demos does.
- An environment variable left set in a shell overrides the file. `Get-FleetConfig` shows the effective settings.
