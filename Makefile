.PHONY: lint lint-md lint-md-fix adr-validate test

lint: lint-md adr-validate

lint-md:
	npx -y markdownlint-cli@0.50.0 --dot '**/*.md'

lint-md-fix:
	npx -y markdownlint-cli@0.50.0 --dot --fix '**/*.md'

adr-validate:
	python3 scripts/validate-adrs.py

test:
	@echo "No tests configured; add language-specific test targets."
