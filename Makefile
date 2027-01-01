.PHONY: lint lint-md lint-md-fix lint-ps adr-validate test pester

lint: lint-md lint-ps

lint-md:
	npx -y markdownlint-cli@0.50.0 --dot '**/*.md'

lint-md-fix:
	npx -y markdownlint-cli@0.50.0 --dot --fix '**/*.md'

lint-ps:
	pwsh -NoProfile -File scripts/Invoke-ScriptAnalyzer.ps1

# Needs a clone of https://github.com/kothar-hq/adr-governance, next to this one unless ADR_GOVERNANCE says otherwise.
# CI runs the version that .github/workflows/adr-governance.yml pins.
ADR_GOVERNANCE ?= ../adr-governance
adr-validate:
	pwsh -NoProfile -File $(ADR_GOVERNANCE)/scripts/Test-Adr.ps1

test: pester

pester:
	pwsh -NoProfile -File scripts/Invoke-Tests.ps1
