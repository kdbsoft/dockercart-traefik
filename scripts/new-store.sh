#!/usr/bin/env bash
#
# make new-store — scaffold the next DockerCart shop for this edge.
#
# Why a script: on a host with several stores, three names must be unique and one
# must be right, and a typo is silent until a domain 404s or two shops fight over
# a router:
#
#   directory name      -> COMPOSE_PROJECT_NAME (container/network namespace)
#   DOCKERCART_ROUTER_NAME -> router + service name inside Traefik (one flat
#                             namespace for the whole host)
#   DOCKERCART_DOMAIN   -> the Host() rule (two stores on one host = only one wins)
#   TRAEFIK_CERTRESOLVER  -> must exist on THIS Traefik (else no certificate,
#                            Traefik keeps serving its default self-signed one)
#
# The script derives the first three from the domain, refuses anything already in
# use on the host, optionally clones DockerCart, writes the .env keys and prints
# the two commands left to run.
#
# Usage:
#   scripts/new-store.sh --domain shop-b.example.com
#   scripts/new-store.sh --domain shop-b.example.com --dir /srv/shops/shop-b --no-clone
#   scripts/new-store.sh --domain shop-b.example.com --resolver letsencrypt-staging
#
# Options:
#   --domain DOMAIN        store hostname (required; must not be routed yet)
#   --name NAME            project/router name (default: first DNS label, sanitised)
#   --dir PATH             store directory (default: $SHOPS_DIR/<name>)
#   --resolver NAME        ACME resolver for this store (default: letsencrypt)
#   --clone URL            git URL to clone into the directory (default: DockerCart)
#   --no-clone             do not clone anything, just prepare the directory
#   --force                continue even if the directory is not empty
#   --dry-run              print what would happen, change nothing

set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

DOMAIN=''
NAME=''
STORE_DIR=''
RESOLVER='letsencrypt'
CLONE_URL='https://github.com/kdbsoft/dockercart.git'
DO_CLONE=1
FORCE=0
DRY_RUN=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --domain)   DOMAIN="${2:-}"; shift 2 ;;
        --name)     NAME="${2:-}"; shift 2 ;;
        --dir)      STORE_DIR="${2:-}"; shift 2 ;;
        --resolver) RESOLVER="${2:-}"; shift 2 ;;
        --clone)    CLONE_URL="${2:-}"; DO_CLONE=1; shift 2 ;;
        --no-clone) DO_CLONE=0; shift ;;
        --force)    FORCE=1; shift ;;
        --dry-run)  DRY_RUN=1; shift ;;
        -h|--help)  sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)          die "unknown argument: $1 (see --help)" ;;
    esac
done

if [ -z "$DOMAIN" ]; then
    # Under `make`, `--domain` never reaches this script (make parses options
    # itself), so point at the invocation that actually works.
    if [ "${MAKELEVEL:-0}" != "0" ]; then
        die "domain is required: make new-store DOMAIN=shop-b.example.com"
    fi
    die "--domain is required (e.g. --domain shop-b.example.com)"
fi
case "$DOMAIN" in
    *.*) : ;;
    *) die "--domain must be a FQDN, got '${DOMAIN}'" ;;
esac
case "$DOMAIN" in
    *localhost|*.local)
        warn "${DOMAIN} only resolves on this machine — fine for a local test, not for Let's Encrypt" ;;
esac

setup_engine
load_env

# ------------------------------------------------------- what is already used ---
# Projects and domains in use are read from the live engine; falls back to "none"
# when nothing is routed yet.
poisoned() {  # poisoned <kind> <value> -> prints owner when already used
    local kind="$1" value="$2"
    command -v python3 >/dev/null 2>&1 || return 1
    "$(dirname "$0")/stores.sh" --json 2>/dev/null | python3 -c '
import json, sys
kind, value = sys.argv[1], sys.argv[2]
data = json.load(sys.stdin)
for container in data.get("containers", []):
    if kind == "project" and container.get("project") == value:
        print(container["container"]); break
    if kind == "host":
        for router in container.get("routers", []):
            if "Host(" not in router.get("rule", ""):
                continue
            inside = router["rule"].split("Host(", 1)[1].split(")", 1)[0].replace("`", "")
            if value in [h.strip() for h in inside.split(",")]:
                print(container["container"]); break
' "$kind" "$value"
}

