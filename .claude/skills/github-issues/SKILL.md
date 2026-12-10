---
name: github-issues
description: Create and manage GitHub issues, subissues, dependencies, labels, and PR links. Use when filing/updating/tracking work.
---

# GitHub issues

Use `gh` CLI. Prefer issue templates.

## Create

- Choose template: bug/feature/task/adr.
- Include acceptance criteria and ADR-required signal.
- Add labels, assignee, milestone/project as needed.
- Link dependencies: blocked by / blocking / related.

## Subissues

- Break large issues into subissues with clear owners and acceptance checks.
- Keep parent issue as status rollup; close only when subissues done.

## PRs

- Use `Closes #ID`.
- Include ADR impact, tests, risk/rollback in PR body.
