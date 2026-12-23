#!/usr/bin/env bash
# shellcheck shell=bash
#
# Shared helpers for the dockercart-traefik scripts.
# Sourced, never executed:  . "$(dirname "$0")/lib.sh"
#
# Everything here is engine-agnostic: it works with Docker, with Podman's
# docker-compatible CLI, and with podman-compose.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ENV_FILE:-${ROOT_DIR}/.env}"
ENV_TEMPLATE="${ROOT_DIR}/.env.example"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    RED=$'\033[0;31m'
    GREEN=$'\033[0;32m'
    YELLOW=$'\033[0;33m'
    BLUE=$'\033[0;34m'
    BOLD=$'\033[1m'
    NC=$'\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' BOLD='' NC=''
fi

info() { printf '%s %s\n' "${BLUE}▸${NC}" "$*"; }
ok()   { printf '%s %s\n' "${GREEN}✓${NC}" "$*"; }
warn() { printf '%s %s\n' "${YELLOW}!${NC}" "$*" >&2; }
err()  { printf '%s %s\n' "${RED}✗${NC}" "$*" >&2; }
head1() { printf '\n%s\n' "${BOLD}$*${NC}"; }
die() { err "$*"; exit 1; }

# Version string of this repository (used in banners).
repo_version() {
    if [ -f "${ROOT_DIR}/VERSION" ]; then
        tr -d '[:space:]' < "${ROOT_DIR}/VERSION"
    else
        printf 'dev'
    fi
}

# gen_password [length] — random alphanumeric password (default: 24 chars).
# Reads a fixed block from /dev/urandom and filters it; no `head -c` downstream,
# so nothing gets SIGPIPE (which `set -o pipefail` would turn into exit 141).
gen_password() {
    local n="${1:-24}" raw=''
    while [ "${#raw}" -lt "$n" ]; do
        raw+="$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"
    done
    printf '%s' "${raw:0:n}"
}

# env_get KEY [default] — read a raw value out of .env without sourcing it.
# Used before validation, because sourcing a half-written .env can fail.
env_get() {
    local key="$1" def="${2:-}" line val
    line="$(grep -E "^[[:space:]]*${key}=" "${ENV_FILE}" 2>/dev/null | tail -n 1 || true)"
    if [ -z "$line" ]; then
        printf '%s' "$def"
        return 0
    fi
    val="${line#*=}"
    # strip one layer of matching quotes
    case "$val" in
        \"*\") val="${val#\"}" ; val="${val%\"}" ;;
        \'*\') val="${val#\'}" ; val="${val%\'}" ;;
    esac
    printf '%s' "$val"
}

# set_env_in FILE KEY VALUE — replace an existing (or commented-out) assignment
# in place, append it when absent, and never leave two assignments for one key.
set_env_in() {
    local file="$1" key="$2" value="$3" tmp found=0 line
    [ -f "$file" ] || : > "$file"
    tmp="$(mktemp)"
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            "${key}="*|"#${key}="*|"# ${key}="*)
                if [ "$found" = "0" ]; then
                    printf '%s=%s\n' "$key" "$value"
                    found=1
                fi
                ;;
            *) printf '%s\n' "$line" ;;
        esac
    done < "$file" > "$tmp"
    if [ "$found" = "0" ]; then
        printf '%s=%s\n' "$key" "$value" >> "$tmp"
    fi
    mv "$tmp" "$file"
}

# set_env KEY VALUE — same, for this repository's own .env.
set_env() {
    set_env_in "$ENV_FILE" "$1" "$2"
    chmod 600 "$ENV_FILE" 2>/dev/null || true
}

# load_env — export everything from .env into the current shell.
load_env() {
    [ -f "$ENV_FILE" ] || return 0
    set -a
    # shellcheck disable=SC1090 # path is the repository .env by design
    . "$ENV_FILE"
    set +a
}

# engine_name — "docker" or "podman" (Podman's docker shim reports itself).
engine_name() {
    if command -v docker >/dev/null 2>&1; then
        if docker --version 2>/dev/null | grep -qi podman; then
            printf 'podman'
            return 0
        fi
        printf 'docker'
        return 0
    fi
    if command -v podman >/dev/null 2>&1; then
        printf 'podman'
        return 0
    fi
    printf 'none'
}

