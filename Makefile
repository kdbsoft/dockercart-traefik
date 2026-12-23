# dockercart-traefik — Traefik v3 edge for a DockerCart multi-store host
#
#   make init          prepare the host (.env, network, ACME store, dashboard password)
#   make up            start / update the edge
#   make new-store     scaffold the next DockerCart shop
#   make doctor        read-only diagnostics
#
# Everything engine-agnostic: Docker + Compose v2, or Podman + podman-compose.
#
# Mode variables (also settable per call: make up HTTP_ONLY=1):
#   HTTP_ONLY=1   no entrypoint redirect — needed when a store runs DockerCart's
#                 plain-HTTP mode (`make start ARGS="--traefik"`)
#   DEV=1         local dashboard over HTTP (implies HTTP_ONLY), no ACME
#   DNS=1         add the DNS-01 resolver `le-dns` for wildcard certificates
#   PODMAN=1|0    force / disable the Podman override (default: auto-detect)

SHELL := /bin/bash
.DEFAULT_GOAL := help

S := scripts
VERSION := $(shell cat VERSION 2>/dev/null || echo dev)

# Shared flags for every script invocation.
export HTTP_ONLY DEV DNS PODMAN
SCRIPT_ENV := HTTP_ONLY="$${HTTP_ONLY:-0}" DEV="$${DEV:-0}" DNS="$${DNS:-0}" PODMAN="$${PODMAN:-auto}"
# The compose CLI for the engine-independent checks (docker compose v2 when
# available, podman-compose otherwise).
compose_cli = $$(if docker compose version >/dev/null 2>&1; then echo 'docker compose'; else echo 'podman-compose'; fi)

.PHONY: help init up dev down restart stop status ps logs shell doctor stores \
        acme-status backup-acme new-store passwd upgrade pull lint test clean ci

help: ## show this help
	@printf 'dockercart-traefik %s — Traefik edge for DockerCart stores\n\n' "$(VERSION)"
	@printf 'Usage: make <target> [HTTP_ONLY=1] [DEV=1] [DNS=1] [PODMAN=auto|1|0]\n\n'
	@awk 'BEGIN {FS = ":.*##"} /^[a-zA-Z0-9_-]+:.*##/ {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)
	@printf '\nDocs: README.md · docs/multi-store.md · docs/troubleshooting.md\n'

# ---------------------------------------------------------------- lifecycle ---
init: ## prepare the host: .env, network, ACME store, dashboard password
	@$(SCRIPT_ENV) bash $(S)/init.sh $(ARGS)

up: ## start (or update) the edge — validates first
	@$(SCRIPT_ENV) bash $(S)/preflight.sh --quiet || { echo "refusing to start: fix the problems above" >&2; exit 1; }
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; load_env; build_compose_files; compose_up'
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; load_env; d="$$(env_get DASHBOARD_HOST "")"; printf "dashboard: %s\n" "$${d:-disabled}"'

dev: ## local development: dashboard over HTTP, no ACME
	@$(MAKE) up DEV=1

down: ## stop and remove the edge container (keeps certs/ and .env)
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; build_compose_files; compose down --remove-orphans'

restart: ## recreate the edge container (picks up .env and compose changes)
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; build_compose_files; compose_up --force-recreate'
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; build_compose_files; compose ps'

stop: ## stop the edge without removing containers
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; build_compose_files; compose stop'

status: ## container state + health
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; build_compose_files; compose ps'

ps: status ## alias for status

logs: ## follow Traefik logs (access log included); SVC=traefik TAIL=200
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; build_compose_files; compose logs -f --tail=$${TAIL:-200} $${SVC:-traefik}'

shell: ## open a shell inside the Traefik container
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; build_compose_files; compose exec traefik /bin/sh'

# -------------------------------------------------------------- diagnostics ---
doctor: ## read-only diagnostics: containers, resolvers, stores, certificates
	@$(SCRIPT_ENV) bash $(S)/doctor.sh

