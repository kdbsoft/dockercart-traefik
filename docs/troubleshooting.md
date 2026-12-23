# Troubleshooting

Start with the three read-only commands; they cover almost everything:

```bash
make doctor          # 1 container  2 resolvers  3 dynamic config  4 stores  5 certificates
make stores          # who is routed, with which router/entrypoint/resolver (+ conflicts)
make acme-status     # certificates that actually exist, and their expiry
```

`make doctor` exits non-zero on any blocking problem, so it is safe in cron/CI.

---

## A shop returns `404 page not found`

Traefik answered, but no router matched. In order of likelihood:

| Check | Command | Meaning when it fails |
|---|---|---|
| Is the store's container routed at all? | `make stores` | the container is missing from the table → no `traefik.enable=true`, or it is not on the shared network ("not on shared network" is printed next to it) |
| Does the router exist with the right rule? | `docker inspect dockercart_nginx --format '{{json .Config.Labels}}' \| python3 -m json.tool` | labels missing → the store was started in the wrong mode (`make start ARGS="--traefik --le"` writes them) |
| Two stores with one `Host()`? | `make stores` (conflicts section) | both claim the domain; Traefik picks by rule specificity, the other shop is unreachable |
| Two stores with the same router name? | `make stores` (conflicts section) | Traefik keeps one definition and the other shop's router silently vanishes |
| Is the request even reaching this host? | `curl -I --resolve shop-a.example.com:80:127.0.0.1 http://shop-a.example.com/` | if this answers and the public IP does not, DNS/firewall/CDN is in the way |

Router name collisions are the classic multi-store bug because DockerCart's default
is the same for every store. Fix in the store:

```bash
cd ~/dockercart-stores/shop-b
# .env
COMPOSE_PROJECT_NAME=shop-b
DOCKERCART_ROUTER_NAME=shop-b
# then
make restart
```

## `502 Bad Gateway` / `503` for one shop

Traefik reached the container but the upstream did not answer.

```bash
docker ps --filter name=dockercart_nginx              # is it up?
docker logs dockercart_nginx --tail 50                # nginx or apache error
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: shop-a.example.com' http://127.0.0.1/  # bypass Traefik? no — use the store's own port
```

Common causes:

- the store is still booting (first start imports the seed database: a few minutes)
- nginx restart-looping on its log directory (`open() "…/error.log" failed (13: Permission denied)` → `cd <store> && make restart`, its entrypoint fixes ownership)
- MariaDB unhealthy → `docker logs dockercart_mariadb --tail 50`; DockerCart's
  `make start` waits for `service_healthy` and hangs instead of failing loudly
- the store was started with `podman-compose` and `.env` contains nested `${VAR}`
  references (podman-compose does not expand them) → use flat values

## `TRAEFIK DEFAULT CERT` instead of a real certificate

Traefik is serving its built-in self-signed certificate: the router asked for a
resolver it does not have, or the challenge never completed.

```bash
make doctor                                    # prints the resolvers the RUNNING proxy has
openssl s_client -connect 127.0.0.1:443 -servername shop-a.example.com </dev/null 2>/dev/null \
  | openssl x509 -noout -subject                # CN = TRAEFIK DEFAULT CERT → not issued
docker logs traefik --tail 200 | grep -iE 'acme|certificate resolver'
```

| Cause | Evidence | Fix |
|---|---|---|
| Store's `TRAEFIK_CERTRESOLVER` names a resolver that does not exist | Traefik log: `Router uses a nonexistent certificate resolver`; DockerCart's preflight aborts before starting | set the name to one of `make doctor`'s resolvers; `make restart` in the store |
| Resolver defined only in a YAML file | `make doctor` says "no --certificatesresolvers.<name>.* flag" | this repository keeps every resolver on the command line on purpose — CLI flags are what DockerCart verifies |
| HTTP-01 cannot reach port 80 | log: `connection refused` / `timeout` during `http-01` challenge | open 80, remove the "Always Use HTTPS" redirect for the challenge path, check the DNS A record |
| Rate limited | log: `too many certificates`, `rate limit` | wait, or switch the store to `letsencrypt-staging` while testing |
| ACME store not writable | log: `unable to write acme.json` / permission denied | check ownership: Traefik runs with `cap_drop: ALL` (no `CAP_DAC_OVERRIDE`) as `TRAEFIK_UID`/`TRAEFIK_GID`; `make init` aligns `certs/acme*.json` owner and mode 600, `make doctor` reports any uid mismatch |
| Resolvers disabled right after start | log: `error opening acme.json: permission denied` from a root container whose certs are owned by the host user | run `make init` (on rootful Docker it sets `TRAEFIK_UID=$(id -u)` / `TRAEFIK_GID=$(id -g)` and rewrites `.env`; on rootless engines it keeps `0:0`) |

Verify the challenge path reaches the origin **without** following redirects:

