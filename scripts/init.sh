#!/usr/bin/env bash
#
# make init — one-time (idempotent) preparation of the edge host.
#
#   * creates .env from .env.example and asks for the values that must be local
#   * creates the shared `traefik` Docker network
#   * creates the ACME store (certs/acme*.json, mode 600 — Let's Encrypt refuses
#     to write into a file others can read)
#   * writes the dashboard password file (bcrypt, dynamic/dashboard-users)
#   * validates every compose file combination
#
# Safe to re-run: existing values, files and the network are kept.
#
# Flags:
#   --email ADDRESS         Let's Encrypt account address (non-interactive)
#   --dashboard-host HOST   public dashboard hostname      (non-interactive)
#   --dashboard-password P  dashboard password             (non-interactive)
#   --force-env             regenerate .env from .env.example (overwrites!)
#   -h|--help

set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

EMAIL=''
DASHBOARD_HOST_ARG=''
DASHBOARD_PASSWORD_ARG=''
FORCE_ENV=0
INTERACTIVE=1

usage() {
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --email)              EMAIL="${2:-}"; shift 2 ;;
        --dashboard-host)     DASHBOARD_HOST_ARG="${2:-}"; shift 2 ;;
        --dashboard-password) DASHBOARD_PASSWORD_ARG="${2:-}"; shift 2 ;;
        --force-env)          FORCE_ENV=1; shift ;;
        --non-interactive)    INTERACTIVE=0; shift ;;
        -h|--help)            usage; exit 0 ;;
        *)                    die "unknown argument: $1 (see --help)" ;;
    esac
done

[ -t 0 ] || INTERACTIVE=0
[ "${NONINTERACTIVE:-0}" = "1" ] && INTERACTIVE=0

head1 "dockercart-traefik $(repo_version) — init"

setup_engine
[ -n "$DOCKER" ] || die "no docker/podman CLI found — install Docker Engine + Compose v2 (or Podman)"
require_compose
ok "engine: $ENGINE (compose: ${COMPOSE[*]})"

# ---------------------------------------------------------------- .env -------
if [ -f "$ENV_FILE" ] && [ "$FORCE_ENV" = "1" ]; then
    backup="${ENV_FILE}.bak.$(date +%Y%m%d-%H%M%S)"
    cp "$ENV_FILE" "$backup"
    warn "existing .env saved to ${backup}"
    cp "$ENV_TEMPLATE" "$ENV_FILE"
elif [ ! -f "$ENV_FILE" ]; then
    cp "$ENV_TEMPLATE" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    ok "created .env from .env.example (mode 600)"
else
    ok ".env already exists — keeping it"
fi

ask() {  # ask <prompt> <default>
    local prompt="$1" default="${2:-}" answer
    if [ "$INTERACTIVE" != "1" ]; then
        printf '%s' "$default"
        return 0
    fi
    if [ -n "$default" ]; then
        read -r -p "  ${prompt} [${default}]: " answer || answer=''
    else
        read -r -p "  ${prompt}: " answer || answer=''
    fi
    printf '%s' "${answer:-$default}"
}

# --------------------------------------------------------- required values ----
current_email="$(env_get LETSENCRYPT_EMAIL '')"
if [ -n "$EMAIL" ]; then
    current_email="$EMAIL"
elif [ -z "$current_email" ] || [ "$current_email" = "you@example.com" ]; then
    current_email="$(ask "Email for Let's Encrypt (expiry notices for every shop)" '')"
fi
case "$current_email" in
    ''|you@example.com|your-email@example.com)
        warn "LETSENCRYPT_EMAIL is still a placeholder — edit .env before the first store starts"
        ;;
    *)
        set_env LETSENCRYPT_EMAIL "$current_email"
        ok "LETSENCRYPT_EMAIL=${current_email}"
        ;;
esac

current_dashboard="$(env_get DASHBOARD_HOST '')"
if [ -n "$DASHBOARD_HOST_ARG" ]; then
    current_dashboard="$DASHBOARD_HOST_ARG"
elif [ -z "$current_dashboard" ] || [ "$current_dashboard" = "dashboard.example.com" ]; then
    current_dashboard="$(ask 'Dashboard hostname (e.g. dashboard.example.com, or dashboard.docker.localhost for local)' 'dashboard.example.com')"