stores: ## inventory of routed stores + duplicate name/Host conflicts (ARGS=--check for exit 1)
	@$(SCRIPT_ENV) bash $(S)/stores.sh $(ARGS)

acme-status: ## issued certificates and expiry dates (ARGS=--json for machine output)
	@$(SCRIPT_ENV) bash $(S)/acme-status.sh $(ARGS)

backup-acme: ## snapshot certs/ into backups/ (prunes to KEEP=10)
	@$(SCRIPT_ENV) bash $(S)/backup-acme.sh

# ------------------------------------------------------------------ stores ---
new-store: ## scaffold the next shop: make new-store DOMAIN=shop.example.com (or ARGS="--domain ...")
	@$(SCRIPT_ENV) bash $(S)/new-store.sh $(if $(DOMAIN),--domain '$(DOMAIN)') $(ARGS)

# -------------------------------------------------------------- maintenance ---
passwd: ## reset the dashboard password (DASHBOARD_PASSWORD=x to choose it, else generated)
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; \
		[ -n "$$(env_get DASHBOARD_HOST "")" ] || { \
			echo "dashboard is disabled (DASHBOARD_HOST is empty in .env) — set a hostname, then re-run" >&2; exit 1; }'
	@pw="$${DASHBOARD_PASSWORD:-$$(. $(S)/lib.sh; gen_password 24)}"; \
	$(SCRIPT_ENV) bash $(S)/init.sh --dashboard-password "$$pw" $(ARGS) | tail -n 20; \
	printf '\ndashboard password: %s   (user: %s)\n' "$$pw" "$${DASHBOARD_USER:-admin}"
	@# The password file is read when the middleware is built, and the file provider
	@# only watches YAML: without a recreate the old password stays valid.
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; load_env; build_compose_files; \
		if container_running "$$(env_get TRAEFIK_CONTAINER_NAME traefik)"; then \
			compose_up --force-recreate >/dev/null && printf "edge recreated — new password active\n"; \
		else printf "edge is not running; the password applies on the next start\n"; fi'

pull: ## pull the pinned Traefik image
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; build_compose_files; compose pull'

upgrade: ## upgrade Traefik: make upgrade V=v3.8.0 (edits .env, pulls, recreates)
	@[ -n "$(V)" ] || { echo 'usage: make upgrade V=v3.8.0   (VERSION is this repo, V is the image tag)' >&2; exit 2; }
	@$(SCRIPT_ENV) bash -c 'set -e; . $(S)/lib.sh; setup_engine; \
		new="traefik:$(V)"; \
		old="$$(env_get TRAEFIK_IMAGE traefik:v3.8.0)"; \
		printf "upgrading %s -> %s\n" "$$old" "$$new"; \
		set_env TRAEFIK_IMAGE "$$new"; \
		build_compose_files; compose pull; compose_up; \
		printf "\nprevious image was %s — roll back with: make upgrade V=%s\n" "$$old" "$${old#traefik:}"; \
		bash $(S)/doctor.sh --no-cert || true''

