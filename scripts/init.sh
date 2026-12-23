#!/usr/bin/env bash
#
# make init — one-time (idempotent) preparation of the edge host.
#
#   * creates .env from .env.example and asks for the values that must be local
#   * creates the shared `traefik` Docker network
#   * creates the ACME store (certs/acme*.json, mode 600 — Let's Encrypt refuses
#     to write into a file others can read)
#   * writes the dashboard password file (bcrypt, dynamic/dashboard-users) — skipped
#     when no dashboard hostname is configured (the dashboard is optional)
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
case "$current_dashboard" in
    dashboard.example.com) current_dashboard='' ;;  # template placeholder = disabled
esac
if [ -n "$DASHBOARD_HOST_ARG" ]; then
    current_dashboard="$DASHBOARD_HOST_ARG"
elif [ "$INTERACTIVE" = "1" ]; then
    current_dashboard="$(ask 'Dashboard hostname (leave empty for no dashboard; dashboard.docker.localhost for local)' "$current_dashboard")"
fi
# "none"/"off"/"-" are friendlier ways to say "no dashboard"
case "${current_dashboard,,}" in
    none|off|no|disabled|-) current_dashboard='' ;;
esac
set_env DASHBOARD_HOST "$current_dashboard"
if [ -n "$current_dashboard" ]; then
    ok "DASHBOARD_HOST=${current_dashboard}"
else
    ok "dashboard disabled (DASHBOARD_HOST is empty — no api router is created)"
fi

# ------------------------------------------------------ container identity ---
# Traefik runs with cap_drop: ALL (no CAP_DAC_OVERRIDE), so the uid inside the
# container has to own certs/acme*.json (mode 600) on the host. On rootful
# engines that is the invoking account; on rootless Docker/Podman container
# root is mapped to the invoking host user, so 0:0 is the portable value.
rootless=0
engine_is_rootless && rootless=1

have_uid="$(env_get TRAEFIK_UID '')"
have_gid="$(env_get TRAEFIK_GID '')"
if [ -z "$have_uid" ] || [ -z "$have_gid" ]; then
    if [ "$rootless" = "1" ]; then
        want_uid=0
        want_gid=0
    else
        want_uid="$(id -u)"
        want_gid="$(id -g)"
    fi
    [ -n "$have_uid" ] || set_env TRAEFIK_UID "$want_uid"
    [ -n "$have_gid" ] || set_env TRAEFIK_GID "$want_gid"
fi
traefik_uid="$(env_get TRAEFIK_UID '0')"
traefik_gid="$(env_get TRAEFIK_GID '0')"
case "$traefik_uid" in ''|*[!0-9]*) die "TRAEFIK_UID must be numeric (got: ${traefik_uid})" ;; esac
case "$traefik_gid" in ''|*[!0-9]*) die "TRAEFIK_GID must be numeric (got: ${traefik_gid})" ;; esac

if [ "$rootless" = "1" ]; then
    if [ "$traefik_uid" = "0" ]; then
        expected_host_uid="$(id -u)"
        expected_host_gid="$(id -g)"
    else
        warn "TRAEFIK_UID=${traefik_uid} on rootless ${ENGINE} maps to a subuid, not your host account — 0:0 is normally required"
        expected_host_uid="$traefik_uid"
        expected_host_gid="$traefik_gid"
    fi
else
    expected_host_uid="$traefik_uid"
    expected_host_gid="$traefik_gid"
fi
ok "container user: ${traefik_uid}:${traefik_gid} (host uid ${expected_host_uid} owns certs/)"

# Supplementary group for /var/run/docker.sock when Traefik is non-root.
docker_gid="$(env_get DOCKER_GID '')"
if [ -z "$docker_gid" ]; then
    docker_sock="$(env_get DOCKER_SOCK '/var/run/docker.sock')"
    if [ -S "$docker_sock" ]; then
        docker_gid="$(stat -Lc '%g' "$docker_sock" 2>/dev/null || echo 0)"
    else
        docker_gid=0
    fi
    set_env DOCKER_GID "$docker_gid"
fi
case "$docker_gid" in ''|*[!0-9]*) die "DOCKER_GID must be numeric (got: ${docker_gid})" ;; esac

