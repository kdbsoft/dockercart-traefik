#!/usr/bin/env bash
#
# make doctor — read-only diagnostics for the whole edge.
#
# Answers, in order:
#   1. preflight          engine, .env, network, ports, socket, ACME store, compose validity
#   2. container          is the Traefik container up and does its own healthcheck pass?
#   3. resolvers          which ACME resolvers does the RUNNING Traefik actually have?
#                         (this is the exact list DockerCart's start.sh validates against)
#   4. file provider      did Traefik parse dynamic/ without errors?
#   5. stores             inventory + duplicate router/service/Host() conflicts
#   6. certificates       per routed host: is a real certificate served, or Traefik's default?
#
# Nothing is started, stopped or reconfigured. Safe to run on a busy host.
#
# Flags:
#   --no-cert   skip the per-host TLS probes (no openssl / no published 443)

set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

SKIP_CERT=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-cert) SKIP_CERT=1; shift ;;
        -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

setup_engine
load_env

FAILURES=0
fail() { err "$*"; FAILURES=$((FAILURES + 1)); }

traefik_ct="$(env_get TRAEFIK_CONTAINER_NAME 'traefik')"
tls_port="$(env_get WEBSECURE_PORT_EXTERNAL 443)"
network="$(env_get TRAEFIK_NETWORK 'traefik')"

head1 "dockercart-traefik $(repo_version) — doctor"

# ------------------------------------------------------------- 1. preflight ---
if ! "$(dirname "$0")/preflight.sh" --quiet; then
    FAILURES=$((FAILURES + 1))
fi

# ------------------------------------------------------------- 2. container ---
head1 "container"
if container_running "$traefik_ct"; then
    image="$("$DOCKER" inspect "$traefik_ct" --format '{{.Config.Image}}' 2>/dev/null || echo unknown)"
    ok "${traefik_ct} is running (image: ${image})"
    # shellcheck disable=SC2016 # go-template placeholders are literal here
    if "$DOCKER" inspect "$traefik_ct" --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' 2>/dev/null \
        | grep -qw -- "$network"; then
        ok "attached to the shared network '${network}'"
    else
        fail "${traefik_ct} is not attached to '${network}' — stores on that network are unreachable even if they are routed"
    fi
    state="$("$DOCKER" inspect "$traefik_ct" --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' 2>/dev/null || echo unknown)"
    case "$state" in
        healthy) ok "healthcheck: healthy" ;;
        starting) warn "healthcheck: starting (ACME/store config still loading)" ;;
        none) warn "healthcheck: not configured — was the container started from docker-compose.yml?" ;;
        *) fail "healthcheck: ${state} — 'docker logs ${traefik_ct} --tail 50'" ;;
    esac
    restarts="$("$DOCKER" inspect "$traefik_ct" --format '{{.RestartCount}}' 2>/dev/null || echo 0)"
    [ "${restarts:-0}" = "0" ] || warn "container restarted ${restarts} time(s) — 'docker logs ${traefik_ct} --tail 100'"
else
    fail "${traefik_ct} is not running — 'make up'"
fi

# ------------------------------------------------------------- 3. resolvers ---
head1 "ACME resolvers (what DockerCart validates against)"
resolvers=''
if container_exists "$traefik_ct"; then
    # Same detection as DockerCart's scripts/traefik-resolver.sh: resolver names
    # only show up in the arguments if they are passed as CLI flags.
    resolvers="$("$DOCKER" inspect "$traefik_ct" --format '{{json .Args}}' 2>/dev/null \
        | grep -oE -- '--certificatesresolvers\.[A-Za-z0-9_-]+\.' \
        | cut -d. -f2 | sort -u || true)"
fi
if [ -z "$resolvers" ]; then
    fail "no --certificatesresolvers.<name>.* flag on ${traefik_ct} — a resolver defined only in a YAML file is invisible to DockerCart and every '--traefik --le' start aborts"
else
    while IFS= read -r r; do
        [ -n "$r" ] && printf '  %s\n' "$r"
    done <<< "$resolvers"
    if [ -n "$(env_get DASHBOARD_HOST '')" ]; then
        dashboard_resolver="$(env_get ACME_RESOLVER 'letsencrypt')"
        if ! printf '%s\n' "$resolvers" | grep -qx -- "$dashboard_resolver"; then
            fail "ACME_RESOLVER=${dashboard_resolver} is not among the running resolvers — the dashboard certificate will never be issued"
        fi
    fi
