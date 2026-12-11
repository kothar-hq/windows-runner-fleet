# AGENTS

This repository is Claude-first and multi-agent compatible.

## Canonical sources

- `.claude/agents/` - canonical agent definitions.
- `.claude/skills/` - canonical skills.
- `docs/adr/` - decision records.
- `plans/` - implementation plans.

If `.opencode/` or `.agents/` adapters exist, they must be generated from or kept
in sync with `.claude/`.

## Global rules

- Plan before non-trivial work; write plans under `plans/`.
- Significant decisions require ADRs under `docs/adr/`.
- ADRs on `main` are immutable except supersession metadata (`Status`,
  `Superseded by`) and only when moving to `Superseded`.
- Markdown must pass markdownlint with repo config; do not disable rules to pass.
- PowerShell only: scripts, tests and CI helpers are PowerShell 7.4+ with Pester 5 and PSScriptAnalyzer;
  no Python, `uv` or pytest ([PLT-0003](docs/adr/platform/PLT-0003-the-repository-uses-powershell-only.md)).
- No secrets in code, logs, or commits.
- Never run destructive infra commands (`terraform apply/destroy`, publish,
  production deploy) without explicit user confirmation.

## Skill rules

- One job per skill; sharp trigger description.
- Keep `SKILL.md` small (< ~200 lines); move detail to `references/` or `scripts/`.
- Prefer home-grown and widely adopted big-name skills; pin external versions.
