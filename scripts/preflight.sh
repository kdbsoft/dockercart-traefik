#!/usr/bin/env bash
#
# make preflight — read-only readiness checks for the edge host.
#
# Reused by `make up` (before starting) and by `make doctor`. Changes nothing:
# every check only reads the host, the engine, the filesystem and the compose
# files.
#
# Exit codes: 0 = no blocking problem (warnings allowed), 1 = blocking problem.
#
# Flags:
#   --quiet   only print problems (used before `make up`)
#   --json    machine-readable result on stdout

set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

QUIET=0
JSON=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --quiet) QUIET=1; shift ;;
        --json)  JSON=1; shift ;;
        -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

ERRORS=0
WARNINGS=0
RESULTS=()

record() {  # record <ok|warn|error> <message>
    local level="$1" msg="$2"
    RESULTS+=("${level}|${msg}")
    case "$level" in
        error) ERRORS=$((ERRORS + 1)); [ "$JSON" = "1" ] || err "$msg" ;;
        warn)  WARNINGS=$((WARNINGS + 1)); [ "$JSON" = "1" ] || warn "$msg" ;;
        *)     [ "$JSON" = "1" ] || [ "$QUIET" = "1" ] || ok "$msg" ;;
    esac
}

emit_json() {
    local first=1 entry level msg
    printf '{"errors":%d,"warnings":%d,"checks":[' "$ERRORS" "$WARNINGS"
    for entry in "${RESULTS[@]}"; do
        level="${entry%%|*}"
        msg="${entry#*|}"
        msg="${msg//\\/\\\\}"
        msg="${msg//\"/\\\"}"
        [ "$first" = "1" ] || printf ','
        first=0
        printf '{"level":"%s","message":"%s"}' "$level" "$msg"
    done
    printf ']}\n'
}

is_port() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

[ "$JSON" = "1" ] || [ "$QUIET" = "1" ] || head1 "preflight"

setup_engine
ENGINE_ROOTLESS=0
engine_is_rootless && ENGINE_ROOTLESS=1

# ------------------------------------------------------------- engine -------
if [ -z "$DOCKER" ]; then
    record error "no docker/podman CLI found — install Docker Engine + Compose v2 (or Podman)"
    [ -z "$DOCKER" ] && { [ "$JSON" = "1" ] && emit_json; exit 1; }
fi
record ok "engine: ${ENGINE}"

if [ "${#COMPOSE[@]}" -eq 0 ]; then
    record error "no compose CLI found (docker compose v2 / podman-compose)"
else
    record ok "compose: ${COMPOSE[*]}"
fi

if [ "$ENGINE_ROOTLESS" = "1" ]; then
    web_port="$(env_get WEB_PORT_EXTERNAL 80)"
    tls_port="$(env_get WEBSECURE_PORT_EXTERNAL 443)"
    if is_port "$web_port" && is_port "$tls_port"; then
        if [ "$web_port" -lt 1024 ] || [ "$tls_port" -lt 1024 ]; then
            record warn "rootless ${ENGINE} cannot publish host ports ${web_port}/${tls_port} unless net.ipv4.ip_unprivileged_port_start=0; use rootful Docker, or raise the ports in .env for local tests"
        fi
    fi
fi

# ----------------------------------------------------------------- .env -----
if [ ! -f "$ENV_FILE" ]; then
    record error "no .env — run 'make init'"
else
    load_env || record error ".env cannot be sourced — check its syntax"
    record ok ".env found"

    email="$(env_get LETSENCRYPT_EMAIL '')"
    case "$email" in
        ''|you@example.com|your-email@example.com)
            record error "LETSENCRYPT_EMAIL is empty or still the template placeholder ($email) — ACME registration will fail; set it in .env" ;;
        *@*.*) record ok "LETSENCRYPT_EMAIL=${email}" ;;
        *) record warn "LETSENCRYPT_EMAIL='${email}' does not look like an email address" ;;
    esac

    dashboard_host="$(env_get DASHBOARD_HOST '')"
    if [ -z "$dashboard_host" ]; then
        # Optional feature: an empty hostname means no dashboard at all
        # (docker-compose.dashboard.yml is not attached, no password needed).
        record ok "dashboard disabled (DASHBOARD_HOST is empty — no api router)"
    else
        case "$dashboard_host" in
            dashboard.example.com)
                record warn "DASHBOARD_HOST is still the template placeholder — set a real hostname or clear it to disable the dashboard" ;;
            *.localhost|*.local|localhost|127.0.0.1)
                record warn "DASHBOARD_HOST=${dashboard_host} is a local name — fine for 'make dev', but no public certificate can be issued for it" ;;
            *) record ok "DASHBOARD_HOST=${dashboard_host}" ;;
        esac

        resolver="$(env_get ACME_RESOLVER 'letsencrypt')"
        case "$resolver" in
            letsencrypt|letsencrypt-staging) record ok "dashboard ACME resolver: ${resolver}" ;;
            le-dns)
                if [ ! -f "${ROOT_DIR}/docker-compose.dns.yml" ]; then
                    record error "ACME_RESOLVER=le-dns needs docker-compose.dns.yml"
                else
                    record warn "ACME_RESOLVER=le-dns — start with DNS=1 so the le-dns resolver exists"
                fi
                ;;
            *) record warn "ACME_RESOLVER=${resolver} is not one of letsencrypt, letsencrypt-staging, le-dns" ;;
        esac
    fi
