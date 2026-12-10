#!/usr/bin/env bash
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$ROOT"

mkdir -p .github/workflows scripts

cat > .markdownlint.json <<'JSON'
{
  "MD013": false
}
JSON

if [ ! -f .markdownlintignore ]; then
  cat > .markdownlintignore <<'TXT'
node_modules/
.git/
.venv/
dist/
build/
coverage/
TXT
fi

cat > .github/workflows/markdown-lint.yml <<'YAML'
name: Lint Markdown

on:
  push:
    branches: [main]
    paths:
      - '**/*.md'
      - '.markdownlint.json'
      - '.markdownlintignore'
      - '.github/workflows/markdown-lint.yml'
  pull_request:
    paths:
      - '**/*.md'
      - '.markdownlint.json'
      - '.markdownlintignore'
      - '.github/workflows/markdown-lint.yml'

permissions:
  contents: read

jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with:
          node-version: 24
      - run: npm install -g markdownlint-cli@0.50.0
      - run: markdownlint --dot '**/*.md'
YAML

if [ -f Makefile ] && ! grep -q '^lint-md:' Makefile; then
  cat >> Makefile <<'MK'

.PHONY: lint-md lint-md-fix
lint-md:
	npx -y markdownlint-cli@0.50.0 --dot '**/*.md'
lint-md-fix:
	npx -y markdownlint-cli@0.50.0 --dot --fix '**/*.md'
MK
fi

echo "Markdown lint bootstrap complete."
echo "Run: npx -y markdownlint-cli@0.50.0 --dot '**/*.md'"
