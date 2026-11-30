#!/usr/bin/env bash
#
# make stores — inventory of everything Traefik routes on this host.
#
# Reads container labels only (read-only): which DockerCart project a container
# belongs to, its routers (host rule, entrypoints, TLS resolver, middlewares),
# its services (upstream port), whether it is attached to the shared network.
#
# It also answers the question that actually breaks multi-store hosts:
# are two containers claiming the SAME router name, service name or Host()?
# Traefik's docker provider is one flat namespace — the second store that uses
# the default router name wins silently and the first store's domain 404s.
#
# Flags:
#   --json     machine-readable output (needs python3)
#   --check    exit 1 on any conflict (duplicate router/service/host, store not
#              attached to the shared network); prints problems only
#   --quiet    no table, only problems (used by `make doctor`)

set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

MODE_TABLE=1
MODE_JSON=0
MODE_CHECK=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --json)  MODE_JSON=1; MODE_TABLE=0; shift ;;
        --check) MODE_CHECK=1; shift ;;
        --quiet) MODE_TABLE=0; shift ;;
        -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

setup_engine
[ -n "$DOCKER" ] || die "no docker/podman CLI found"

load_env
network="$(env_get TRAEFIK_NETWORK 'traefik')"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
INVENTORY="${TMP}/inventory.tsv"
: > "$INVENTORY"

# rule_hosts RULE — print every hostname a Host(...) matcher in RULE names.
rule_hosts() {
    local rule="$1" h
    printf '%s' "$rule" \
        | grep -oE 'Host\([^)]*\)' 2>/dev/null \
        | sed -e 's/^Host(//' -e 's/)$//' \
        | tr ',' '\n' \
        | while IFS= read -r h; do
            h="${h//\`/}"
            h="${h#"${h%%[![:space:]]*}"}"
            h="${h%"${h##*[![:space:]]}"}"
            [ -n "$h" ] && printf '%s\n' "$h"
        done || true
}

# ---------------------------------------------------------------- collect -----
# Test hook: INVENTORY_FILE=<path> analyses a recorded inventory (the format this
# script writes) instead of the live engine — used by `make test` and CI, where
# no containers exist.
if [ -n "${INVENTORY_FILE:-}" ]; then
    [ -f "$INVENTORY_FILE" ] || die "INVENTORY_FILE=${INVENTORY_FILE} does not exist"
    cp "$INVENTORY_FILE" "$INVENTORY"
fi

containers=''
if [ -z "${INVENTORY_FILE:-}" ]; then
    containers="$("$DOCKER" ps -aq --filter label=traefik.enable=true 2>/dev/null || true)"
fi
[ -n "$containers" ] || containers='' 

for id in $containers; do

    # One inspect per container; US/RS separators keep parsing dependency-free.
    # shellcheck disable=SC2016 # go-template placeholders are literal here
    raw="$("$DOCKER" inspect "$id" --format \
        '{{.Name}}{{"\x1f"}}{{.State.Running}}{{"\x1f"}}{{index .Config.Labels "com.docker.compose.project"}}{{"\x1f"}}{{index .Config.Labels "com.docker.compose.service"}}{{"\x1f"}}{{range $k, $v := .NetworkSettings.Networks}}{{$k}},{{end}}{{"\x1f"}}{{range $k, $v := .Config.Labels}}{{$k}}={{$v}}{{"\x1e"}}{{end}}' 2>/dev/null)"
    [ -n "$raw" ] || continue

    IFS=$'\x1f' read -r cname crunning cproject cservice cnets clabels <<< "$raw"
    cname="${cname#/}"
    cproject="${cproject:-<no-project>}"
    cservice="${cservice:-<no-service>}"
    enable=0
    case ",${cnets}" in *",${network},"*) net_ok=yes ;; *) net_ok=no ;; esac

    # label records are RS-separated
    while IFS= read -r rec; do
        [ -n "$rec" ] || continue
        key="${rec%%=*}"
        val="${rec#*=}"
        case "$key" in
            traefik.enable)
                case "$val" in true|True|1|yes) enable=1 ;; esac
                ;;
            traefik.docker.network)
                printf 'P\t%s\t%s\tdocker.network\t%s\n' "$cname" "$cproject" "$val" >> "$INVENTORY"
                ;;
            traefik.http.routers.*)
                rest="${key#traefik.http.routers.}"
                rname="${rest%%.*}"
                prop="${rest#*.}"
                printf 'R\t%s\t%s\t%s\t%s\t%s\n' "$cname" "$cproject" "$rname" "$prop" "$val" >> "$INVENTORY"
                ;;
            traefik.http.services.*)
                rest="${key#traefik.http.services.}"
                sname="${rest%%.*}"
                prop="${rest#*.}"
                printf 'S\t%s\t%s\t%s\t%s\t%s\n' "$cname" "$cproject" "$sname" "$prop" "$val" >> "$INVENTORY"
                ;;
        esac
    done < <(printf '%s' "$clabels" | tr '\036' '\n')

    [ "$enable" = "1" ] || continue
    printf 'C\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$cproject" "$cname" "$cservice" "$crunning" "${cnets%,}" "$net_ok" >> "$INVENTORY"
