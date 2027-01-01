# OP-0006: The shared adr-governance action checks the ADRs

**Date:** 2027-01-01
**Status:** Accepted
**Supersedes:** —
**Superseded by:** —

## Context

`scripts/Test-Adr.ps1` was a PowerShell port of the validator in kothar-hq/repo-template, and another repository had its own copy of it. The copies have drifted apart. A check that compares an ADR with `HEAD` also can't see a committed edit in CI. [kothar-hq/adr-governance](https://github.com/kothar-hq/adr-governance) holds one set of ADR rules, with a tested check, for any repository.

## Decision

The `adr-governance.yml` workflow runs the kothar-hq/adr-governance action, pinned to a release's commit. Its [PLT-0001](https://github.com/kothar-hq/adr-governance/blob/v1.0.0/docs/adr/platform/PLT-0001-shared-adr-rules.md) has the rules. In short:

- `Proposed` is for a branch. On `main` an ADR is `Accepted`, which means the decision is made and not that the work is finished, or `Superseded`.
- An accepted ADR is frozen, except for its `Status`, `Superseded by` and `Amended by` lines.
- The index lists every ADR with its status.

This repository keeps no ADR validator of its own.

## Alternatives Considered

### A validator in this repository

- Pros: no dependency on another repository.
- Cons: every copy needs its own fixes and tests, and the copies drift apart.
- Rejected because: the rules are the same everywhere, so one check can serve them all.

## Consequences

- The rules are maintained in one place. A change to them arrives as a Dependabot pull request that updates the pinned version.
- An accepted ADR can't be amended in place any more. Even a small change needs a new ADR.
- A pull request into `main` fails while it contains a `Proposed` ADR, or one that is missing from the index.