fi

if [ -n "${DOCKER:-}" ] && container_exists "$traefik_ct"; then
    if "$DOCKER" logs "$traefik_ct" --tail 500 2>&1 | grep -qi 'nonexistent certificate resolver'; then
        fail "Traefik logs 'nonexistent certificate resolver' — a store references a resolver that does not exist (check each store's TRAEFIK_CERTRESOLVER)"
    else
        ok "no 'nonexistent certificate resolver' errors in the last 500 log lines"
    fi
    if "$DOCKER" logs "$traefik_ct" --tail 500 2>&1 | grep -qiE 'error while parsing|command traefik error'; then
        warn "Traefik logged a configuration error — 'docker logs ${traefik_ct} --tail 100 | grep -i error'"
    fi
fi

# --------------------------------------------------- 4. dynamic file provider ---
head1 "dynamic configuration"
if [ -d "${ROOT_DIR}/dynamic" ]; then
    files=$(find "${ROOT_DIR}/dynamic" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' -o -name '*.toml' \) 2>/dev/null | wc -l)
    ok "${files} file-provider file(s) in dynamic/"
    if [ -z "$(env_get DASHBOARD_HOST '')" ]; then
        ok "dashboard disabled (DASHBOARD_HOST is empty — no password file needed)"
    elif [ -s "${ROOT_DIR}/dynamic/dashboard-users" ]; then
        ok "dashboard password file present ($(wc -l < "${ROOT_DIR}/dynamic/dashboard-users" | tr -d ' ') user)"
    else
        fail "dynamic/dashboard-users is missing or empty — the dashboard router is dropped (fail-closed); run 'make passwd'"
    fi
else
    fail "dynamic/ is missing — the container mounts a stale path and the file-provider middlewares are gone"
fi

# ---------------------------------------------------------------- 5. stores ---
head1 "stores"
if ! "$(dirname "$0")/stores.sh" --check; then
    FAILURES=$((FAILURES + 1))
fi

# ---------------------------------------------------------- 6. certificates ---
if [ "$SKIP_CERT" = "0" ]; then
    head1 "edge certificates (127.0.0.1:${tls_port})"
    if ! command -v openssl >/dev/null 2>&1; then
        warn "openssl not installed — skipping certificate probes"
    elif ! command -v python3 >/dev/null 2>&1; then
        warn "python3 not installed — skipping certificate probes (needs it to read the inventory)"
    else
        hosts_list="$("$(dirname "$0")/stores.sh" --json 2>/dev/null \
            | python3 -c '
import json, sys
data = json.load(sys.stdin)
seen = set()
for container in data.get("containers", []):
    for router in container.get("routers", []):
        rule = router.get("rule", "")
        while "Host(" in rule:
            _, _, rest = rule.partition("Host(")
            inside, _, rule = rest.partition(")")
            for host in inside.replace("`", "").split(","):
                host = host.strip()
                if host and "*" not in host and host not in seen:
                    seen.add(host)
                    print(host)
' 2>/dev/null || true)"

        if [ -z "$hosts_list" ]; then
            warn "no routed host found (no container with traefik.enable=true yet)"
        else
            while IFS= read -r host; do
                [ -n "$host" ] || continue
                subject="$(timeout 10 openssl s_client -connect "127.0.0.1:${tls_port}" -servername "$host" </dev/null 2>/dev/null \
                    | openssl x509 -noout -subject 2>/dev/null || true)"
                case "$subject" in
                    '') warn "${host}: no TLS answer on 127.0.0.1:${tls_port} (different host, or the port is not published)" ;;
                    *'TRAEFIK DEFAULT CERT'*)
                        fail "${host}: Traefik serves its DEFAULT self-signed certificate — no certificate was issued (resolver mismatch, DNS, or port 80 unreachable)" ;;
                    *) ok "${host}: ${subject#subject=}" ;;
                esac
            done <<< "$hosts_list"
        fi
    fi
fi

# ------------------------------------------------------------------ summary ---
head1 "summary"
if [ "$FAILURES" -eq 0 ]; then
    ok "no blocking problem found"
    exit 0
fi
fail "${FAILURES} blocking problem(s) found — fix them top to bottom; each section points at the log or file to look at"
exit 1
