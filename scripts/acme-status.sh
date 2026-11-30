#!/usr/bin/env bash
#
# make acme-status — what certificates does this Traefik hold, and when do they
# expire?
#
# Reads the ACME storage files (certs/acme*.json) directly — no container, no
# network, no ACME account needed. Use it to answer "which shops already have a
# certificate", "is anything expiring this week", "did the staging run really
# issue a cert".
#
# Format reminder: Traefik stores one account + certificate list per resolver, so
# the file maps resolver -> certificates. A domain that is missing here has never
# completed a challenge (see docs/troubleshooting.md).
#
# Flags:
#   --json              machine-readable output
#   --warn-days N       mark certificates expiring within N days (default 21)

set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

MODE_JSON=0
WARN_DAYS=21
while [ "$#" -gt 0 ]; do
    case "$1" in
        --json)      MODE_JSON=1; shift ;;
        --warn-days) WARN_DAYS="${2:-21}"; shift 2 ;;
        -h|--help)   sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)           die "unknown argument: $1 (see --help)" ;;
    esac
done

command -v python3 >/dev/null 2>&1 || die "python3 is required to parse the ACME store"
command -v openssl >/dev/null 2>&1 || die "openssl is required to read certificate expiry dates"

load_env
certs_dir="$(env_get CERTS_DIR './certs')"
case "$certs_dir" in
    /*) certs_abs="$certs_dir" ;;
    *)  certs_abs="${ROOT_DIR}/${certs_dir#./}" ;;
esac

[ -d "$certs_abs" ] || die "ACME store ${certs_abs} does not exist — 'make init'"

python3 - "$certs_abs" "$WARN_DAYS" "$MODE_JSON" <<'PY'
import base64
import json
import os
import subprocess
import sys
import tempfile
import time

certs_dir, warn_days, as_json = sys.argv[1], int(sys.argv[2]), sys.argv[3] == '1'

entries = []
problems = []

for name in sorted(os.listdir(certs_dir)):
    if not name.endswith('.json'):
        continue
    path = os.path.join(certs_dir, name)
    try:
        with open(path, encoding='utf-8') as handle:
            raw = handle.read().strip()
        data = json.loads(raw) if raw else {}
    except (OSError, json.JSONDecodeError) as exc:
        problems.append(f'{path}: cannot be parsed ({exc})')
        continue
    if not data:
        continue
    for resolver, store in data.items():
        for cert in (store or {}).get('Certificates') or []:
            domain = cert.get('domain') or {}
            main = domain.get('main') or '?'
            sans = domain.get('sans') or []
            payload = cert.get('certificate')
            expires = None
            subject = None
            if payload:
                with tempfile.NamedTemporaryFile('w', suffix='.pem', delete=False) as tmp:
                    tmp.write(base64.b64decode(payload).decode('utf-8', 'replace'))
                    pem = tmp.name
                try:
                    out = subprocess.run(
                        ['openssl', 'x509', '-in', pem, '-noout', '-enddate', '-subject'],
                        capture_output=True, text=True, check=False)
                    for line in out.stdout.splitlines():
                        if line.startswith('notAfter='):
                            expires = time.mktime(time.strptime(line.split('=', 1)[1].strip(),
                                                                '%b %d %H:%M:%S %Y %Z'))
                        if line.startswith('subject='):
                            subject = line.split('=', 1)[1].strip()
                finally:
                    os.unlink(pem)
            days = None if expires is None else int((expires - time.time()) // 86400)
            entries.append({
                'file': name,
                'resolver': resolver,
                'main': main,
                'sans': sans,
                'subject': subject,
                'expires': None if expires is None else time.strftime('%Y-%m-%d', time.localtime(expires)),
                'days_left': days,
            })

if as_json:
    json.dump({'certificates': entries, 'problems': problems}, sys.stdout, indent=2)
    sys.stdout.write('\n')
    sys.exit(0)

if problems:
    for problem in problems:
        print(f'! {problem}', file=sys.stderr)

if not entries:
    print('no certificate issued yet — no router has completed an ACME challenge')
    print('check: make stores   (is a store routed?)   make doctor   (resolver/DNS/port 80)')
    sys.exit(0)

print(f'{"RESOLVER":<22} {"DOMAIN":<34} {"EXPIRES":<12} {"DAYS":>5}  STATUS')
print(f'{"--------":<22} {"------":<34} {"-------":<12} {"----":>5}  ------')
worst = 0
for entry in sorted(entries, key=lambda e: (e['resolver'], e['main'])):
    days = entry['days_left']
    if days is None:
        status, marker = 'unreadable certificate', '?'
    elif days < 0:
        status, marker = 'EXPIRED', 'X'
        worst = max(worst, 2)
    elif days <= warn_days:
        status, marker = f'renewing soon (<= {warn_days}d)', '!'
        worst = max(worst, 1)
    else:
        status, marker = 'ok', '.'
    sans = entry['sans']
    if len(sans) > 1:
        status += f'  [{len(sans)} names]'
    print(f'{entry["resolver"]:<22} {entry["main"]:<34} {str(entry["expires"] or "-"):<12} '
          f'{"" if days is None else days:>5}  {marker} {status}')

print()
print(f'{len(entries)} certificate(s) across {len({e["resolver"] for e in entries})} resolver(s). '
      'Traefik renews automatically around 30 days before expiry.')
if worst == 1:
    print('! At least one certificate expires soon. If Traefik cannot renew it, check that port 80 '
          'still reaches the proxy and that the store is running.')
elif worst == 2:
    print('X At least one certificate has EXPIRED — browsers will reject those shops.')
sys.exit(1 if worst == 2 else 0)
PY
