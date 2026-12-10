---
name: markdown-lint
description: Lint and fix Markdown using this repo's markdownlint config. Use when editing .md files or when markdown lint CI fails.
---

# Markdown lint

Run from repo root:

```sh
npx -y markdownlint-cli@0.50.0 --dot '**/*.md'
```

Auto-fix:

```sh
npx -y markdownlint-cli@0.50.0 --dot --fix '**/*.md'
```

Rules:

- Use `.markdownlint.json`; do not disable rules to pass.
- Keep `.markdownlintignore` for generated/vendor paths.
- Add language to code fences; blank lines around headings/lists/fences.
- One H1 per file; no trailing spaces.
