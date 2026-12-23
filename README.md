# dockercart-traefik

Traefik v3 edge for a host that runs **many [DockerCart](https://dockercart.net) stores**.

One Traefik instance owns ports 80/443, terminates TLS for every shop, and routes
each store by hostname. The stores stay completely independent — own database, own
cache, own search index, own lifecycle — and only share the external Docker network
`traefik`:

```
                          Internet  :80 / :443
                                    │
                     ┌──────────────▼───────────────┐
                     │  traefik (this repo)         │
                     │  · HTTP-01 / DNS-01 ACME     │
                     │  · dashboard + middleware    │
                     │  · routes by Host(...)       │
                     └──┬─────────┬─────────┬───────┘
                        │  traefik network (external, shared)
          ┌─────────────▼──┐ ┌────▼───────────┐ ┌▼───────────────┐
          │ store: shop-a  │ │ store: shop-b  │ │ store: shop-c  │
          │ nginx → apache │ │ nginx → apache │ │ nginx → apache │
          │ + mariadb      │ │ + mariadb      │ │ + mariadb      │
          │ + redis        │ │ + redis        │ │ + redis        │
          │ + manticore    │ │ + manticore    │ │ + manticore    │
          └────────────────┘ └────────────────┘ └────────────────┘
```

Adding shop number 40 is a directory with its own `.env` plus one command — no
change to this repository, no restart of the other shops, no shared database.

### This is one implementation, not a requirement

DockerCart does not depend on this repository, import it, or care which proxy you
run. It only needs a small, well-defined set of things from whatever sits in front
of it — the table in [The DockerCart contract](#the-dockercart-contract).

That means:

- already running Traefik, nginx, Caddy, HAProxy, a load balancer or your own
  platform? Keep it. Check it against that table and leave this repo alone.
- one shop per host with the built-in nginx and its own certificate? Also fine —
  the Traefik modes are optional.
- starting a new host that will hold many shops, or unhappy with the hand-rolled
  proxy you have? This repository is a ready-made implementation of the contract,
  and the scripts here (`make stores`, `make doctor`, `make new-store`) exist
  because that is the part people get wrong at scale.

Nothing in the list below is a DockerCart feature — it is what this implementation
adds on top of the contract.

- `traefik:v3.8.0`, HTTPS by default on **80/443**, Let's Encrypt out of the box
- ACME resolvers `letsencrypt` and `letsencrypt-staging` as **CLI flags** (DockerCart
  verifies them before every `--traefik --le` start), optional `le-dns` for wildcards
- strict multi-store hygiene: `make stores` lists every routed shop and fails loudly
  on duplicate router names, service names or `Host()` rules
- `make doctor` — one read-only pass over container, resolvers, stores and the
  certificate actually served for each host
- works with Docker + Compose v2 and with rootless Podman (+ podman-compose)

This repository started as a fork of [kdbsoft/traefik](https://github.com/kdbsoft/traefik)
(MIT, © Mykyta Tkachenko) — the single-instance layout is kept, the multi-store
operations are new.

---

## Requirements

| Requirement | Details |
|---|---|
| Engine | Docker Engine 20.10+ with Compose v2, **or** rootful Podman (rootless works for testing, see [Podman](#podman)) |
| Ports | **80** and **443** free on the host (Let's Encrypt HTTP-01 validates on 80; DockerCart derives store URLs from 443) |
| DNS | one A/AAAA record per store pointing at this host (wildcards described in [docs/multi-store.md](docs/multi-store.md)) |
| Tools | `bash`, `openssl`, `python3` (inventory/JSON), `htpasswd` (or Docker, for the dashboard password) |

## Quick start

```bash
git clone https://github.com/kdbsoft/dockercart-traefik.git
cd dockercart-traefik

make init        # .env, `traefik` network, ACME store, (optional) dashboard password
make up          # starts Traefik; validates first and refuses to start on errors
make doctor      # everything green? then onboard the first store
```

`make init` asks for two values and generates the rest (including the container
identity below):

- **Let's Encrypt email** — the ACME account for every shop on this host
- **Dashboard hostname** — e.g. `dashboard.example.com` (DNS it at this host;
  for a local smoke test `dashboard.docker.localhost` + `make dev` needs no DNS)
- dashboard password — generated and printed **once**; re-generate with `make passwd`
  (it recreates the proxy, because the password file is read when the middleware is
  built and the file provider only watches YAML)
- `TRAEFIK_UID` / `TRAEFIK_GID` (and `DOCKER_GID`) — the unprivileged host account
  the Traefik process runs as. Traefik drops **all** capabilities, including
  `CAP_DAC_OVERRIDE`, so it can only read/write `certs/acme*.json` (mode 600) when
  that uid owns them. `make init` uses your host UID/GID on rootful Docker and
  `0:0` on rootless Docker/Podman (where container root is mapped to your host
  user). Do not run `make init` as root unless you intend the edge to run as root.

The dashboard is **optional**. Leave the hostname empty (or enter `none`) and
`make init` writes `DASHBOARD_HOST=` — no `api` router, no certificate request, no
password file. `docker-compose.dashboard.yml`, which carries the `api` router
labels, is attached by `make` only when `DASHBOARD_HOST` is set. To turn a running
dashboard off later: clear `DASHBOARD_HOST` in `.env` and `make restart` (the
password file stays on disk, unused). To turn it back on: set the host and
`make passwd`.

Then, for each shop:

```bash
make new-store DOMAIN=shop-a.example.com
cd ~/dockercart-stores/shop-a
make start ARGS="--traefik --le"
```

`make new-store` refuses a domain or project name that is already routed, checks
that the certificate resolver really exists on the running proxy, clones DockerCart
and writes the four `.env` keys that must be unique or correct:

```env
COMPOSE_PROJECT_NAME=shop-a            # container/network namespace
DOCKERCART_ROUTER_NAME=shop-a          # router + service name inside Traefik
DOCKERCART_DOMAIN=shop-a.example.com   # the Host() rule and the certificate
TRAEFIK_CERTRESOLVER=letsencrypt       # must exist on this proxy
```

Verify from the edge repository:

```bash
make stores          # shop-a → shop-a.example.com, websecure, letsencrypt
make acme-status     # certificate issued, expiry date
make doctor          # real certificate served for shop-a.example.com
```

## The DockerCart contract

Everything below is what DockerCart expects from **any** proxy in the `--traefik`
modes — these are platform requirements, not choices of this repository. Break one
and the failure is quiet (a 404, or the proxy's default self-signed certificate)
rather than loud, which is why `make doctor` checks each of them here.

The last column says where this repository sets it. Yours will set it elsewhere.

| Expectation | Why | Where it is set here |
|---|---|---|
| External network **`traefik`** | stores declare `networks.traefik.external: true` | `docker-compose.yml`, `TRAEFIK_NETWORK` |
| Entrypoints **`web`** (:80) and **`websecure`** (:443) | store labels reference them by name | `--entryPoints.web*` on unprivileged `:8000`/`:8443`, published as host 80/443 |
| Resolver **`letsencrypt`** (+ optional `letsencrypt-staging`, `le-dns`) | `TRAEFIK_CERTRESOLVER` default in DockerCart | `--certificatesresolvers.*` |
| Resolver names on the **command line** | DockerCart greps `docker inspect .Args` and aborts on a mismatch | all static config is CLI flags, no static YAML file |
| Container named **`traefik`** | `docker logs traefik`, `TRAEFIK_CONTAINER_NAME` default | `TRAEFIK_CONTAINER_NAME` |
| Host port **443 published** | post-start certificate probe on `127.0.0.1:443` | `WEBSECURE_PORT_EXTERNAL` |
| `--providers.docker.network=traefik` | store containers are multi-homed; the wrong IP = 502 | `TRAEFIK_NETWORK` |
| Unique router/service name per store | Traefik's docker provider is **one flat namespace** across all stores | `make new-store`, `make stores ARGS=--check` |
| `DOCKERCART_HTTP_PORT=80`, `HTTPS_PORT=443` | store URLs are derived from them | `make new-store` |

Traefik must **not** duplicate what the store's nginx already does: DockerCart's
nginx sends HSTS, X-Frame-Options, X-Content-Type-Options, COOP and Referrer-Policy,
and compresses its own responses. The middlewares in `dynamic/` are therefore opt-in
rather than attached globally (Traefik has no global middleware anyway).

Nothing in the contract mentions DockerCart specifically: any container on the
host that sets `traefik.enable=true` gets routed, whatever project it belongs to.
`exposedByDefault=false` means untouched containers are ignored, so this proxy can
sit next to other applications (and other compose projects) that publish their own
labels — `make stores` lists them all and only complains about real conflicts:
the same router name, service name or `Host()` claimed twice.

## Certificates

| Resolver | Challenge | When to use |
|---|---|---|
| `letsencrypt` | HTTP-01 on port 80 | default; every shop with a public domain |
| `letsencrypt-staging` | HTTP-01 on port 80 | while wiring DNS/Cloudflare — untrusted certs, real rate limits untouched |
| `le-dns` (`DNS=1`) | DNS-01 via your provider | no port 80, or one `*.example.com` wildcard for many shops |

```bash
make up DNS=1                       # adds the le-dns resolver (needs CF_DNS_API_TOKEN etc. in .env)
TRAEFIK_CERTRESOLVER=le-dns         # in the store's .env
```

Wildcard certificates need the extra `tls.domains` labels — copy
[`examples/wildcard-store.yml`](examples/wildcard-store.yml) into the store.

Let's Encrypt rate limits are per **registered domain**, so 30 shops on 30 *zones*
are fine, while 30 shops on `*.example.com` share one budget:

| Limit | Value | Consequence for many shops |
|---|---|---|
| Certificates per registered domain | 50 / week | HTTP-01 per shop is fine on separate zones |
| Duplicate certificates | 5 / week | do not delete `certs/acme.json`, do not repeat failed runs — use `letsencrypt-staging` while testing |
| Failed validations | 5 / account / hostname / hour | a broken DNS record must be fixed, not retried |

`make backup-acme` snapshots the ACME store (account key + all certificates). Losing
it forces a re-issue of every certificate at once — the most common way to brick a
multi-store host for a week.

## Middlewares (`dynamic/`)

Opt-in per store, referenced from a label as `name@file` — see
[`examples/store-labels.yml`](examples/store-labels.yml):

| Middleware | Use |
|---|---|
| `dashboard-auth@file` | dashboard BasicAuth (already attached to the dashboard router) |
| `compress@file` | gzip/zstd where the store's nginx does not compress |
| `redirect-to-https@file` | per-router redirect when the edge runs `HTTP_ONLY=1` |
| `rate-limit-store@file` | token bucket — **one bucket per middleware**, give each shop its own file |
| `secure-headers@file` | for non-DockerCart backends (DockerCart's nginx already sends them) |
| `forwarded-headers@file` | only behind another trusted L7 proxy |

`dynamic/tls-options.yml` holds the TLS profiles: `default` (TLS 1.2+, applied to
every router that does not ask for something else) and `modern` (TLS 1.3 only,
`…tls.options=modern@file`). Editing a file in `dynamic/` applies within seconds —
no restart.

## Security

- When `DASHBOARD_HOST` is set, the dashboard is served over HTTPS with BasicAuth
  and **fails closed** if `dynamic/dashboard-users` is missing. With an empty
  `DASHBOARD_HOST` the `api` router is not created at all. Restrict it further by copying
  [`examples/dashboard-allowlist.yml`](examples/dashboard-allowlist.yml) into
  `dynamic/` and setting `DASHBOARD_MIDDLEWARES=dashboard-auth@file,dashboard-allowlist@file`.
- The engine socket is mounted **read-only**; Traefik needs to read container
  metadata, nothing more. `no-new-privileges`, `cap_drop: ALL` and a read-only root
  filesystem (`tmpfs: /tmp`) limit the blast radius of a proxy compromise.
- The container listens on unprivileged `:8000`/`:8443` (host ports 80/443 are
  published to them) and runs as `TRAEFIK_UID`/`TRAEFIK_GID` (your host account on
  rootful Docker, `0:0` mapped to your host user on rootless engines). Because
  `cap_drop: ALL` removes `CAP_DAC_OVERRIDE`, `make init` aligns the owner of
  `certs/` and `dynamic/dashboard-users` with that uid (and adds the socket's GID
  via `group_add`). `make preflight`/`make doctor` fail loudly on an owner mismatch
  instead of letting Traefik silently disable its ACME resolvers.
- Read-only access to the socket is still root-equivalent on the host. On a
  multi-tenant box, put a socket proxy in front of it or run the edge on its own host.
- `certs/` and `dynamic/dashboard-users` are mode 600/700 and git-ignored.
- The `--traefik --ssl` DockerCart mode asks for the resolver `selfsigned`, which does
  not exist here on purpose: Traefik then serves its own default certificate
  (self-signed, browser warning). Use it for staging only; use
  `letsencrypt-staging` when you want a real (untrusted) chain.

## Operations

```bash
make logs                 # follow Traefik (access log included), TAIL=500 for more
make status               # container state + healthcheck
make restart              # recreate after .env/compose changes
make stores               # who is routed, by which router, with which certificate
make stores ARGS=--check  # same, but exit 1 on duplicate router/service/Host names
make acme-status          # certificates and expiry, exit 1 if any expired
make backup-acme          # snapshot certs/ (cron: 0 4 * * * cd <repo> && make backup-acme)
make upgrade V=v3.8.1     # pin a new Traefik, pull, recreate, re-run doctor
make lint test            # what CI runs: shellcheck, compose render, fixtures
```

Systemd (survives reboot, restarts on failure): see
[`systemd/traefik.service`](systemd/traefik.service) — it runs the same
preflight → `compose up` → `compose down` sequence as the Makefile targets.

Stores are **not** managed from here: each one keeps its own `make start/stop` in its
own directory. The edge only routes whatever is running.

### Podman

Rootless Podman needs two things: the socket path and (on Fedora/RHEL) SELinux off
for this container. Both are packaged:

```bash
# .env
DOCKER_SOCK=/run/user/1000/podman/podman.sock

make up PODMAN=1          # or let it auto-detect (docker --version → podman)
```

Rootless Podman cannot bind ports below 1024 unless
`net.ipv4.ip_unprivileged_port_start=0`; for a local test use
`WEB_PORT_EXTERNAL=8080` / `WEBSECURE_PORT_EXTERNAL=8443` in `.env`.
Inside the container Traefik always uses unprivileged `:8000`/`:8443`; on
rootless engines `make init` sets `TRAEFIK_UID=0` / `TRAEFIK_GID=0`, because
container uid 0 is mapped to your host user and can read `certs/` directly.

## Troubleshooting

| Symptom | Most likely cause | Fix |
|---|---|---|
| `404 page not found` for a shop | store not on the `traefik` network, no `traefik.enable=true`, or another store owns the same `Host()` | `make stores` (it prints the conflict), `make doctor` |
| Two shops, one of them dead | both use the default router name `dockercart` — Traefik has one namespace for all containers | give each a unique `DOCKERCART_ROUTER_NAME`, `make restart` in that store |
| `docker logs dockercart_nginx` fine, browser gets no cert | Traefik serves `TRAEFIK DEFAULT CERT` — resolver mismatch or ACME never ran | `make doctor`, `make acme-status`, `docker logs traefik \| grep -i acme` |
| DockerCart `make start ARGS="--traefik --le"` aborts before starting | its preflight could not find `TRAEFIK_CERTRESOLVER` in `docker inspect traefik .Args` | resolver must be a **CLI flag** (it is here); check the name in the store's `.env` |
| Cloudflare `Error 526` | origin certificate is Traefik's default one, or the zone is `Flexible` | fix the certificate; Cloudflare SSL mode **Full (strict)** |
| `make up` refuses: "TCP port 80 is already in use" | another proxy (nginx, apache, an old Traefik) | stop it, or change `WEB_PORT_EXTERNAL` for tests |
| Store restart-loops behind the proxy | the store's own problem (nginx log permissions, DB healthcheck) | `docker logs dockercart_nginx --tail 50`, then DockerCart's `make doctor` |
| Traefik log: `permission denied` on `/certs/acme*.json`, resolvers disabled | `certs/` owned by a different uid than the container runs as (`cap_drop: ALL` has no `CAP_DAC_OVERRIDE`) | `make init` (writes `TRAEFIK_UID`/`TRAEFIK_GID` and fixes ownership if run as root), `make doctor` |
| ACME fails with "connection refused" on 80 | DNS not pointing here yet, firewall, or Cloudflare "Always Use HTTPS" redirecting the challenge | `curl -I http://shop-a.example.com/.well-known/acme-challenge/probe` must reach the origin |

Full table with commands: [docs/troubleshooting.md](docs/troubleshooting.md).

## Documentation

| Document | Content |
|---|---|
| [docs/multi-store.md](docs/multi-store.md) | running 10–100 shops: naming, DNS and wildcard strategy, sizing, onboarding/offboarding checklists, HTTP-only stores, upgrade order |
| [docs/troubleshooting.md](docs/troubleshooting.md) | symptom → cause → command, ACME and Cloudflare specifics |
| [examples/](examples/) | store label overrides, wildcard TLS, dashboard allowlist |
| [DockerCart docs](https://dockercart.net) | the platform itself |

## Compatibility

| Component | Compatibility |
|---|---|
| DockerCart | any version that supports the `traefik` network mode (`make start ARGS="--traefik --le"`); this repository is one implementation of that mode's requirements, not a dependency |
| Traefik | pinned to `v3.8.0`; `make upgrade V=v3.7.20` rolls back to the 3.7 line if needed (no config differences for this setup) |

If you run your own proxy instead, the only things to honour are the contract
above: the shared network name, the `web`/`websecure` entrypoints, an ACME
resolver name that matches each store's `TRAEFIK_CERTRESOLVER`, published 80/443,
and a router/service name unique per store.

## License

GNU General Public License v3.0 — see [LICENSE](LICENSE), matching the DockerCart
platform itself.

This repository started as a fork of [kdbsoft/traefik](https://github.com/kdbsoft/traefik)
(MIT, © 2025 Mykyta Tkachenko) and reuses its structure. That upstream code is
incorporated under the GPL here; the original MIT notice is preserved, with the
change history, in [NOTICE](NOTICE).