fi

# ------------------------------------------------------------- networking ---
network="$(env_get TRAEFIK_NETWORK 'traefik')"
if network_exists "$network"; then
    record ok "network '${network}' exists"
else
    record error "network '${network}' is missing — 'make init' (docker network create ${network})"
fi

if [ -f "$ENV_FILE" ]; then
    load_env
    web_port="$(env_get WEB_PORT_EXTERNAL 80)"
    tls_port="$(env_get WEBSECURE_PORT_EXTERNAL 443)"
    traefik_ct="$(env_get TRAEFIK_CONTAINER_NAME 'traefik')"

    our_running=0
    project="$(env_get COMPOSE_PROJECT_NAME 'dockercart-traefik')"
    if container_running "$traefik_ct"; then
        # Is that container really ours? A leftover Traefik from another project
        # (or another edge checkout) owns the name, the ports and the dashboard
        # host — the classic reason a fresh start silently does nothing.
        owner="$(container_project "$traefik_ct")"
        if [ -n "$owner" ] && [ "$owner" != "$project" ]; then
            record error "container name '${traefik_ct}' is taken by compose project '${owner}' — stop it ('cd <that dir> && docker compose down') or set TRAEFIK_CONTAINER_NAME in .env"
        else
            our_running=1
            record ok "container '${traefik_ct}' is running (port checks skipped)"
        fi
    elif container_exists "$traefik_ct"; then
        record warn "container '${traefik_ct}' exists but is stopped — 'make up' recreates it"
    fi

    if [ "$our_running" = "0" ]; then
        for port in "$web_port" "$tls_port"; do
            if host_port_busy "$port"; then
                record error "TCP port ${port} is already in use on this host — stop the other listener (ss -ltnp | grep :${port}) or change WEB_PORT_EXTERNAL/WEBSECURE_PORT_EXTERNAL"
            else
                record ok "TCP port ${port} is free"
            fi
        done
    fi
fi

# ----------------------------------------------------------- docker socket ---
docker_sock="$(env_get DOCKER_SOCK '/var/run/docker.sock')"
if [ -S "$docker_sock" ]; then
    if [ -r "$docker_sock" ] && [ -w "$docker_sock" ]; then
        record ok "engine socket: ${docker_sock}"
    else
        record warn "engine socket ${docker_sock} is not writable by $(id -un) — add the user to the 'docker' group (docker) or use the rootless path in DOCKER_SOCK"
    fi
else
    record error "engine socket ${docker_sock} does not exist — set DOCKER_SOCK in .env (rootless Podman: /run/user/\$(id -u)/podman/podman.sock)"
fi

# -------------------------------------------------------------- ACME files ---
# Traefik runs with cap_drop: ALL (no CAP_DAC_OVERRIDE) as TRAEFIK_UID/GID.
# A mode-600 ACME file owned by another uid is unreadable for Traefik, which
# then disables its ACME resolvers — catch that here instead of at runtime.
traefik_uid="$(env_get TRAEFIK_UID '0')"
traefik_gid="$(env_get TRAEFIK_GID '0')"
uid_ok=1
expected_host_uid="$traefik_uid"
rootless_note=''
case "$traefik_uid" in
    ''|*[!0-9]*) record error "TRAEFIK_UID must be numeric (got: '${traefik_uid}') — 'make init' fixes it"; uid_ok=0 ;;
esac
case "$traefik_gid" in
    ''|*[!0-9]*) record error "TRAEFIK_GID must be numeric (got: '${traefik_gid}') — 'make init' fixes it"; uid_ok=0 ;;
esac
if [ "$uid_ok" = "1" ] && [ "$ENGINE_ROOTLESS" = "1" ]; then
    if [ "$traefik_uid" = "0" ]; then
        expected_host_uid="$(id -u)"
        rootless_note=' via rootless uid mapping'
    else
        record error "TRAEFIK_UID=${traefik_uid} on a rootless engine maps to a subuid, not your host account — set TRAEFIK_UID=0 TRAEFIK_GID=0 (rootless container root maps to your host user)"
    fi
fi

