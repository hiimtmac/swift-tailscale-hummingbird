# Package entry points; `make help` lists them. CI runs exactly these targets
# after installing the toolchain, so every CI job reproduces locally.
CORE ?= ../swift-tailscale
include $(CORE)/scripts/package.mk

.PHONY: docs docs-contributor

docs: ## Public DocC archive
	$(PYTHON) $(CORE)/scripts/docs.py consumer --package-path "$(CURDIR)" $(ARGS)

docs-contributor: ## DocC archive including package declarations
	$(PYTHON) $(CORE)/scripts/docs.py contributor --package-path "$(CURDIR)" $(ARGS)