# ------------------------------------------------------------------ naming -----
if [ -z "$NAME" ]; then
    NAME="${DOMAIN%%.*}"
fi
# Compose project names: [a-z0-9][a-z0-9_-]*
NAME="$(printf '%s' "$NAME" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-' | sed -e 's/^-*//' -e 's/-\{2,\}/-/g' -e 's/-*$//')"
[ -n "$NAME" ] || die "cannot derive a project name from '${DOMAIN}' — pass --name"
case "$NAME" in
    [a-z0-9]*) : ;;
    *) die "derived name '${NAME}' must start with a letter or digit — pass --name" ;;
esac

shops_root="${SHOPS_DIR:-${HOME}/dockercart-stores}"
[ -n "$STORE_DIR" ] || STORE_DIR="${shops_root}/${NAME}"

head1 "new store: ${DOMAIN}"
printf '  directory / project : %s\n' "$STORE_DIR"
printf '  router + service    : %s\n' "$NAME"
printf '  resolver            : %s\n' "$RESOLVER"

# ------------------------------------------------------------- collisions -----
owner="$(poisoned project "$NAME" || true)"
[ -n "$owner" ] && die "project name '${NAME}' is already used by container '${owner}' — pass --name"
owner="$(poisoned host "$DOMAIN" || true)"
[ -n "$owner" ] && die "host '${DOMAIN}' is already routed by container '${owner}' — two stores cannot share a Host() rule"
ok "name and domain are free on this host"

if [ -e "$STORE_DIR" ] && [ -n "$(ls -A "$STORE_DIR" 2>/dev/null || true)" ]; then
    [ "$FORCE" = "1" ] || die "${STORE_DIR} already exists and is not empty (use --force to reuse it)"
    warn "reusing existing directory ${STORE_DIR}"
fi

# ---------------------------------------------------- resolver sanity check -----
if container_exists "$(env_get TRAEFIK_CONTAINER_NAME 'traefik')"; then
    available="$("$DOCKER" inspect "$(env_get TRAEFIK_CONTAINER_NAME 'traefik')" --format '{{json .Args}}' 2>/dev/null \
        | grep -oE -- '--certificatesresolvers\.[A-Za-z0-9_-]+\.' | cut -d. -f2 | sort -u || true)"
    if [ -n "$available" ]; then
        if printf '%s\n' "$available" | grep -qx -- "$RESOLVER"; then
            ok "resolver '${RESOLVER}' exists on the running Traefik"
        else
            # shellcheck disable=SC2086 # newline-separated list, word splitting intended
            die "resolver '${RESOLVER}' does not exist on the running Traefik (available: $(printf '%s ' $available)) — the store would silently get no certificate"
        fi
    else
        warn "could not read the resolvers of the running Traefik — 'make doctor' verifies them later"
    fi
else
    warn "Traefik is not running yet — start it with 'make up' before the store"
fi

if [ "$DRY_RUN" = "1" ]; then
    head1 "dry run"
    printf '  would create %s, clone %s: %s\n' "$STORE_DIR" "$([ "$DO_CLONE" = 1 ] && echo 'from' || echo 'nothing')" \
        "$([ "$DO_CLONE" = 1 ] && echo "$CLONE_URL" || echo '-')"
    printf '  would set in %s/.env: COMPOSE_PROJECT_NAME=%s DOCKERCART_ROUTER_NAME=%s DOCKERCART_DOMAIN=%s TRAEFIK_CERTRESOLVER=%s\n' \
        "$STORE_DIR" "$NAME" "$NAME" "$DOMAIN" "$RESOLVER"
    exit 0
fi