# align_owner PATH — make sure the host account Traefik maps to owns PATH.
# Root can fix ownership (e.g. after a previous root init); other users are
# told exactly which uid is expected instead of hitting a bare EACCES later.
align_owner() {
    local path="$1" owner
    owner="$(stat -Lc '%u' "$path" 2>/dev/null || true)"
    [ -n "$owner" ] || return 0
    [ "$owner" = "$expected_host_uid" ] && return 0
    if [ "$(id -u)" = "0" ]; then
        chown "${expected_host_uid}:${expected_host_gid}" "$path"
        ok "aligned owner of ${path} (uid ${owner} -> ${expected_host_uid})"
    else
        die "${path} is owned by uid ${owner}, but Traefik runs as host uid ${expected_host_uid} (TRAEFIK_UID=${traefik_uid}); run 'make init' as the owner, adjust TRAEFIK_UID/TRAEFIK_GID in .env, or 'sudo chown -R ${expected_host_uid}:${expected_host_gid}' it"
    fi
}

# ------------------------------------------------------ network + cert store ---
# The network is shared with every store and declared external in both this
# compose file and DockerCart's: create it without Compose labels so either
# stack can attach to it (Compose does not complain about an unmanaged network).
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
align_owner "$certs_abs"
chmod 700 "$certs_abs" 2>/dev/null || true
for store in acme.json acme-staging.json acme-dns.json; do
    [ -f "${certs_abs}/${store}" ] || : > "${certs_abs}/${store}"
    align_owner "${certs_abs}/${store}"
    chmod 600 "${certs_abs}/${store}"
done
ok "ACME store ready in ${certs_abs} (acme.json, acme-staging.json, acme-dns.json — mode 600, owner uid ${expected_host_uid})"

# ------------------------------------------------------- dashboard password ----
dashboard_user="$(env_get DASHBOARD_USER 'admin')"
dashboard_pass=''
generated=0
# A disabled dashboard needs no password file at all.
if [ -n "$current_dashboard" ]; then
    dashboard_pass="$DASHBOARD_PASSWORD_ARG"
    dashboard_pass="${dashboard_pass:-$(env_get DASHBOARD_PASSWORD '')}"
    if [ -z "$dashboard_pass" ]; then
        if [ -f "${ROOT_DIR}/dynamic/dashboard-users" ] && [ -s "${ROOT_DIR}/dynamic/dashboard-users" ]; then
            ok "dynamic/dashboard-users exists — keeping the current dashboard password"
        else
            dashboard_pass="$(gen_password 24)"
            generated=1
        fi
    fi
elif [ -n "$DASHBOARD_PASSWORD_ARG" ]; then
    warn "the dashboard is disabled (DASHBOARD_HOST is empty) — --dashboard-password ignored"
fi

if [ -n "$current_dashboard" ] && [ -f "${ROOT_DIR}/dynamic/dashboard-users" ]; then
    # An existing file is not rewritten when the password is kept, but Traefik
    # still has to be able to read it as the unprivileged container user.
    align_owner "${ROOT_DIR}/dynamic/dashboard-users"
fi

if [ -n "$current_dashboard" ] && [ -n "$dashboard_pass" ]; then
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
    align_owner "${ROOT_DIR}/dynamic/dashboard-users"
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
if [ -n "$current_dashboard" ]; then
    cat <<EOF
  Dashboard:  https://${current_dashboard}   (user: ${dashboard_user})
EOF
    if [ "$generated" = "1" ]; then
        cat <<EOF
  Password:   ${dashboard_pass}     <-- shown once, save it now
              (regenerate any time: make passwd)
EOF
    fi
else
    cat <<EOF
  Dashboard:  disabled (DASHBOARD_HOST is empty — no api router is created)
EOF
fi
cat <<EOF

  Next:
    make up                  # start the edge (HTTPS on $(env_get WEB_PORT_EXTERNAL 80)/$(env_get WEBSECURE_PORT_EXTERNAL 443))
    make new-store DOMAIN=shop.example.com   # scaffold a DockerCart store in ${SHOPS_DIR:-${HOME}/dockercart-stores}
    make doctor             # diagnostics once at least one store runs
EOF