fi
if [ -n "$current_dashboard" ]; then
    set_env DASHBOARD_HOST "$current_dashboard"
    ok "DASHBOARD_HOST=${current_dashboard}"
fi

# ------------------------------------------------------ network + cert store ---
network="$(env_get TRAEFIK_NETWORK 'traefik')"
if network_exists "$network"; then
    ok "Docker network '${network}' exists"
else
    "$DOCKER" network create "$network" >/dev/null
    ok "created Docker network '${network}'"
fi

certs_dir="$(env_get CERTS_DIR './certs')"
case "$certs_dir" in
    /*) certs_abs="$certs_dir" ;;
    *)  certs_abs="${ROOT_DIR}/${certs_dir#./}" ;;
esac
mkdir -p "$certs_abs"
chmod 700 "$certs_abs" 2>/dev/null || true
for store in acme.json acme-staging.json acme-dns.json; do
    [ -f "${certs_abs}/${store}" ] || : > "${certs_abs}/${store}"
    chmod 600 "${certs_abs}/${store}"
done
ok "ACME store ready in ${certs_abs} (acme.json, acme-staging.json, acme-dns.json — mode 600)"

# ------------------------------------------------------- dashboard password ----
dashboard_user="$(env_get DASHBOARD_USER 'admin')"
dashboard_pass="$DASHBOARD_PASSWORD_ARG"
dashboard_pass="${dashboard_pass:-$(env_get DASHBOARD_PASSWORD '')}"
generated=0
if [ -z "$dashboard_pass" ]; then
    if [ -f "${ROOT_DIR}/dynamic/dashboard-users" ] && [ -s "${ROOT_DIR}/dynamic/dashboard-users" ]; then
        ok "dynamic/dashboard-users exists — keeping the current dashboard password"
    else
        dashboard_pass="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)"
        generated=1
    fi
fi

if [ -n "$dashboard_pass" ]; then
    if command -v htpasswd >/dev/null 2>&1; then
        hash_line="$(htpasswd -nbB "$dashboard_user" "$dashboard_pass")"
    else
        hash_line="$("$DOCKER" run --rm --entrypoint htpasswd httpd:2.4-alpine -nbB "$dashboard_user" "$dashboard_pass")"
    fi
    # shellcheck disable=SC2016 # the $2a$ prefixes are literal bcrypt markers
    case "$hash_line" in
        *':$2a$'*|*':$2b$'*|*':$2y$'*) : ;;
        *) die "'htpasswd -B' did not return a bcrypt hash: ${hash_line}" ;;
    esac
    printf '%s\n' "$hash_line" > "${ROOT_DIR}/dynamic/dashboard-users"
    chmod 600 "${ROOT_DIR}/dynamic/dashboard-users"
    ok "dashboard user '${dashboard_user}' written to dynamic/dashboard-users"
    ct="$(env_get TRAEFIK_CONTAINER_NAME 'traefik')"
    if container_running "$ct" && container_is_ours "$ct"; then
        # The file provider watches YAML files only; basicauth reads usersFile when
        # the middleware is built. Without a reload the old password keeps working.
        warn "the running edge still has the old password — 'make restart' (or 'make passwd', which does it for you)"
    fi
    set_env DASHBOARD_PASSWORD ''
fi

# ------------------------------------------------------------- validation -----
build_compose_files
if compose config -q >/dev/null 2>&1; then
    ok "compose files validate (${COMPOSE_FILES[*]})"
else
    compose config -q || die "compose validation failed (see the error above)"
fi

# ---------------------------------------------------------------- summary -----
head1 "Ready"
cat <<EOF
  Dashboard:  https://$(env_get DASHBOARD_HOST 'dashboard')   (user: ${dashboard_user})
EOF
if [ "$generated" = "1" ]; then
    cat <<EOF
  Password:   ${dashboard_pass}     <-- shown once, save it now
              (regenerate any time: make passwd)
EOF
fi
cat <<EOF

  Next:
    make up                  # start the edge (HTTPS on $(env_get WEB_PORT_EXTERNAL 80)/$(env_get WEBSECURE_PORT_EXTERNAL 443))
    make new-store          # scaffold the first DockerCart store in ${SHOPS_DIR:-${HOME}/dockercart-stores}
    make doctor             # diagnostics once at least one store runs
EOF
