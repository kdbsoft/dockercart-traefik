# Running many DockerCart stores on one host

This is the operating manual for the case the repository exists for: one Traefik
edge, **N** independent DockerCart shops, one host. It covers naming, DNS, sizing,
onboarding and offboarding, plus the failure modes that only appear at N > 1.

- [Scope: one implementation of many](#scope-one-implementation-of-many)
- [Scope: one implementation of many](#scope-one-implementation-of-many)
- [Model](#model)
- [Naming rules](#naming-rules)
- [Sharing the proxy with other projects](#sharing-the-proxy-with-other-projects)
- [DNS strategies](#dns-strategies)
- [Onboarding a store](#onboarding-a-store)
- [HTTP-only and self-signed stores](#http-only-and-self-signed-stores)
- [Offboarding, moving, cloning a store](#offboarding-moving-cloning-a-store)
- [Sizing and resource pressure](#sizing-and-resource-pressure)
- [Backups](#backups)
- [Upgrades](#upgrades)
- [Monitoring a fleet](#monitoring-a-fleet)

## Scope: one implementation of many

Nothing here is required by DockerCart. A stores fleet only needs a proxy that
honours the contract (shared `traefik` network, `web`/`websecure` entrypoints, a
resolver name matching each store's `TRAEFIK_CERTRESOLVER`, published 80/443, and
unique router names).

Use this repository when you want that proxy ready-made, together with the fleet
tooling (`make stores` / `make doctor` / `make new-store`) and the ACME store kept
in one place. Skip it when you already run a proxy you control — Traefik, nginx,
Caddy, an ingress controller, a cloud load balancer: check your setup against the
contract table in the README instead. The guidance below about naming, DNS and
rate limits applies to any of those; the `make` commands do not.

## Model

```
host
├── /opt/dockercart-traefik        this repo — Traefik, ACME store, dashboard
│   ├── docker-compose.yml         edge stack (project: dockercart-traefik)
│   ├── certs/acme.json            every certificate for every shop
│   └── dynamic/                   middlewares + dashboard password
└── /srv/shops/                    one directory per shop (or ~/dockercart-stores)
    ├── shop-a/                    DockerCart checkout
    │   ├── .env                   COMPOSE_PROJECT_NAME=shop-a, DOCKERCART_DOMAIN=…
    │   └── docker-compose.traefik.yml  (its own files, unchanged)
    ├── shop-b/
    └── shop-c/
```

Facts that follow from this model:

- The edge knows nothing about a shop except its labels. Adding a shop needs **no
  change** to the edge configuration and **no restart** of other shops.
- Every shop runs its own nginx, apache, MariaDB, Redis and Manticore. They do not
  share state; a shop's `make down` cannot affect another shop.
- The only shared mutable state is `certs/acme.json` (certificates) and the Traefik
  container itself. Both live in this repository; back them up.

## Naming rules

Three names must be unique on the host, one must be exactly right:

| Store `.env` | Namespaces | Collision symptom |
|---|---|---|
| `COMPOSE_PROJECT_NAME` | container names, the store's internal network | two shops' containers fight for the same name; `make down` in one kills the other |
| `DOCKERCART_ROUTER_NAME` | Traefik router **and** service name | Traefik keeps one, the other shop 404s (silent!) |
| `DOCKERCART_NETWORK` | the store's internal network | DNS resolution inside a store breaks |
| `DOCKERCART_DOMAIN` | the `Host()` rule and the certificate | one of two shops never receives traffic |
| `TRAEFIK_CERTRESOLVER` | which ACME resolver issues the cert | no certificate; Traefik serves `TRAEFIK DEFAULT CERT` |

`make new-store` derives all of them from the domain, refuses anything already in
use, and verifies the resolver against the running proxy. If you add a store by hand,
check it afterwards:

```bash
make stores        # router/service/host conflicts are reported, exit 1 with --check
```

Convention used by the helper: **project name = router name = first DNS label**
(`shop-a.example.com` → `shop-a`). It is short, greppable in `docker ps`, and cannot
drift between the two variables.

## Sharing the proxy with other projects

The proxy is not reserved for DockerCart. `--providers.docker.exposedbydefault=false`
means only containers that ask for routing are routed, so other applications on the
same host — another compose project, a plain `docker run`, a monitoring UI — can
attach to the same `traefik` network and publish their own router labels.

Consequences worth knowing:

- `make stores` shows **every** routed container, not just DockerCart stores. That
  is deliberate: Traefik has one flat namespace for router and service names, so a
  name collision with an unrelated project breaks a shop exactly the same way.
- Give non-DockerCart containers their own names and hosts; `make stores` reports
  the conflict if they ever collide with a shop.
- `make doctor` probes the certificate of every routed host it can parse from the
  rules, including those of unrelated projects. Use `--no-cert` if some of them are
  intentionally served by another proxy front.
- If another Traefik project already owns the container name `traefik`, either stop
  it or set `TRAEFIK_CONTAINER_NAME` here. `make preflight` names the owning project
  instead of letting a start-up silently do nothing.

## DNS strategies


| Strategy | Example | Certificate | Notes |
|---|---|---|---|
| One A/AAAA record per shop | `shop-a.example.com → 203.0.113.10` | per-shop HTTP-01 | simplest, 50 certs/zone/week is plenty |
| Wildcard record + wildcard cert | `*.example.com → 203.0.113.10` | one `*.example.com` via DNS-01 | new shops need no DNS step and no new certificate |
| Customer domains (CNAME + delegation) | `shop.customer.tld` | per-domain DNS-01, `_acme-challenge` CNAME → your zone | no credentials per customer |

For the wildcard path:

1. edge: `make up DNS=1` with `DNS_PROVIDER=cloudflare`, `CF_DNS_API_TOKEN=…`
2. store: `TRAEFIK_CERTRESOLVER=le-dns`
3. store: add the two `tls.domains` labels from
   [`../examples/wildcard-store.yml`](../examples/wildcard-store.yml)

Traefik still routes by the concrete `Host()` value; `tls.domains` only says which
names the certificate must cover, so `*.example.com` covers every future shop in the
zone immediately after issuance.

Behind Cloudflare: SSL/TLS mode must be **Full (strict)**. "Flexible" produces
redirect loops and 521s even with a perfect origin certificate. HTTP-01 works through
the Cloudflare proxy (the challenge path is not redirected), so proxying does not
force DNS-01.

## Onboarding a store

```bash
# 1. edge — is everything healthy *before* adding work?
cd /opt/dockercart-traefik
make doctor

# 2. scaffold (unique names, checks DNS-free conflicts, clones DockerCart)
make new-store ARGS="--domain shop-b.example.com"

# 3. DNS: shop-b.example.com → this host (do it before the first HTTPS request)

# 4. first start (the wizard asks for the store's admin email)
cd ~/dockercart-stores/shop-b
make start ARGS="--traefik --le"

# 5. edge — verify from the outside in
cd /opt/dockercart-traefik
make stores                     # shop-b routed, websecure, letsencrypt
make acme-status                # certificate present, expiry ~90 days
make doctor                     # certificate really served for shop-b.example.com
curl -I https://shop-b.example.com
```

Checklist for a new shop:

- [ ] domain resolves to this host (`dig +short shop-b.example.com`)
- [ ] project, router, network names unique (`make stores`)
- [ ] `DOCKERCART_ROUTER_NAME` matches the project name (or is at least unique)
- [ ] store is on the `traefik` network (`make stores` shows "not on shared network" otherwise)
- [ ] store publishes **no** host ports (`DOCKERCART_HTTP_PORT=80`, `HTTPS_PORT=443`)
- [ ] certificate issued, not `TRAEFIK DEFAULT CERT`
- [ ] `https://` shows no mixed-content warnings in the browser console
- [ ] `robots.txt` / store URL / sitemap use the final domain (`make start` mode recorded in `.env`)
- [ ] shop added to your inventory (spreadsheet, monitoring, backup jobs)

## HTTP-only and self-signed stores

The edge redirects `http → https` on the `web` entrypoint. A store started in
DockerCart's plain-HTTP mode (`make start ARGS="--traefik"`) attaches its router to
`web` **only**, so that redirect sends its visitors to a host with no HTTPS router.

Options, in order of preference:

1. **Use HTTPS** (`--traefik --le` or the staging resolver) — the redirect stays on.
2. **Run the whole edge without the redirect**:
   ```bash
   make up HTTP_ONLY=1
   ```
   All stores then serve on their own entrypoint; HTTPS shops still get certificates
   when their labels request them, but a visitor on `http://` stays on HTTP.
3. **Per-store redirect** with the edge in `HTTP_ONLY=1` mode: add
   `…middlewares=redirect-to-https@file` to the HTTPS shops only.

`--traefik --ssl` (self-signed) asks the proxy for the resolver `selfsigned`, which
does not exist here — Traefik then serves its own default certificate. It is a
staging mode: functional, with a browser warning. Prefer `letsencrypt-staging`.

## Offboarding, moving, cloning a store

Removing a shop (keep the data!):

```bash
cd ~/dockercart-stores/shop-b
make stop                # containers stop; the router disappears from Traefik
# then, if the shop is gone for good:
docker compose -f docker-compose.traefik.yml down --volumes   # drops its volumes
```

The edge needs nothing: an unrouted container simply stops appearing in
`make stores`. Delete the DNS record afterwards; no certificate cleanup is required
(Traefik drops unreferenced certificates from its configuration on the next ACME
cycle).

Cloning a shop into a new one:

```bash
cp -a shop-b shop-c
cd shop-c
rm -f .env                     # let the wizard create secrets for the clone
make new-store ARGS="--domain shop-c.example.com"   # from the edge repo, refuses collisions
```

Never clone `certs/` between hosts, and never copy `acme.json` — each host must run
its own ACME account.

## Sizing and resource pressure

Each DockerCart store is a full stack (MariaDB, Redis, Manticore, php-apache,
scheduler). The edge itself is negligible: Traefik idles at < 100 MB and ~0 CPU; it
is not the bottleneck.

| Host | Realistic shops | What runs out first |
|---|---|---|
| 4 vCPU / 8 GB | 3–5 small shops | MariaDB buffers, Manticore RAM |
| 8 vCPU / 32 GB | 10–20 shops | disk IOPS, MariaDB `innodb_buffer_pool_size` |
| 16 vCPU / 64 GB | 30–60 shops | disk (uploads + logs), backup window |
| more | split across hosts | ACME account/zone limits are per host |

Levers that keep the edge cheap at 50 stores:

- `--providers.docker.watch=true` (default) reloads config on container events only;
  a fleet of idle shops generates no proxy load.
- Access logs are buffered and rotated by the json-file driver (10 MB × 3 per
  container). On very busy hosts set `ACCESS_LOG=false` and use metrics instead.
- Keep `--providers.docker.allowEmptyServices=true` (set here): a restarting shop
  answers 502 instead of vanishing into a 404.
- A shared rate-limit middleware is a **single** bucket for all its routers. If you
  need rate limiting, create one `dynamic/rate-limit-<project>.yml` per shop.

## Backups

| What | Where | How |
|---|---|---|
| ACME account + all certificates | `certs/acme.json` | `make backup-acme` (cron daily), restore = untar into `certs/` |
| Edge config | `.env`, `dynamic/` | normal git/host backup — they contain no certificates |
| Store data | each store's volumes + `upload/` | DockerCart's own `make backup` |

`crontab -e` on the host:

```cron
0 4 * * * cd /opt/dockercart-traefik && make backup-acme >/dev/null 2>&1
30 4 * * * cd /opt/dockercart-traefik && make acme-status >/var/log/acme-status.txt 2>&1
```

## Upgrades

Order matters: **stores first, edge last** is *not* needed; the edge tolerates
stores coming and going. Do it like this:

```bash
# 1. snapshot the certificates
make backup-acme

# 2. new Traefik image (this edits TRAEFIK_IMAGE in .env, pulls, recreates)
make upgrade V=v3.8.1

# 3. verify routing and certificates end to end
make doctor
make stores
```

If a new Traefik breaks something, roll back with the previous tag:

```bash
make upgrade V=v3.7.20
```

DockerCart stores never need to be restarted for an edge upgrade — Traefik re-reads
their labels on start. A store does need a `make restart` when *its own* `.env`
changed (domain, router name, resolver).

## Monitoring a fleet

Fly-by-wire checks (no extra software):

```bash
make doctor                 # exit code 0 = healthy, usable from cron/CI
make stores ARGS=--check    # exit 1 on duplicate names/hosts/network mistakes
make acme-status            # exit 1 if any certificate expired
curl -fsS -o /dev/null -w '%{http_code}\n' --resolve shop-a.example.com:443:127.0.0.1 https://shop-a.example.com/
```

`make stores ARGS=--json` and `scripts/preflight.sh --json` emit machine-readable output
for an external monitoring system. Per-shop health belongs to the shop:
`cd ~/dockercart-stores/shop-a && make doctor` checks database, PHP, storage and the
served edge certificate for that shop.