# engine_is_rootless — true when container root is mapped to the invoking host
# user (rootless Docker/Podman) instead of the host's uid 0. `make init` uses
# this to choose TRAEFIK_UID/GID and preflight to resolve the host-side owner
# of certs/.
engine_is_rootless() {
    [ -n "${DOCKER:-}" ] || return 1
    local val=''
    val="$("$DOCKER" info --format '{{.Host.Security.Rootless}}' 2>/dev/null || true)"
    case "$val" in
        true)  return 0 ;;
        false) return 1 ;;
    esac
    # Docker's `info` has no .Host.Security field; rootless shows up as
    # `name=rootless` in SecurityOptions.
    if "$DOCKER" info --format '{{json .SecurityOptions}}' 2>/dev/null | grep -q 'rootless'; then
        return 0
    fi
    "$DOCKER" info 2>/dev/null | grep -qE '^[[:space:]]*(name=)?[Rr]ootless' && return 0
    return 1
}

# Engine CLI, always available as $DOCKER after setup_engine.
setup_engine() {
    if command -v docker >/dev/null 2>&1; then
        DOCKER=docker
    elif command -v podman >/dev/null 2>&1; then
        DOCKER=podman
    else
        DOCKER=''
    fi
    ENGINE="$(engine_name)"
    export DOCKER ENGINE

    if [ -z "$DOCKER" ]; then
        COMPOSE=()
        return 0
    fi

    if docker compose version >/dev/null 2>&1; then
        COMPOSE=(docker compose)
    elif command -v podman-compose >/dev/null 2>&1; then
        COMPOSE=(podman-compose)
    elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE=(docker-compose)
    else
        COMPOSE=()
    fi
    export COMPOSE
}

# build_compose_files — assemble -f ... from the mode flags.
#   HTTP_ONLY=1  plain HTTP for stores that need it (docker-compose.no-redirect.yml)
#   DEV=1        local dashboard over HTTP (implies HTTP_ONLY, adds -dev.yml)
#   DNS=1        add the DNS-01 resolver (docker-compose.dns.yml)
#   PODMAN=1     force the Podman override; PODMAN=0 disables auto-detection
#
# DASHBOARD_HOST is read from .env: when it is empty the dashboard router is not
# attached at all (docker-compose.dashboard.yml is left out).
COMPOSE_FILES=()
build_compose_files() {
    COMPOSE_FILES=(-f docker-compose.yml)
    local http_only="${HTTP_ONLY:-0}" podman="${PODMAN:-auto}"
    local dashboard_host="${DASHBOARD_HOST:-$(env_get DASHBOARD_HOST '')}"

    if [ -n "$dashboard_host" ]; then
        COMPOSE_FILES+=(-f docker-compose.dashboard.yml)
    fi

    # dev needs the redirect gone (it only overrides labels, -no-redirect.yml
    # carries the matching `command:`), so dev always pulls it in first.
    [ "${DEV:-0}" = "1" ] && http_only=1
    if [ "$http_only" = "1" ]; then
        COMPOSE_FILES+=(-f docker-compose.no-redirect.yml)
    fi
    if [ "${DEV:-0}" = "1" ]; then
        COMPOSE_FILES+=(-f docker-compose.dev.yml)
    fi
    if [ "${DNS:-0}" = "1" ]; then
        COMPOSE_FILES+=(-f docker-compose.dns.yml)
    fi

    case "$podman" in
        1) COMPOSE_FILES+=(-f docker-compose.podman.yml) ;;
        0) : ;;
        *)
            if [ "${ENGINE:-}" = "podman" ]; then
                COMPOSE_FILES+=(-f docker-compose.podman.yml)
            fi
            ;;
    esac
    export COMPOSE_FILES
}

# compose — run the engine's compose CLI against the selected files.
compose() {
    [ "${#COMPOSE[@]}" -gt 0 ] || die "neither 'docker compose' nor 'podman-compose' is available"
    ( cd "$ROOT_DIR" && "${COMPOSE[@]}" "${COMPOSE_FILES[@]}" "$@" )
}

