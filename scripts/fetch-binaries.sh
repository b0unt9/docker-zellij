#!/bin/sh
# Fetch the static zellij, caddy, gosu and tini binaries for one target architecture.
#
# Used by GitHub Actions and for local builds; the Dockerfile never downloads
# anything itself and only copies the results from ./bin.
#
# Usage:
#   scripts/fetch-binaries.sh [ARCH] [OUTPUT_DIR]
#
#   ARCH        amd64 or arm64 (default: detected from `uname -m`)
#   OUTPUT_DIR  destination directory (default: ./bin)
#
# Environment:
#   ZELLIJ_VERSION  latest (default) or a release tag such as v0.46.1
#                   (a missing leading "v" is added automatically)
#   CADDY_VERSION   latest (default) or a release tag such as v2.10.2
#   GOSU_VERSION    latest (default) or a release tag such as 1.17
#   TINI_VERSION    release tag of tini (default: v0.19.0, pinned)
#   GITHUB_TOKEN    optional; sent as "Authorization: Bearer" to the GitHub API
#                   to avoid rate limits
#
# Strict POSIX sh: no bashisms.

set -eu

ZELLIJ_REPO=zellij-org/zellij
CADDY_REPO=caddyserver/caddy
GOSU_REPO=tianon/gosu
TINI_REPO=krallin/tini

log() {
    printf '[fetch-binaries] %s\n' "$*" >&2
}

warn() {
    printf '[fetch-binaries] WARNING: %s\n' "$*" >&2
}

die() {
    printf '[fetch-binaries] ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
    -h | --help)
        usage
        exit 0
        ;;
esac

ARCH="${1:-${ARCH:-}}"
OUT_DIR="${2:-./bin}"
ZELLIJ_VERSION="${ZELLIJ_VERSION:-latest}"
CADDY_VERSION="${CADDY_VERSION:-latest}"
GOSU_VERSION="${GOSU_VERSION:-latest}"
TINI_VERSION="${TINI_VERSION:-v0.19.0}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"

if [ -z "$ARCH" ]; then
    case "$(uname -m)" in
        x86_64 | amd64) ARCH=amd64 ;;
        aarch64 | arm64) ARCH=arm64 ;;
        *) die "Cannot detect a supported architecture from '$(uname -m)'; pass amd64 or arm64." ;;
    esac
fi

case "$ARCH" in
    amd64) RUST_ARCH=x86_64 ;;
    arm64) RUST_ARCH=aarch64 ;;
    *) die "Unsupported architecture '${ARCH}' (expected amd64 or arm64)." ;;
esac

if command -v curl >/dev/null 2>&1; then
    DOWNLOADER=curl
elif command -v wget >/dev/null 2>&1; then
    DOWNLOADER=wget
else
    die "curl or wget is required."
fi
command -v tar >/dev/null 2>&1 || die "tar is required."

# download URL DEST [api]: download URL to DEST; "api" adds GitHub API headers.
download() {
    _dl_url=$1
    _dl_dest=$2
    _dl_api=${3:-}
    if [ "$DOWNLOADER" = curl ]; then
        if [ "$_dl_api" = api ] && [ -n "$GITHUB_TOKEN" ]; then
            curl -fsSL --retry 3 -H "Accept: application/vnd.github+json" \
                -H "Authorization: Bearer ${GITHUB_TOKEN}" -o "$_dl_dest" "$_dl_url"
        elif [ "$_dl_api" = api ]; then
            curl -fsSL --retry 3 -H "Accept: application/vnd.github+json" -o "$_dl_dest" "$_dl_url"
        else
            curl -fsSL --retry 3 -o "$_dl_dest" "$_dl_url"
        fi
    else
        if [ "$_dl_api" = api ] && [ -n "$GITHUB_TOKEN" ]; then
            wget -q --tries=3 --header="Accept: application/vnd.github+json" \
                --header="Authorization: Bearer ${GITHUB_TOKEN}" -O "$_dl_dest" "$_dl_url"
        elif [ "$_dl_api" = api ]; then
            wget -q --tries=3 --header="Accept: application/vnd.github+json" -O "$_dl_dest" "$_dl_url"
        else
            wget -q --tries=3 -O "$_dl_dest" "$_dl_url"
        fi
    fi
}

