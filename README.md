# kothar-hq template

Claude-first, multi-agent GitHub repository template for kothar-hq projects.

## What this template includes

- Markdown linting with markdownlint-cli and CI enforcement
- Categorized ADRs with governance validation
- Planning, workflow, ADR, markdown, and code-review agents
- Small, composable skills for linting, ADRs, issues, and skill authoring
- Issue and PR templates with ADR/test/risk checklists
- Ad-hoc markdownlint bootstrap for existing repos

## Quick start

```sh
make lint
```

Or run checks directly:

```sh
npx -y markdownlint-cli@0.50.0 --dot '**/*.md'
python3 scripts/validate-adrs.py
```

## Ad-hoc markdownlint adoption

For an existing repo, copy:

- `.markdownlint.json`
- `.markdownlintignore`
- `.github/workflows/markdown-lint.yml`

Or run:

```sh
bash scripts/bootstrap-markdownlint.sh
```

## Architecture Decision Records

ADRs live under `docs/adr/`. Read [docs/adr/README.md](docs/adr/README.md).
On `main`, ADRs must be `Accepted` or `Superseded`; accepted bodies are immutable
and may only be superseded.

## Plans

Implementation plans live in `plans/`. Use the `planning` agent before
multi-step work.

## Agents and skills

| Component | Path | Purpose |
| --- | --- | --- |
| `adr` | `.claude/agents/adr.md` | Create/supersede categorized ADRs |
| `planning` | `.claude/agents/planning.md` | Write implementation plans |
| `workflow` | `.claude/agents/workflow.md` | Issues/subissues/PR/CI coordination |
| `markdown-reviewer` | `.claude/agents/markdown-reviewer.md` | Read-only markdown review |
| `markdown-fixer` | `.claude/agents/markdown-fixer.md` | Fix markdownlint issues |
| `code-reviewer` | `.claude/agents/code-reviewer.md` | Read-only code review |
| `markdown-lint` | `.claude/skills/markdown-lint/SKILL.md` | Lint/fix markdown |
| `adr-governance` | `.claude/skills/adr-governance/SKILL.md` | ADR lifecycle rules |
| `github-issues` | `.claude/skills/github-issues/SKILL.md` | Issue/subissue/PR workflow |
| `skill-authoring` | `.claude/skills/skill-authoring/SKILL.md` | Keep skills small/composable |
