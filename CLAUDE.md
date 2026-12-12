# CLAUDE

Read `AGENTS.md` first. This file adds Claude-specific defaults.

- Use `.claude/agents/*` for specialized work.
- Use `planning` before multi-step implementation.
- Use `adr` before/when making significant decisions.
- Use `markdown-fixer` or markdownlint commands before committing markdown.
- Keep skills small and composable.
- PowerShell only: no Python, `uv` or pytest ([PLT-0004](docs/adr/platform/PLT-0004-the-repository-uses-powershell-only.md)).
  Check with `make lint` and `make test`.