# latest_tag REPO: prints the tag name of the latest GitHub release of REPO.
latest_tag() {
    _lt_json="${WORK_DIR}/latest-$(printf '%s' "$1" | tr '/' '_').json"
    download "https://api.github.com/repos/$1/releases/latest" "$_lt_json" api ||
        die "Failed to query the latest release of $1 (set GITHUB_TOKEN if rate-limited)."
    _lt_tag=$(sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_lt_json" | head -n 1)
    [ -n "$_lt_tag" ] || die "Could not parse the latest release tag of $1."
    printf '%s' "$_lt_tag"
}

# resolve_tag REPO VERSION PREFIX: prints the release tag for VERSION, adding
# PREFIX ("v" or empty) when it is missing.
resolve_tag() {
    if [ "$2" = latest ]; then
        latest_tag "$1"
        return 0
    fi
    case "$2" in
        "$3"*) printf '%s' "$2" ;;
        *) printf '%s%s' "$3" "$2" ;;
    esac
}

# file_hash ALGO FILE: prints the hex digest of FILE (ALGO is 256 or 512).
file_hash() {
    if command -v "sha${1}sum" >/dev/null 2>&1; then
        "sha${1}sum" "$2" | awk '{ print $1 }'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a "$1" "$2" | awk '{ print $1 }'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst "-sha${1}" "$2" | awk '{ print $NF }'
    fi
}

# verify ALGO FILE EXPECTED LABEL: compares FILE against EXPECTED.
verify() {
    if [ -z "$3" ]; then
        warn "No published checksum found for $4; skipping verification."
        return 0
    fi
    _vf_actual=$(file_hash "$1" "$2")
    if [ -z "$_vf_actual" ]; then
        warn "No sha${1} tool available; skipping verification of $4."
        return 0
    fi
    [ "$_vf_actual" = "$3" ] || die "Checksum mismatch for $4 (expected $3, got ${_vf_actual})."
    log "Verified sha${1} checksum of $4."
}

# checksum_for NAME FILE: prints the digest listed for NAME in a checksum file.
checksum_for() {
    awk -v n="$1" '{ f = $2; sub(/^\*/, "", f); if (f == n) { print $1; exit } }' "$2"
}

WORK_DIR=$(mktemp -d 2>/dev/null || mktemp -d -t fetch-binaries)
trap 'rm -rf "$WORK_DIR"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$OUT_DIR"

# --- Zellij -----------------------------------------------------------------
ZELLIJ_TAG=$(resolve_tag "$ZELLIJ_REPO" "$ZELLIJ_VERSION" v)
ZELLIJ_ASSET="zellij-${RUST_ARCH}-unknown-linux-musl.tar.gz"
ZELLIJ_BASE="https://github.com/${ZELLIJ_REPO}/releases/download/${ZELLIJ_TAG}"
log "Downloading Zellij ${ZELLIJ_TAG} (${ARCH})..."
download "${ZELLIJ_BASE}/${ZELLIJ_ASSET}" "${WORK_DIR}/${ZELLIJ_ASSET}" ||
    die "Failed to download ${ZELLIJ_BASE}/${ZELLIJ_ASSET}."
mkdir -p "${WORK_DIR}/zellij"
tar -xzf "${WORK_DIR}/${ZELLIJ_ASSET}" -C "${WORK_DIR}/zellij" zellij
# The published .sha256sum covers the extracted binary, not the tarball.
ZELLIJ_SUM=""
if download "${ZELLIJ_BASE}/zellij-${RUST_ARCH}-unknown-linux-musl.sha256sum" "${WORK_DIR}/zellij.sha256sum"; then
    ZELLIJ_SUM=$(awk 'NR == 1 { print $1 }' "${WORK_DIR}/zellij.sha256sum")
fi
verify 256 "${WORK_DIR}/zellij/zellij" "$ZELLIJ_SUM" "zellij ${ZELLIJ_TAG}"

