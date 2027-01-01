# OP-0001: Record architecture decisions

**Date:** 2026-11-25
**Status:** Accepted
**Supersedes:** —
**Superseded by:** —

## Context

We need a durable, reviewable way to record decisions that shape repositories
created from this template. Without a record, rationale is lost and future
contributors repeat analysis or unknowingly violate constraints.

## Decision

This sentence rewrites an accepted decision.

We will record significant decisions as categorized Markdown ADRs under
`docs/adr/`, numbered sequentially per category (`OP-0001`, `BIZ-0001`, etc.).
The index at `docs/adr/README.md` is updated in the same change as every ADR
addition or status change. Accepted ADR bodies on `main` are immutable; decisions
are reversed by supersession.

## Alternatives Considered

### No formal record

- Pros: fast to start.
- Cons: loses rationale and creates drift.
- Rejected because: template repos need durable conventions.

### Single uncategorized ADR directory

- Pros: simple.
- Cons: mixes operational, security, business, and platform concerns.
- Rejected because: categories improve discoverability and reuse.

## Consequences

- Decisions are discoverable and reviewable in PRs.
- Contributors must supersede accepted ADRs instead of editing them.
- ADR governance requires validation in CI/pre-commit.