```bash
curl -sI http://shop-a.example.com/.well-known/acme-challenge/probe
# expected: HTTP/1.1 404 from Traefik (no ACME token issued yet) — NOT a 301 to https
```

## Cloudflare `Error 526` / `521` / redirect loops

| Symptom | Cause | Fix |
|---|---|---|
| 526 "invalid SSL certificate" | origin serves Traefik's default certificate | fix the certificate (section above) |
| 521 "web server is down" | Cloudflare cannot connect to origin 443 | check the edge is running and 443 is open |
| redirect loop | zone SSL mode `Flexible` while the origin redirects to https | set **Full (strict)** |
| ACME challenge never validates | "Always Use HTTPS" redirects `/.well-known/acme-challenge/` | Traefik handles the challenge before the redirect, but the CDN must not rewrite it — allow HTTP to the origin, or move the store to `le-dns` |

## `make up` refuses to start

`make up` runs the preflight first and stops on blocking problems.

| Message | Fix |
|---|---|
| `TCP port 80 is already in use` | stop the other listener (`ss -ltnp \| grep :80`) — host nginx/apache, or an older Traefik container |
| `no .env — run 'make init'` | `make init` |
| `LETSENCRYPT_EMAIL is empty or still a placeholder` | set it: it is the ACME account for every shop |
| `engine socket … does not exist` | Docker: `/var/run/docker.sock`; rootless Podman: `DOCKER_SOCK=/run/user/$(id -u)/podman/podman.sock` |
| `network 'traefik' is missing` | `make init` (or `docker network create traefik`) |
| `dynamic/dashboard-users is missing` | `make passwd` (only when `DASHBOARD_HOST` is set) |
| `certs/acme.json must be mode 600` | `chmod 600 certs/acme.json` |
| `certs/acme.json is owned by uid … but Traefik runs as …` | `make init` as the owning user, or `sudo chown -R <TRAEFIK_UID>:<TRAEFIK_GID> certs/` — `cap_drop: ALL` removes `CAP_DAC_OVERRIDE`, so a root container cannot read mode-600 files owned by another uid |
| rootless Podman cannot bind 80/443 | run rootful Docker, or set `WEB_PORT_EXTERNAL=8080` / `WEBSECURE_PORT_EXTERNAL=8443` for a test (inside the container Traefik uses 8000/8443 regardless) |

## Dashboard

| Symptom | Cause | Fix |
|---|---|---|
| 404 on the dashboard host | `dashboard-auth@file` cannot read `dynamic/dashboard-users` (fail-closed) | `make passwd` |
| 401 and the password is unknown | generated once by `make init` | `make passwd` (prints a new password once and recreates the proxy) |
| New password does not work | the users file is read when the middleware is built, and the file provider only watches YAML files | `make restart` after editing `dynamic/dashboard-users` by hand |
| Certificate error on `dashboard.*` | DNS not set, or `ACME_RESOLVER` not among the running resolvers | `make doctor` |
| Want to restrict access by network | — | copy `examples/dashboard-allowlist.yml` into `dynamic/`, set `DASHBOARD_MIDDLEWARES=dashboard-auth@file,dashboard-allowlist@file`, `make restart` |
| Want no dashboard at all | — | leave `DASHBOARD_HOST=` empty in `.env` (or enter `none` in `make init`), then `make restart` — the `api` router is not created |

## Store-side complaints

| Symptom | Cause | Fix |
|---|---|---|
| Store URLs / images point at `http://dockercart.local` | store `.env` still has the template domain, or `DOCKERCART_SSL_ENABLED` is stale | set `DOCKERCART_DOMAIN` and restart in the TLS mode (`--traefik --le`) |
| Mixed content warnings in the browser | store emits `http://` URLs because it thinks it is not behind TLS | restart with `--traefik --le` (or `--ssl`); the mode sets `DOCKERCART_SSL_ENABLED=true` |
| Images/shop links include `:8080` | `DOCKERCART_HTTP_PORT`/`HTTPS_PORT` are not 80/443 — the edge owns the real ports | set them back to 80/443 in the store's `.env`, `make restart` |
| Store unreachable after moving to a new host | new host has a different `acme.json`, so certificates must be re-issued | let ACME run (ports 80/443 open), do **not** copy `acme.json` between hosts |

## Logs worth grepping

```bash
docker logs traefik --tail 300 2>&1 | grep -iE 'error|acme|resolver|duplicate'
docker logs traefik --tail 300 2>&1 | grep -i 'nonexistent certificate resolver'
docker logs dockercart_nginx --tail 100
docker logs dockercart_apache --tail 100
```

Traefik logs JSON by default (`LOG_FORMAT=json` in `.env`); pipe through `python3 -m
json.tool` or `jq` when you need to read a lot of them. Access logs carry
`RequestHost`, so `docker logs traefik | grep shop-a` isolates one store.