clean: ## remove stopped containers of this project (keeps certs/, .env, backups/)
	@$(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; build_compose_files; compose down --remove-orphans --volumes'

# ------------------------------------------------------------------- checks ---
lint: ## shellcheck + shell syntax + yaml parse + .env.example rendering
	@printf 'shellcheck...\n'
	@command -v shellcheck >/dev/null || { echo 'shellcheck not installed (dnf install ShellCheck / apt install shellcheck)' >&2; exit 2; }
	@shellcheck -x $(S)/*.sh
	@printf 'bash -n...\n'
	@for f in $(S)/*.sh; do bash -n "$$f"; done
	@printf 'compose override merge rules...\n'
	@python3 tests/check_compose_overrides.py
	@printf 'compose config (.env.example)...\n'
	@for combo in "-f docker-compose.yml" \
		"-f docker-compose.yml -f docker-compose.no-redirect.yml" \
		"-f docker-compose.yml -f docker-compose.no-redirect.yml -f docker-compose.dev.yml" \
		"-f docker-compose.yml -f docker-compose.dns.yml" \
		"-f docker-compose.yml -f docker-compose.no-redirect.yml -f docker-compose.dns.yml" \
		"-f docker-compose.yml -f docker-compose.dashboard.yml" \
		"-f docker-compose.yml -f docker-compose.dashboard.yml -f docker-compose.dev.yml" \
		"-f docker-compose.yml -f docker-compose.dashboard.yml -f docker-compose.no-redirect.yml -f docker-compose.dev.yml" \
		"-f docker-compose.yml -f docker-compose.dashboard.yml -f docker-compose.dns.yml" \
		"-f docker-compose.yml -f docker-compose.dashboard.yml -f docker-compose.podman.yml" \
		"-f docker-compose.yml -f docker-compose.podman.yml" \
		"-f docker-compose.yml -f docker-compose.dns.yml -f docker-compose.podman.yml" \
		"-f docker-compose.yml -f docker-compose.no-redirect.yml -f docker-compose.podman.yml"; do \
		printf '  %s\n' "$$combo"; \
		$(call compose_cli) --env-file .env.example $$combo config -q || exit 1; \
	done
	@printf 'compose config (live .env, if present)...\n'
	@if [ -f .env ]; then $(SCRIPT_ENV) bash -c '. $(S)/lib.sh; setup_engine; build_compose_files; compose config -q'; else printf '  skipped (no .env)\n'; fi
	@printf 'yaml parse...\n'
	@if command -v yamllint >/dev/null; then yamllint -d '{extends: default, rules: {line-length: disable, comments: disable, document-start: disable, truthy: disable}}' docker-compose*.yml dynamic examples .github/workflows 2>/dev/null || true; else printf '  yamllint not installed — skipped\n'; fi
	@printf 'python yaml parse...\n'
	@python3 -c 'import glob, sys, yaml; [yaml.safe_load(open(f)) for f in glob.glob("docker-compose*.yml")+glob.glob("dynamic/*.yml")+glob.glob("examples/*.yml")+glob.glob(".github/workflows/*.yml")]' || exit 1
	@printf 'systemd unit...\n'
	@if command -v systemd-analyze >/dev/null; then systemd-analyze verify systemd/traefik.service 2>&1 | grep -vE 'docker\.service|Failed to create' | grep . && exit 1 || printf '  unit parses\n'; else printf '  systemd-analyze not installed — skipped\n'; fi
	@printf 'markdown links...\n'
	@fail=0; for f in README.md docs/*.md; do [ -f "$$f" ] || continue; \
		while IFS= read -r l; do [ -n "$$l" ] || continue; \
			case "$$l" in http*|mailto:*) continue ;; esac; \
			[ -e "$$(dirname "$$f")/$$l" ] || [ -e "$$l" ] || { printf '  %s: broken relative link %s\n' "$$f" "$$l"; fail=1; }; \
		done < <(grep -oE '\]\([^)]*\)' "$$f" | sed -e 's/^](//' -e 's/)$$//' -e 's/#.*//'); \
	done; [ "$$fail" = "0" ] || exit 1
	@printf 'lint ok\n'

test: lint ## lint + offline behaviour tests of the inventory/conflict logic
	@printf '\nfixtures...\n'
	@INVENTORY_FILE=tests/fixtures/inventory-clean.tsv bash $(S)/stores.sh --check --quiet
	@printf '  clean inventory: no conflicts (expected)\n'
	@if INVENTORY_FILE=tests/fixtures/inventory-conflict.tsv bash $(S)/stores.sh --check --quiet >/dev/null 2>&1; then \
		echo '  FAIL: conflicting inventory was accepted' >&2; exit 1; \
	else printf '  conflicting inventory: rejected (expected)\n'; fi
	@printf 'test ok\n'

ci: test ## what CI runs