done

# ------------------------------------------------------------- conflicts -----
# duplicate router names, duplicate service names, duplicate Host() rules, and
# stores that opted in but are not attached to the shared network.
node="$(command -v python3 || true)"

conflicts="${TMP}/conflicts.txt"
: > "$conflicts"

awk -F'\t' '
    # A router and a service of the SAME container legitimately share a name
    # (DockerCart derives both from DOCKERCART_ROUTER_NAME), so routers and
    # services are counted in separate namespaces: only a name claimed by two
    # DIFFERENT containers is a conflict.
    function claim(bucket, owners, counter, owner, name,   k) {
        k = name SUBSEP owner
        if (k in bucket) return
        bucket[k] = 1
        owners[name] = owners[name] (owners[name] == "" ? "" : " ") owner
        counter[name]++
    }
    $1 == "R" { claim(pair_r, r_owners, r_count, $2, $4) }
    $1 == "S" { claim(pair_s, s_owners, s_count, $2, $4) }
    $1 == "C" { if ($7 == "no") print "container " $3 " (" $2 ") has traefik.enable=true but is not on the shared network \"" "${network}" "\"" }
    END {
        for (k in r_count) {
            if (r_count[k] > 1) print "router name \"" k "\" is claimed by " r_count[k] " containers (" r_owners[k] ") — give every store its own DOCKERCART_ROUTER_NAME"
        }
        for (k in s_count) {
            if (s_count[k] > 1) print "service name \"" k "\" is claimed by " s_count[k] " containers (" s_owners[k] ") — two stores are using the same DOCKERCART_ROUTER_NAME"
        }
    }
' "$INVENTORY" >> "$conflicts" 2>/dev/null || true

# Host-rule conflicts need the matcher parsed, so they are handled row by row.
awk -F'\t' '$1 == "R" && $5 == "rule" { print $2 "\t" $6 }' "$INVENTORY" | while IFS=$'\t' read -r cname rule; do
    while IFS= read -r host; do
        [ -n "$host" ] || continue
        printf '%s\t%s\n' "$host" "$cname"
    done < <(rule_hosts "$rule")
done | sort -u | awk -F'\t' '
    { owners[$1] = owners[$1] " " $2; count[$1]++ }
    END { for (h in owners) if (count[h] > 1) print "host " h " is claimed by " count[h] " containers (" substr(owners[h], 2) ") — two stores must not share a Host() rule" }
' >> "$conflicts"

# --------------------------------------------------------------- output ------
if [ "$MODE_JSON" = "1" ]; then
    [ -n "$node" ] || die "--json needs python3 (table output works without it)"
    "$node" - "$INVENTORY" "$conflicts" <<'PY'
import json
import sys

inventory, conflict_file = sys.argv[1], sys.argv[2]
containers = {}
routers = {}
services = {}