# -------------------------------------------------------------- filesystem -----
mkdir -p "$STORE_DIR"
if [ "$DO_CLONE" = "1" ]; then
    if [ -f "${STORE_DIR}/docker-compose.yml" ]; then
        ok "DockerCart already present in ${STORE_DIR} — not cloning again"
    elif [ -n "$(ls -A "$STORE_DIR" 2>/dev/null || true)" ]; then
        warn "${STORE_DIR} is not empty — skipping the clone; set the .env keys yourself (see below)"
    else
        command -v git >/dev/null 2>&1 || die "git is required to clone DockerCart (or use --no-clone)"
        info "cloning ${CLONE_URL} into ${STORE_DIR}"
        git clone --depth 1 "$CLONE_URL" "$STORE_DIR"
        ok "DockerCart checked out"
    fi
fi

# ------------------------------------------------------------------ .env ------
TRUST_PROXY_ENV="${STORE_DIR}/dockercart-traefik.env"
cat > "$TRUST_PROXY_ENV" <<EOF
# docker-compose/traefik edge settings for this store — produced by
# dockercart-traefik/scripts/new-store.sh ($(date -u +%Y-%m-%dT%H:%M:%SZ))
#
# Copy these into the store's .env (they are read by docker compose / start.sh),
# or leave the file here and source it before starting. The values are what the
# edge was verified against: unique project + router names, the domain Traefik
# routes, and a resolver that exists on THIS Traefik.
COMPOSE_PROJECT_NAME=${NAME}
DOCKERCART_ROUTER_NAME=${NAME}
DOCKERCART_DOMAIN=${DOMAIN}
TRAEFIK_CERTRESOLVER=${RESOLVER}
# Traefik owns 80/443; the store must not publish them itself. Keep the URL
# derivation on the standard ports, otherwise links get :8080-style suffixes.
DOCKERCART_HTTP_PORT=80
DOCKERCART_HTTPS_PORT=443
EOF
ok "wrote ${TRUST_PROXY_ENV}"

env_patched=0
store_env="${STORE_DIR}/.env"
if [ -f "$store_env" ]; then
    set_env_in "$store_env" COMPOSE_PROJECT_NAME "$NAME"
    set_env_in "$store_env" DOCKERCART_ROUTER_NAME "$NAME"
    set_env_in "$store_env" DOCKERCART_DOMAIN "$DOMAIN"
    set_env_in "$store_env" TRAEFIK_CERTRESOLVER "$RESOLVER"
    set_env_in "$store_env" DOCKERCART_HTTP_PORT 80
    set_env_in "$store_env" DOCKERCART_HTTPS_PORT 443
    env_patched=1
fi

head1 "next"
if [ "$env_patched" = "1" ]; then
    ok "existing ${STORE_DIR}/.env updated (project, router, domain, resolver, ports)"
    cat <<EOF

  Start the store:
    cd ${STORE_DIR}
    make start ARGS="--traefik --le"

  Verify:
    make stores                      # from the edge repo: routing table
    curl -I https://${DOMAIN}        # expect 200/301 and a real certificate
EOF
else
    cat <<EOF
  The store has no .env yet (DockerCart's setup wizard creates it on first run).
  Two options:

  a) let the wizard run, then apply the edge values:
       cd ${STORE_DIR}
       make start ARGS="--traefik --le"      # wizard: domain + admin email
       cat ${TRUST_PROXY_ENV} >> .env        # unique names + resolver
       make restart

  b) or create .env yourself before the first start:
       cd ${STORE_DIR}
       cp .env.example .env
       cat ${TRUST_PROXY_ENV} >> .env
       make start ARGS="--traefik --le"

  Either way DOCKERCART_DOMAIN must be ${DOMAIN} and the project name ${NAME}.
EOF
fi

cat <<EOF

  DNS: point ${DOMAIN} at this host before the first HTTPS request
       (Let's Encrypt HTTP-01 validates on port 80 of THIS machine).

  Register the store in your notes/inventory — the edge finds it automatically
  through the 'traefik' network, but nobody remembers 30 domains.
EOF
