#!/usr/bin/env python3
"""Guard against Compose override-merge surprises.

Docker Compose merges services between `-f` files with two different rules:

  * sequences (security_opt, cap_add, cap_drop, tmpfs, volumes, ports, ...) are
    APPENDED — restating a value the base file already sets renders it twice and
    `docker compose config` rejects the result:
        services.traefik.security_opt items at 0 and 1 are equal
  * `command` is REPLACED — a companion file that edits one flag loses every
    other flag unless it restates the whole list.

podman-compose silently accepts both mistakes, so `make lint` on a Podman host
can be green while Docker Compose refuses to render. This script checks the
rules statically, without any engine.

Exit code 1 on any violation.
"""

from __future__ import annotations

import pathlib
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
BASE = "docker-compose.yml"
COMPANIONS = [
    "docker-compose.no-redirect.yml",
    "docker-compose.dashboard.yml",
    "docker-compose.dev.yml",
    "docker-compose.podman.yml",
    "docker-compose.dns.yml",
]

# Service fields Compose merges by appending.
APPENDED_FIELDS = (
    "security_opt",
    "cap_add",
    "cap_drop",
    "tmpfs",
    "volumes",
    "ports",
    "dns",
    "extra_hosts",
    "devices",
    "group_add",
    "env_file",
    "depends_on",
    "expose",
)

# A companion that replaces `command:` must carry the whole list. These flags are
# present in every complete list this repository ships, so their absence is a
# reliable signal that a companion only edited part of it.
COMMAND_MARKERS = (
    "--global.checknewversion=false",
    "--api.dashboard=true",
    "--providers.docker=true",
    "--providers.file.directory=/dynamic",
    "--ping=true",
)


def load(name: str) -> dict:
    path = ROOT / name
    if not path.is_file():
        return {}
    with path.open(encoding="utf-8") as handle:
        return yaml.safe_load(handle) or {}


def main() -> int:
    base = load(BASE)
    base_services = (base.get("services") or {})
    problems: list[str] = []

    for companion in COMPANIONS:
        data = load(companion)
        if not data:
            problems.append(f"{companion}: missing or empty")
            continue
        for service, spec in (data.get("services") or {}).items():
            base_spec = base_services.get(service) or {}
            if not base_spec:
                problems.append(
                    f"{companion}: overrides service '{service}', which {BASE} does not define"
                )
                continue

            for field in APPENDED_FIELDS:
                mine = spec.get(field)
                theirs = base_spec.get(field)
                if not isinstance(mine, list) or not isinstance(theirs, list):
                    continue
                duplicates = sorted({str(item) for item in mine} & {str(item) for item in theirs})
                if duplicates:
                    problems.append(
                        f"{companion}: services.{service}.{field} restates "
                        f"{', '.join(duplicates)} from {BASE}; Compose appends "
                        "sequences, so the value would appear twice and "
                        "`docker compose config` rejects it"
                    )

            command = spec.get("command")
            if isinstance(command, list):
                missing = [flag for flag in COMMAND_MARKERS if flag not in command]
                if missing:
                    problems.append(
                        f"{companion}: services.{service}.command is not the full list "
                        f"(missing {', '.join(missing)}); Compose REPLACES `command`, "
                        "so every flag left out here is silently dropped"
                    )

    # Structure: the base must stay callable on its own, with the pieces the
    # documentation promises.
    traefik = base_services.get("traefik") or {}
    for field in ("image", "container_name", "command", "labels", "networks"):
        if field not in traefik:
            problems.append(f"{BASE}: services.traefik.{field} is missing")
    networks = base.get("networks") or {}
    traefik_net = networks.get("traefik") or {}
    if traefik_net.get("external") is not True:
        problems.append(
            f"{BASE}: networks.traefik must be external: true — it is shared with "
            "DockerCart stores and created by `make init`, so Compose must not "
            "expect its com.docker.compose.network label or remove it"
        )
    if "driver" in traefik_net:
        problems.append(
            f"{BASE}: networks.traefik is external and must not set driver"
        )
    command = traefik.get("command") or []
    for flag in COMMAND_MARKERS:
        if flag not in command:
            problems.append(f"{BASE}: services.traefik.command is missing {flag}")
    for resolver in ("letsencrypt", "letsencrypt-staging"):
        needle = f"--certificatesresolvers.{resolver}.acme.storage="
        if not any(flag.startswith(needle) for flag in command):
            problems.append(
                f"{BASE}: resolver '{resolver}' must be a CLI flag "
                f"({needle}...) — DockerCart discovers resolvers via docker inspect .Args"
            )

    if problems:
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        return 1

    print(f"  {len(COMPANIONS)} companion files are merge-safe")
    return 0


if __name__ == "__main__":
    sys.exit(main())