for line in open(inventory, encoding='utf-8'):
    parts = line.rstrip('\n').split('\t')
    if not parts:
        continue
    kind = parts[0]
    if kind == 'C' and len(parts) >= 7:
        containers[parts[2]] = {
            'project': parts[1],
            'container': parts[2],
            'service': parts[3],
            'running': parts[4] == 'true',
            'networks': [n for n in parts[5].split(',') if n],
            'on_shared_network': parts[6] == 'yes',
            'routers': [],
            'services': [],
        }
    elif kind == 'R' and len(parts) >= 6:
        # R and S rows carry the container in field 2 (C rows: project in 2,
        # container in 3) — keep that distinction explicit.
        routers.setdefault(parts[1], {}).setdefault(parts[3], {})[parts[4]] = parts[5]
    elif kind == 'S' and len(parts) >= 6:
        services.setdefault(parts[1], {}).setdefault(parts[3], {})[parts[4]] = parts[5]

for container, props in routers.items():
    if container in containers:
        for name, values in props.items():
            containers[container]['routers'].append({'name': name, **values})
for container, props in services.items():
    if container in containers:
        for name, values in props.items():
            containers[container]['services'].append({'name': name, **values})

conflicts_found = []
try:
    with open(conflict_file, encoding='utf-8') as handle:
        conflicts_found = [line.rstrip('\n') for line in handle if line.strip()]
except OSError:
    pass

json.dump({'containers': list(containers.values()), 'conflicts': conflicts_found},
          sys.stdout, indent=2, sort_keys=True)
sys.stdout.write('\n')
PY
    # --json must be a single document: conflicts live inside it, not after it,
    # and the exit code still reports them (make doctor relies on that).
    if [ -s "$conflicts" ]; then
        exit 1
    fi
    exit 0
elif [ "$MODE_TABLE" = "1" ]; then
    if [ ! -s "$INVENTORY" ]; then
        warn "no container on this host carries traefik.enable=true — no store is routed yet"
        exit 0
    fi
    head1 "stores routed by Traefik (shared network: ${network})"
    printf '%-20s %-28s %-34s %-12s %s\n' 'PROJECT' 'CONTAINER' 'HOST' 'ENTRYPOINT' 'RESOLVER'
    printf '%-20s %-28s %-34s %-12s %s\n' '-------' '---------' '----' '----------' '--------'
    awk -F'\t' '
        $1 == "C" { proj[$3] = $2; run[$3] = $5; net[$3] = $7; next }
        $1 == "R" { val[$2, $5] = $6 }
        END {
            for (c in proj) {
                host = (val[c, "rule"] == "" ? "-" : val[c, "rule"]);
                gsub(/Host\(|\)|`/, "", host);
                gsub(/ *\|\| */, " ", host);
                ep = (val[c, "entrypoints"] == "" ? "-" : val[c, "entrypoints"]);
                res = (val[c, "tls.certresolver"] == "" ? "-" : val[c, "tls.certresolver"]);
                flag = "";
                if (run[c] != "true") flag = flag " (stopped)";
                if (net[c] != "yes") flag = flag " (not on shared network)";
                printf "%-20s %-28s %-34s %-12s %s%s\n", proj[c], c, substr(host, 1, 34), ep, res, flag
            }
        }
    ' "$INVENTORY" | sort
fi

if [ -s "$conflicts" ]; then
    head1 "conflicts"
    while IFS= read -r line; do
        err "$line"
    done < "$conflicts"
    [ "$MODE_CHECK" = "1" ] && exit 1
    exit 0
fi

if [ "$MODE_CHECK" = "1" ]; then
    [ "$MODE_TABLE" = "1" ] || ok "no router/service/host conflicts among $(grep -c '^C' "$INVENTORY" || echo 0) routed containers"
    exit 0
fi

[ "$MODE_TABLE" = "1" ] && ok "no conflicts: router names, service names and Host() rules are unique"
exit 0