owner_error() {  # owner_error PATH ACTUAL
    record error "${1} is owned by uid ${2}, but Traefik runs as uid ${traefik_uid} on the host as uid ${expected_host_uid}${rootless_note}; cap_drop: ALL removes CAP_DAC_OVERRIDE, so it cannot open mode-600 files owned by another user — run 'make init' as that owner or align TRAEFIK_UID/TRAEFIK_GID and cert ownership"
}

certs_dir="$(env_get CERTS_DIR './certs')"
case "$certs_dir" in
    /*) certs_abs="$certs_dir" ;;
    *)  certs_abs="${ROOT_DIR}/${certs_dir#./}" ;;
esac
if [ -d "$certs_abs" ]; then
    if [ "$uid_ok" = "1" ]; then
        owner="$(stat -Lc '%u' "$certs_abs" 2>/dev/null || echo '?')"
        if [ "$owner" = "$expected_host_uid" ]; then
            record ok "certs directory ${certs_abs} owned by uid ${owner} (container uid ${traefik_uid})"
        else
            owner_error "${certs_abs}" "$owner"
        fi
    fi
    for f in acme.json acme-staging.json acme-dns.json; do
        # acme.json is the production store: mandatory. The other two belong to
        # optional resolvers (staging / DNS-01) and may legitimately be empty.
        if [ ! -f "${certs_abs}/${f}" ]; then
            if [ "$f" = "acme.json" ]; then
                record error "${certs_abs}/${f} is missing — 'make init' creates it"
            fi
            continue
        fi
        mode_bad=0
        case "$(stat -c '%a' "${certs_abs}/${f}" 2>/dev/null || echo '?')" in
            600) : ;;
            *)   record error "${certs_abs}/${f} must be mode 600 (chmod 600) — ACME refuses to write otherwise"; mode_bad=1 ;;
        esac
        owner_ok=1
        owner=''
        if [ "$uid_ok" = "1" ]; then
            owner="$(stat -Lc '%u' "${certs_abs}/${f}" 2>/dev/null || echo '?')"
            if [ "$owner" != "$expected_host_uid" ]; then
                owner_error "${certs_abs}/${f}" "$owner"
                owner_ok=0
            fi
        fi
        if [ "$mode_bad" = "0" ] && [ "$owner_ok" = "1" ]; then
            record ok "${certs_abs}/${f} mode 600, owner uid ${owner}"
        fi
    done
else
    record error "certs directory ${certs_abs} is missing — 'make init' creates it"
fi

# ------------------------------------------------------------- dynamic cfg ---
if [ -z "$(env_get DASHBOARD_HOST '')" ]; then
    record ok "dashboard disabled — no password file needed"
else
    if [ ! -f "${ROOT_DIR}/dynamic/dashboard-users" ] || [ ! -s "${ROOT_DIR}/dynamic/dashboard-users" ]; then
        record warn "dynamic/dashboard-users is missing — the dashboard router will be dropped (fail-closed); run 'make passwd'"
    else
        owner="$(stat -Lc '%u' "${ROOT_DIR}/dynamic/dashboard-users" 2>/dev/null || echo '?')"
        if [ "$uid_ok" = "1" ] && [ "$owner" != "$expected_host_uid" ]; then
            record error "dynamic/dashboard-users is owned by uid ${owner}, but Traefik runs as host uid ${expected_host_uid}${rootless_note}; run 'make init' or 'make passwd' as that user (or fix ownership)"
        else
            record ok "dashboard password file present"
        fi
    fi
fi

if grep -q 'usersFile:' "${ROOT_DIR}/dynamic/middlewares.yml" 2>/dev/null; then
    record ok "file provider config present (dynamic/)"
else
    record warn "dynamic/middlewares.yml has no usersFile entry — the dashboard may be unauthenticated"
fi

# ---------------------------------------------------------- compose validity ---
if [ "${#COMPOSE[@]}" -gt 0 ] && [ -f "$ENV_FILE" ]; then
    build_compose_files
    if compose config -q >/dev/null 2>&1; then
        record ok "compose files validate (${COMPOSE_FILES[*]})"
    else
        record error "compose files do not validate — run 'docker compose ${COMPOSE_FILES[*]} config' and read the error"
    fi
fi

# ------------------------------------------------------------------ output ---
if [ "$JSON" = "1" ]; then
    emit_json
else
    if [ "$QUIET" = "1" ] && [ "$ERRORS" -gt 0 ]; then
        err "${ERRORS} blocking problem(s) — see above"
    fi
    if [ "$QUIET" = "0" ]; then
        printf '\n%s\n' "errors: ${ERRORS}   warnings: ${WARNINGS}"
    fi
fi

[ "$ERRORS" -eq 0 ] || exit 1
exit 0