# compose_up [--force-recreate] — start the edge and verify it really came up.
# podman-compose exits 0 even when it failed to create a container (e.g. the name
# is already taken by another project), so the exit code alone proves nothing:
# check the container is running, whether a recreate actually happened, and wait
# (briefly) for the healthcheck.
compose_up() {
    local force="${1:-}" ct before after state i=0
    ct="$(env_get TRAEFIK_CONTAINER_NAME 'traefik')"
    before="$("$DOCKER" inspect "$ct" --format '{{.Id}}' 2>/dev/null || true)"

    if [ "$force" = "--force-recreate" ]; then
        compose up -d --force-recreate
    else
        compose up -d --remove-orphans
    fi

    if ! container_running "$ct"; then
        err "container '${ct}' is not running after 'compose up' — read the output above"
        return 1
    fi

    after="$("$DOCKER" inspect "$ct" --format '{{.Id}}' 2>/dev/null || true)"
    if [ "$force" = "--force-recreate" ] && [ -n "$before" ] && [ "$before" = "$after" ]; then
        warn "container '${ct}' was not recreated (same id) — its name is probably owned by another compose project (set TRAEFIK_CONTAINER_NAME)"
    fi

    # Wait up to ~24s for the healthcheck; a slow ACME round is not a failure.
    while [ "$i" -lt 12 ]; do
        state="$("$DOCKER" inspect "$ct" --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' 2>/dev/null || echo unknown)"
        case "$state" in healthy|none) break ;; esac
        sleep 2
        i=$((i + 1))
    done
    case "$state" in
        healthy) ok "container '${ct}' is healthy" ;;
        none)    ok "container '${ct}' is running" ;;
        starting) ok "container '${ct}' is running (healthcheck starting — first probe within the interval)" ;;
        *)       warn "container '${ct}' is ${state} — check 'make status' and 'docker logs ${ct}'" ;;
    esac
}

# compose_config — like compose, but validates the .env.example template instead
# of the live .env (used by `make lint` and CI, where no .env exists).
compose_config_template() {
    [ "${#COMPOSE[@]}" -gt 0 ] || die "neither 'docker compose' nor 'podman-compose' is available"
    ( cd "$ROOT_DIR" && "${COMPOSE[@]}" "${COMPOSE_FILES[@]}" --env-file "$ENV_TEMPLATE" config "$@" )
}

require_env_file() {
    [ -f "$ENV_FILE" ] || die "no .env found — run 'make init' first (copies .env.example and asks for the two values that must be yours)"
}

require_compose() {
    [ "${#COMPOSE[@]}" -gt 0 ] || die "no compose CLI found (install docker compose v2, or podman-compose)"
}

# host_port_busy PORT — 0 when something already listens on that TCP port.
host_port_busy() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -Htln "sport = :${port}" 2>/dev/null | grep -q . && return 0 || return 1
    fi
    if command -v lsof >/dev/null 2>&1; then
        lsof -nP -iTCP:"${port}" -sTCP:LISTEN >/dev/null 2>&1 && return 0 || return 1
    fi
    # Cannot tell: assume free so a missing tool never blocks a start.
    return 1
}

# container_exists NAME / container_running NAME
container_exists() {
    [ -n "${DOCKER:-}" ] || return 1
    "$DOCKER" inspect "$1" >/dev/null 2>&1
}

container_running() {
    [ -n "${DOCKER:-}" ] || return 1
    [ "$("$DOCKER" inspect "$1" --format '{{.State.Running}}' 2>/dev/null)" = "true" ]
}

# container_project NAME — compose project that owns the container ("" when the
# container was started by hand).
container_project() {
    [ -n "${DOCKER:-}" ] || return 0
    "$DOCKER" inspect "$1" --format '{{index .Config.Labels "com.docker.compose.project"}}' 2>/dev/null || true
}

# container_is_ours NAME — the running container belongs to THIS checkout.
# A leftover Traefik from another project owns the name, the ports and the
# dashboard host, so "is something called traefik running" is the wrong question.
container_is_ours() {
    local owner
    owner="$(container_project "$1")"
    [ -z "$owner" ] && return 1
    [ "$owner" = "$(env_get COMPOSE_PROJECT_NAME 'dockercart-traefik')" ]
}

# network_exists NAME
network_exists() {
    [ -n "${DOCKER:-}" ] || return 1
    "$DOCKER" network ls --format '{{.Name}}' 2>/dev/null | grep -qx -- "$1"
}

# Pinned traefik image reference from .env (falls back to the template default).
traefik_image() {
    local img
    img="$(env_get TRAEFIK_IMAGE '')"
    [ -n "$img" ] || img="$(env_get_from_template TRAEFIK_IMAGE 'traefik:v3.8.0')"
    printf '%s' "$img"
}

env_get_from_template() {
    local key="$1" def="${2:-}" line val
    line="$(grep -E "^[[:space:]]*${key}=" "$ENV_TEMPLATE" 2>/dev/null | tail -n 1 || true)"
    if [ -z "$line" ]; then
        printf '%s' "$def"
        return 0
    fi
    val="${line#*=}"
    printf '%s' "${val:-$def}"
}