# --- Caddy ------------------------------------------------------------------
CADDY_TAG=$(resolve_tag "$CADDY_REPO" "$CADDY_VERSION" v)
CADDY_VER=${CADDY_TAG#v}
CADDY_ASSET="caddy_${CADDY_VER}_linux_${ARCH}.tar.gz"
CADDY_BASE="https://github.com/${CADDY_REPO}/releases/download/${CADDY_TAG}"
log "Downloading Caddy ${CADDY_TAG} (${ARCH})..."
download "${CADDY_BASE}/${CADDY_ASSET}" "${WORK_DIR}/${CADDY_ASSET}" ||
    die "Failed to download ${CADDY_BASE}/${CADDY_ASSET}."
CADDY_SUM=""
if download "${CADDY_BASE}/caddy_${CADDY_VER}_checksums.txt" "${WORK_DIR}/caddy_checksums.txt"; then
    CADDY_SUM=$(checksum_for "$CADDY_ASSET" "${WORK_DIR}/caddy_checksums.txt")
fi
verify 512 "${WORK_DIR}/${CADDY_ASSET}" "$CADDY_SUM" "${CADDY_ASSET}"
mkdir -p "${WORK_DIR}/caddy"
tar -xzf "${WORK_DIR}/${CADDY_ASSET}" -C "${WORK_DIR}/caddy" caddy

# --- gosu -------------------------------------------------------------------
GOSU_TAG=$(resolve_tag "$GOSU_REPO" "$GOSU_VERSION" "")
GOSU_ASSET="gosu-${ARCH}"
GOSU_BASE="https://github.com/${GOSU_REPO}/releases/download/${GOSU_TAG}"
log "Downloading gosu ${GOSU_TAG} (${ARCH})..."
download "${GOSU_BASE}/${GOSU_ASSET}" "${WORK_DIR}/${GOSU_ASSET}" ||
    die "Failed to download ${GOSU_BASE}/${GOSU_ASSET}."
GOSU_SUM=""
if download "${GOSU_BASE}/SHA256SUMS" "${WORK_DIR}/gosu.SHA256SUMS"; then
    GOSU_SUM=$(checksum_for "$GOSU_ASSET" "${WORK_DIR}/gosu.SHA256SUMS")
fi
verify 256 "${WORK_DIR}/${GOSU_ASSET}" "$GOSU_SUM" "${GOSU_ASSET} ${GOSU_TAG}"

# --- tini -------------------------------------------------------------------
TINI_TAG=$(resolve_tag "$TINI_REPO" "$TINI_VERSION" v)
TINI_ASSET="tini-static-${ARCH}"
TINI_BASE="https://github.com/${TINI_REPO}/releases/download/${TINI_TAG}"
log "Downloading tini ${TINI_TAG} (${ARCH})..."
download "${TINI_BASE}/${TINI_ASSET}" "${WORK_DIR}/${TINI_ASSET}" ||
    die "Failed to download ${TINI_BASE}/${TINI_ASSET}."
TINI_SUM=""
if download "${TINI_BASE}/${TINI_ASSET}.sha256sum" "${WORK_DIR}/${TINI_ASSET}.sha256sum"; then
    TINI_SUM=$(checksum_for "$TINI_ASSET" "${WORK_DIR}/${TINI_ASSET}.sha256sum")
fi
verify 256 "${WORK_DIR}/${TINI_ASSET}" "$TINI_SUM" "${TINI_ASSET} ${TINI_TAG}"

# --- Install ----------------------------------------------------------------
cp "${WORK_DIR}/zellij/zellij" "${OUT_DIR}/zellij"
cp "${WORK_DIR}/caddy/caddy" "${OUT_DIR}/caddy"
cp "${WORK_DIR}/${GOSU_ASSET}" "${OUT_DIR}/gosu"
cp "${WORK_DIR}/${TINI_ASSET}" "${OUT_DIR}/tini"
chmod 0755 "${OUT_DIR}/zellij" "${OUT_DIR}/caddy" "${OUT_DIR}/gosu" "${OUT_DIR}/tini"

cat >"${OUT_DIR}/versions.txt" <<EOF
arch=${ARCH}
zellij=${ZELLIJ_TAG}
caddy=${CADDY_TAG}
gosu=${GOSU_TAG}
tini=${TINI_TAG}
EOF

log "Done: zellij ${ZELLIJ_TAG}, caddy ${CADDY_TAG}, gosu ${GOSU_TAG}, tini ${TINI_TAG} (${ARCH}) in ${OUT_DIR}."
