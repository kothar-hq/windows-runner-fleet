.PHONY: lint lint-md lint-md-fix lint-ps adr-validate test pytest pester

lint: lint-md adr-validate lint-ps

lint-md:
	npx -y markdownlint-cli@0.50.0 --dot '**/*.md'

lint-md-fix:
	npx -y markdownlint-cli@0.50.0 --dot --fix '**/*.md'

lint-ps:
	pwsh -NoProfile -File scripts/Invoke-ScriptAnalyzer.ps1

adr-validate:
	python3 scripts/validate-adrs.py

test: pytest pester

pytest:
	UV_PYTHON=3.14 UV_PYTHON_PREFERENCE=only-managed uv run --frozen pytest

pester:
	pwsh -NoProfile -Command "Invoke-Pester -Path ./tests -CI"
