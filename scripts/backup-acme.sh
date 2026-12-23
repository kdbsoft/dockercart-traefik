#!/usr/bin/env bash
#
# make backup-acme — snapshot the ACME store.
#
# certs/acme.json holds the ACME account key and every issued certificate. Losing
# it is the most expensive mistake on a multi-store host: all certificates are
# re-issued at once, and Let's Encrypt rate limits (5 duplicate certificates per
# week, 50 per registered domain per week) then block the host for days. It cannot
# be re-downloaded from Let's Encrypt.
#
# Copies are written to ./backups (git-ignored), mode 600, and pruned to the last
# ${KEEP} archives (default 10).
#
# Usage: scripts/backup-acme.sh [-h]

set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

case "${1:-}" in
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    '') : ;;
    *) die "unknown argument: $1 (this script takes no options)" ;;
esac

load_env
certs_dir="$(env_get CERTS_DIR './certs')"
case "$certs_dir" in
    /*) certs_abs="$certs_dir" ;;
    *)  certs_abs="${ROOT_DIR}/${certs_dir#./}" ;;
esac
[ -d "$certs_abs" ] || die "ACME store ${certs_abs} does not exist — nothing to back up"

backups_dir="${ROOT_DIR}/backups"
keep="${KEEP:-10}"
case "$keep" in ''|*[!0-9]*) die "KEEP must be a number (got: ${keep})" ;; esac

mkdir -p "$backups_dir"
chmod 700 "$backups_dir"

stamp="$(date +%Y%m%d-%H%M%S)"
archive="${backups_dir}/acme-${stamp}.tar.gz"

# -C so the archive contains acme.json/acme-staging.json, not absolute paths.
umask 077
tar -czf "$archive" -C "$certs_abs" .
chmod 600 "$archive"

size="$(du -h "$archive" | cut -f1)"
ok "ACME store saved to ${archive} (${size})"

# Prune oldest archives beyond KEEP (names sort chronologically).
# shellcheck disable=SC2012 # archive names are generated here, no spaces/globs
count="$(find "$backups_dir" -maxdepth 1 -type f -name 'acme-*.tar.gz' | wc -l | tr -d ' ')"
if [ "$count" -gt "$keep" ]; then
    excess=$((count - keep))
    # shellcheck disable=SC2012
    # sed prints the first $excess lines but drains stdin, unlike head (which
    # would SIGPIPE sort and, under pipefail, abort the script with 141).
    find "$backups_dir" -maxdepth 1 -type f -name 'acme-*.tar.gz' | sort \
        | sed -n "1,${excess}p" \
        | while IFS= read -r old; do
            rm -f "$old"
            info "pruned $(basename "$old")"
        done
fi

info "restore with: tar -xzf ${archive} -C ${certs_abs} && chmod 600 ${certs_abs}/acme.json"
info "schedule it: 0 4 * * * cd ${ROOT_DIR} && make backup-acme   (crontab -e)"
