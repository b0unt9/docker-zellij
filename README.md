# docker-zellij

A general-purpose, multi-distro, multi-architecture Docker image that runs the
[Zellij](https://zellij.dev) **native web client** behind an embedded
[Caddy](https://caddyserver.com) reverse proxy. It works on any Docker or
Docker Compose host.

- **One port** (`PORT`, default `8082`) serves either HTTPS or plain HTTP, never both.
- **Optional Caddy Basic Auth** in front of Zellij's own token login (off by default).
- **TLS** with your own certificate or Caddy's internal certificate authority.
- **`PUID`/`PGID`** support so files in `/config` belong to your host user.
- **13 base distributions** on `linux/amd64` and `linux/arm64`, built natively without QEMU.

Images:

- Docker Hub: [`b0unt9/zellij`](https://hub.docker.com/r/b0unt9/zellij)
- GHCR: [`ghcr.io/b0unt9/zellij`](http://ghcr.io/b0unt9/zellij)

## How it works

```text
browser ──► :PORT  Caddy (HTTP or HTTPS, optional Basic Auth) ──► 127.0.0.1:8083  zellij web
```

On every start, `entrypoint.sh`:

1. Runs the optional [`/config/init.sh`](#custom-initialization-script-configinitsh) as `root`, once per container.
2. Resolves or creates the runtime user and group for `PUID`/`PGID`.
3. Creates `/config/zellij` and generates `config.kdl` there if it does not exist yet. An existing `config.kdl` is never overwritten.
4. Regenerates `/config/zellij/Caddyfile` from the environment variables.
5. Drops privileges with `gosu`, creates an initial Zellij web login token if none exists yet (printed in `docker logs`), starts `caddy run` in a background watchdog, and runs `zellij web` (bound to loopback only) in the foreground via `exec`.

[tini](https://github.com/krallin/tini) is built into the image and runs as PID 1
(`tini -s -g -e 143`). It reaps zombie processes and forwards signals to both
services, so `docker stop` shuts down cleanly with exit code 0, and no
`--init` / `init: true` is needed. Because `zellij web` is never started in the
background, it keeps the default handling of `SIGINT` and `SIGQUIT`, so
`Ctrl+C` and `Ctrl+\` work in web terminal sessions on every distro. If
`caddy` exits unexpectedly, `zellij web` is stopped as well and the container
exits with a non-zero status.

The Zellij web server only listens on `127.0.0.1:8083` inside the container.
All outside traffic goes through Caddy.

## Quick start

```sh
docker run -d --name zellij \
  -p 8082:8082 \
  -e PUID="$(id -u)" -e PGID="$(id -g)" \
  -v "$PWD/config:/config" \
  b0unt9/zellij:latest

# The initial Zellij login token is printed once in the logs on first start
docker logs zellij
```

Open `http://<host>:8082` and log in to Zellij with the token. To add Caddy
Basic Auth in front of it, also pass `-e AUTH_USER=admin -e AUTH_PASS='a-strong-password'`
(see [Basic Auth](#basic-auth-optional)).

With Docker Compose, start from
[`docker-compose.example.yml`](docker-compose.example.yml):

```sh
cp docker-compose.example.yml docker-compose.yml
# edit PUID, PGID, USE_HTTPS, and optionally AUTH_USER/AUTH_PASS ...
docker compose up -d
```

## Supported distributions and architectures

| Distro tag prefix | Base image | `linux/amd64` | `linux/arm64` |
| :--- | :--- | :---: | :---: |
| `ubuntu-18.04` | `ubuntu:18.04` | ✅ | ✅ |
| `ubuntu-20.04` | `ubuntu:20.04` | ✅ | ✅ |
| `ubuntu-22.04` | `ubuntu:22.04` | ✅ | ✅ |
| `ubuntu-24.04` | `ubuntu:24.04` | ✅ | ✅ |
| `ubuntu-26.04` (**default**) | `ubuntu:26.04` | ✅ | ✅ |
| `debian-12` | `debian:12-slim` | ✅ | — |
| `debian-13` | `debian:13-slim` | ✅ | ✅ |
| `fedora-43` | `fedora:43` | ✅ | ✅ |
| `fedora-44` | `fedora:44` | ✅ | ✅ |
| `alpine-3.22` | `alpine:3.22` | ✅ | ✅ |
| `alpine-3.23` | `alpine:3.23` | ✅ | ✅ |
| `alpine-3.24` | `alpine:3.24` | ✅ | ✅ |
| `alpine-3.25` | `alpine:3.25` | ✅ | ✅ |

The bundled `zellij`, `caddy` and `gosu` binaries are static, so the choice of
distro only affects which tools are available inside your Zellij sessions.
Every variant includes CA certificates and IANA timezone data, so `TZ` works
out of the box.

## Tags

Every tag is published to both `b0unt9/zellij` and `ghcr.io/b0unt9/zellij`.
The examples below use Zellij `0.46.1`.

**Default distro (`ubuntu-26.04`):**

| Tag | Meaning |
| :--- | :--- |
| `b0unt9/zellij:latest` | Latest release on the default distro |
| `b0unt9/zellij:0.46.1` | Exact Zellij version |
| `b0unt9/zellij:0.46` | Latest patch release of Zellij 0.46 |
| `b0unt9/zellij:0` | Latest release of Zellij 0.x |

**Any distro** (`<distro>-…`, shown here for `ubuntu-22.04`):

| Tag | Meaning |
| :--- | :--- |
| `b0unt9/zellij:ubuntu-22.04-latest` | Latest release on Ubuntu 22.04 |
| `b0unt9/zellij:ubuntu-22.04-0.46.1` | Exact Zellij version on Ubuntu 22.04 |
| `b0unt9/zellij:ubuntu-22.04-0.46` | Latest 0.46 patch release on Ubuntu 22.04 |
| `b0unt9/zellij:ubuntu-22.04-0` | Latest 0.x release on Ubuntu 22.04 |

The `latest` and `<distro>-latest` tags are only moved when a release is run
with the `latest` input enabled (see [Releasing](#releasing-workflow_dispatch)).

## Environment variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `PORT` | `8082` | Single exposed port for HTTP or HTTPS. Must not be `8083` (used internally by Zellij). |
| `USE_HTTPS` | `false` | `true`: HTTPS only; `false`: HTTP only |
| `AUTH_USER` | (empty) | Caddy Basic Auth username. Basic Auth is disabled unless both `AUTH_USER` and `AUTH_PASS` are set. |
| `AUTH_PASS` | (empty) | Caddy Basic Auth password. Basic Auth is disabled unless both `AUTH_USER` and `AUTH_PASS` are set. |
| `TZ` | (unset: UTC) | Container timezone in IANA format, e.g. `Etc/UTC` or `Asia/Seoul`. Also applied to `/etc/localtime`. |
| `PUID` | `1000` | Runtime user UID (`0` for root) |
| `PGID` | `1000` | Runtime group GID (`0` for root) |

### Basic Auth (optional)

Caddy Basic Auth is **opt-in and disabled by default**. Zellij's own web token
login is always active, so the web client is never open without a token.

| `AUTH_USER` | `AUTH_PASS` | Result |
| :--- | :--- | :--- |
| set | set | Basic Auth enabled. `AUTH_PASS` is hashed with `caddy hash-password` and a `basic_auth` block is added to `/config/zellij/Caddyfile`. |
| unset/empty | unset/empty | Basic Auth disabled (informational log message). |
| only one of them set | | Basic Auth disabled, and a warning says both must be set. |

Enabling Basic Auth adds a second layer in front of Zellij, which is useful
when the port is reachable from untrusted networks:

```sh
docker run ... -e AUTH_USER=admin -e AUTH_PASS='a-strong-password' b0unt9/zellij:latest
```

If you change `PORT`, change the container side of the port mapping too
(for example `-p 9443:9443 -e PORT=9443`). The services run as a non-root
user, so ports below 1024 only work with `PUID=0`/`PGID=0`; map a high
container port to a low host port instead (for example `-p 443:8082`).

## `/config` layout

`/config` is the volume mount root and the home directory (`HOME`) of the
runtime user. Everything the image manages lives **flat** in `/config/zellij`:

```text
/config/                      HOME (chowned non-recursively)
├── init.sh                   optional root init script, run once per container
├── .config/                  XDG_CONFIG_HOME
├── .local/share/zellij/      XDG_DATA_HOME/zellij (web token DB tokens.db, session data)
├── .cache/                   XDG_CACHE_HOME
└── zellij/                   ZELLIJ_CONFIG_DIR and Caddy storage (chowned recursively)
    ├── config.kdl            Zellij config, generated once, never overwritten
    ├── Caddyfile             Caddy config, regenerated on every start
    ├── cert.pem              optional custom TLS certificate
    ├── key.pem               optional custom TLS private key
    └── token                 initial web token in plaintext (mode 0600), first start only
```

Caddy uses `/config/zellij` as its storage (`storage file_system /config/zellij`).
When `USE_HTTPS=true` without custom certificates, Caddy keeps its internal CA
and issued certificates there in its own subdirectories (`pki/`, `certificates/`).

Only `/config` (non-recursively), `/config/zellij` (recursively), XDG
directories created on this start, and the Zellij token database location
(`/config/.local/share`, `/config/.local/share/zellij` and `tokens.db*`,
non-recursively) are chowned. Large existing data in `/config` is left alone,
so startup stays fast.

To customize Zellij, edit `/config/zellij/config.kdl` and restart the container.
Keep `web_server_ip "127.0.0.1"` and `web_server_port 8083`; the entrypoint
also forces this address on the command line because Caddy proxies to it.

## HTTPS and custom TLS certificates

Set `USE_HTTPS=true`. Caddy then serves `https://:${PORT}` only.

- **Custom certificate:** put a PEM certificate (full chain) and its private key
  at `/config/zellij/cert.pem` and `/config/zellij/key.pem`. Both files are
  required. The certificate should cover the hostname you use to connect.

  ```sh
  cp fullchain.pem ./config/zellij/cert.pem
  cp privkey.pem   ./config/zellij/key.pem
  docker restart zellij
  ```

- **No certificate:** if either file is missing, Caddy falls back to
  `tls internal` and issues certificates from its own local CA on demand.
  Browsers will warn until you trust the CA root certificate at
  `/config/zellij/pki/authorities/local/root.crt`.

Automatic public certificates (ACME) are disabled (`auto_https off`). With
`USE_HTTPS=false` the image serves plain HTTP, which suits running behind
your own TLS-terminating reverse proxy.

## `PUID` / `PGID`

`zellij web` and `caddy` both run as `PUID:PGID`, and the files in
`/config/zellij` are owned by that UID and GID. Use your host user's IDs
(`id -u`, `id -g`) so you can edit the files on the host.

- If the UID or GID already exists in the image (for example `ubuntu`
  `1000:1000` on Ubuntu 24.04 and later), the existing entry is reused.
- Otherwise a `zellij` user and group are created with `useradd`/`groupadd`
  or `adduser`/`addgroup`, whichever the base image provides. Interactive shells
  then show a proper user name instead of `I have no name!`.
- On minimal images without these tools (for example UBI minimal), the entry is
  appended to `/etc/passwd` and `/etc/group` directly. If that is not possible
  either, the entrypoint falls back to numeric `gosu PUID:PGID` with a warning.
- `PUID=0` and `PGID=0` run everything as `root`.

## First-time Zellij web token

Zellij's web client requires a login token. On first start, when no token
exists yet, the container **creates an initial token automatically** and
prints it in a banner in the container logs:

```sh
docker logs zellij
```

```text
==============================================================================
  ZELLIJ WEB LOGIN TOKEN (initial token, created on first start)
==============================================================================

  Token name: token_1
  Token:      xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx

  This token is displayed ONLY ONCE. ...

  A plaintext copy was saved to /config/zellij/token (mode 0600).
  ...
```

The token is shown **only once**: Zellij stores only a hash of it in
`/config/.local/share/zellij/tokens.db`. For convenience, the same token is
also saved in plaintext to `/config/zellij/token` (`./config/zellij/token` on
the host with the example mounts), owned by `PUID:PGID` with mode `0600`:

```sh
cat ./config/zellij/token
```

Copy the token somewhere safe, then delete the file. Later restarts detect
the existing token in Zellij's database and never create another one, and
they never recreate, overwrite or touch `/config/zellij/token`, so deleting
it is safe. The token stays in
the container's log history, so revoke it and create a new one if those logs
are shared.

Token commands run as the runtime user (so the token database keeps
`PUID:PGID` ownership). Replace `1000:1000` with your `PUID:PGID`:

```sh
# Create an additional token
docker exec -it -u 1000:1000 zellij zellij web --create-token

# List tokens (names and creation times only)
docker exec -it -u 1000:1000 zellij zellij web --list-tokens

# Revoke a token by name
docker exec -it -u 1000:1000 zellij zellij web --revoke-token <name>
```

Lost the initial token? Create a new one with `--create-token`, then revoke
the old one. To get a fresh token printed automatically again, revoke all
tokens (`zellij web --revoke-all-tokens`) and restart the container (this also
writes the new token to `/config/zellij/token`).

## Custom Initialization Script (`/config/init.sh`)

Put an optional POSIX `sh` script at `/config/init.sh` (`./config/init.sh` on
the host with the example mounts) to customize the container beyond the base
image, for example to install extra packages for your Zellij sessions:

```sh
#!/bin/sh
# /config/init.sh: runs once per container, as root, before privileges are dropped.
set -eu

if command -v apt-get >/dev/null 2>&1; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends git curl
    rm -rf /var/lib/apt/lists/*
elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache git curl
fi
```

How it runs:

- **As `root`**, before the switch to `PUID:PGID`, even when `PUID`/`PGID` are
  non-zero. It is executed with `sh /config/init.sh`, so it needs no executable
  bit and works on `noexec` mounts.
- **Once per container creation.** After a successful run, the marker
  `/var/lib/zellij-init.done` is created inside the container (not in `/config`).
  `docker restart` (or a host reboot) skips the script.
- **Re-runs automatically when the container is recreated**, e.g. by
  `docker compose up` after an image update or a config change, or
  `docker rm` + `docker run`, because the new container starts without the marker.
- **A failing script stops startup.** If it exits non-zero, the container exits
  without creating the marker. Fix the script and start the container again to
  retry.
- If the container is started as a non-root user (`docker run --user ...`), the
  script is skipped with a warning.

Changes made by the script live in the container's writable layer, so they are
reapplied on every recreation. Keep it idempotent and use the package manager of
the distro tag you run.

## Custom base images

The `Dockerfile` accepts one build argument, `BASE_IMAGE` (default
`ubuntu:26.04`). It installs only `ca-certificates` and timezone data (`tzdata`,
or `timezone` with `zypper`), using whichever of these package managers the base
image provides:

| Package manager | Distributions |
| :--- | :--- |
| `apt-get` | Debian, Ubuntu |
| `dnf` | Fedora, RHEL |
| `microdnf` | Minimal Fedora, RHEL, UBI |
| `zypper` | openSUSE, SLES |
| `pacman` | Arch Linux |
| `apk` | Alpine Linux |

## Building locally

The `Dockerfile` never downloads binaries. Fetch them into `./bin` first with
`scripts/fetch-binaries.sh` (POSIX `sh`, needs `curl` or `wget` and `tar`):

```sh
# Host architecture, latest Zellij, into ./bin
./scripts/fetch-binaries.sh

# Explicit architecture, Zellij version and output directory
ZELLIJ_VERSION=v0.46.1 ./scripts/fetch-binaries.sh arm64 ./bin

# Optional: avoid GitHub API rate limits
GITHUB_TOKEN=ghp_xxx ./scripts/fetch-binaries.sh amd64
```

`CADDY_VERSION` and `GOSU_VERSION` can pin those binaries the same way
(default `latest`). Published checksums are verified when available.

Then build any base image:

```sh
docker build -t zellij:local .
docker build --build-arg BASE_IMAGE=alpine:3.22 -t zellij:alpine .
docker build --build-arg BASE_IMAGE=registry.access.redhat.com/ubi9/ubi-minimal -t zellij:ubi .
```

The binaries in `./bin` must match the architecture of the image you build.

## Releasing (`workflow_dispatch`)

Images are published by
[`.github/workflows/docker-publish.yml`](.github/workflows/docker-publish.yml),
which only runs when started manually:

1. Open **Actions → Docker Publish → Run workflow**.
2. Set the inputs:
   - `zellij_version`: `latest` (default), `v0.46.1` or `0.46.1`.
   - `latest`: when checked (default), also move `latest` and `<distro>-latest`.
     Uncheck it to publish an older version without touching those tags.
3. Run it.

Or with the GitHub CLI:

```sh
gh workflow run docker-publish.yml -f zellij_version=v0.46.1 -f latest=true
```

The pipeline has three stages:

1. **prepare**: resolves the Zellij version and fetches the binaries once for
   `amd64` and once for `arm64`.
2. **build**: builds every distro and architecture on native GitHub runners
   (`ubuntu-26.04` and `ubuntu-26.04-arm`, no QEMU) and pushes by digest.
3. **merge**: creates the multi-architecture manifest lists and tags for each
   distro, separately for Docker Hub and GHCR.

### Required GitHub Secrets

| Secret | Description |
| :--- | :--- |
| `DOCKERHUB_USERNAME` | Docker Hub user name |
| `DOCKERHUB_TOKEN` | Docker Hub access token with read and write access |

GHCR uses the built-in `GITHUB_TOKEN`. The workflow requests `packages: write`.

## License

See [LICENSE](LICENSE).
