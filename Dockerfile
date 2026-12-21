# syntax=docker/dockerfile:1
#
# General-purpose Zellij web client image with an embedded Caddy reverse proxy.
#
# Binaries (zellij, caddy, gosu) are NOT downloaded here. Fetch them first into
# ./bin with scripts/fetch-binaries.sh (GitHub Actions does the same), then:
#
#   docker build --build-arg BASE_IMAGE=ubuntu:26.04 -t zellij:local .

ARG BASE_IMAGE=ubuntu:26.04
FROM ${BASE_IMAGE}

# Install only ca-certificates and IANA timezone data (tzdata; "timezone" on
# openSUSE/SLES) using whichever package manager the base image provides, then
# clean the package caches. Some minimal images ship tzdata with the zoneinfo
# files stripped, so it is reinstalled when /usr/share/zoneinfo is incomplete.
RUN set -eu; \
    if command -v apt-get >/dev/null 2>&1; then \
        export DEBIAN_FRONTEND=noninteractive TZ=Etc/UTC; \
        apt-get update; \
        apt-get install -y --no-install-recommends ca-certificates tzdata; \
        apt-get clean; \
        rm -rf /var/lib/apt/lists/*; \
    elif command -v dnf >/dev/null 2>&1; then \
        dnf install -y --setopt=install_weak_deps=False ca-certificates tzdata; \
        if [ ! -e /usr/share/zoneinfo/Etc/UTC ]; then dnf reinstall -y tzdata; fi; \
        dnf clean all; \
        rm -rf /var/cache/dnf /var/cache/libdnf5; \
    elif command -v microdnf >/dev/null 2>&1; then \
        microdnf install -y ca-certificates tzdata; \
        if [ ! -e /usr/share/zoneinfo/Etc/UTC ]; then microdnf reinstall -y tzdata; fi; \
        microdnf clean all; \
        rm -rf /var/cache/yum /var/cache/dnf; \
    elif command -v zypper >/dev/null 2>&1; then \
        zypper --non-interactive install --no-recommends ca-certificates timezone; \
        zypper --non-interactive clean --all; \
        rm -rf /var/log/zypp* /var/cache/zypp; \
    elif command -v pacman >/dev/null 2>&1; then \
        pacman -Sy --noconfirm --needed ca-certificates tzdata; \
        pacman -Scc --noconfirm; \
        rm -rf /var/cache/pacman/pkg/* /var/lib/pacman/sync/*; \
    elif command -v apk >/dev/null 2>&1; then \
        apk add --no-cache ca-certificates tzdata; \
    else \
        echo "ERROR: no supported package manager found (apt-get, dnf, microdnf, zypper, pacman, apk)" >&2; \
        exit 1; \
    fi; \
    if [ ! -e /usr/share/zoneinfo/Etc/UTC ]; then \
        echo "ERROR: timezone data is missing from /usr/share/zoneinfo after installation" >&2; \
        exit 1; \
    fi

# Pre-fetched static binaries and the entrypoint.
COPY --chmod=0755 bin/zellij bin/caddy bin/gosu bin/tini /usr/local/bin/
COPY --chmod=0755 entrypoint.sh /entrypoint.sh

# Fail the build early if any binary cannot run on this base image.
RUN zellij --version && caddy version && gosu --version && tini --version

ENV HOME=/config \
    XDG_CONFIG_HOME=/config/.config \
    XDG_DATA_HOME=/config/.local/share \
    XDG_CACHE_HOME=/config/.cache \
    ZELLIJ_CONFIG_DIR=/config/zellij \
    PORT=8082 \
    USE_HTTPS=false \
    PUID=1000 \
    PGID=1000

WORKDIR /config
VOLUME ["/config"]
EXPOSE 8082

# tini runs as PID 1: it reaps zombies (-s also registers it as a subreaper when
# PID 1 is something else, e.g. `docker run --init`), forwards signals to the
# whole process group (-g, so both zellij web and caddy receive SIGTERM), and
# maps the SIGTERM exit status 143 to 0 for clean `docker stop` exits (-e 143).
ENTRYPOINT ["/usr/local/bin/tini", "-s", "-g", "-e", "143", "--", "/entrypoint.sh"]
