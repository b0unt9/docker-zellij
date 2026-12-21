#!/bin/sh
# Entrypoint for the b0unt9/zellij image.
#
# Stage 1 (root): validate the environment, run the optional user-provided
#   /config/init.sh once per container (as root), resolve or create the runtime
#   user and group for PUID/PGID, prepare /config, generate
#   /config/zellij/config.kdl (first start only) and /config/zellij/Caddyfile
#   (every start), then drop privileges with gosu.
# Stage 2 (runtime user, "__supervise"): create and print an initial Zellij web
#   login token if none exists yet, run `zellij web` on 127.0.0.1:8083 and
#   `caddy run` on PORT, and stop both cleanly on SIGINT or SIGTERM.
#
# Strict POSIX sh: no bashisms.

set -eu

ZELLIJ_DIR=/config/zellij
ZELLIJ_CONFIG_FILE="${ZELLIJ_DIR}/config.kdl"
CADDYFILE="${ZELLIJ_DIR}/Caddyfile"
TLS_CERT="${ZELLIJ_DIR}/cert.pem"
TLS_KEY="${ZELLIJ_DIR}/key.pem"
# Plaintext copy of the auto-generated initial web token (mode 0600).
TOKEN_FILE="${ZELLIJ_DIR}/token"
ZELLIJ_WEB_IP=127.0.0.1
ZELLIJ_WEB_PORT=8083
SUPERVISE_ARG=__supervise
# Optional user-provided root init hook, and its marker in the container's own
# writable layer (not /config, not /tmp): it disappears when the container is
# recreated, so the hook runs once per container.
INIT_SCRIPT=/config/init.sh
INIT_MARKER=/var/lib/zellij-init.done
ZONEINFO_DIR=/usr/share/zoneinfo

PORT="${PORT:-8082}"
USE_HTTPS="${USE_HTTPS:-false}"
# Caddy Basic Auth is opt-in: enabled only when both values are non-empty.
AUTH_USER="${AUTH_USER:-}"
AUTH_PASS="${AUTH_PASS:-}"
PUID="${PUID:-1000}"
PGID="${PGID:-1000}"

export HOME=/config
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-/config/.config}"
export XDG_DATA_HOME="${XDG_DATA_HOME:-/config/.local/share}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-/config/.cache}"
export ZELLIJ_CONFIG_DIR="$ZELLIJ_DIR"
# Zellij keeps its data (including the web token database tokens.db) here.
ZELLIJ_DATA_DIR="${XDG_DATA_HOME}/zellij"

RUN_USER=""
RUN_GROUP=""
DO_CHOWN=false
ZELLIJ_PID=""
CADDY_PID=""
SLEEP_PID=""

log() {
    printf '[entrypoint] %s\n' "$*"
}

warn() {
    printf '[entrypoint] WARNING: %s\n' "$*" >&2
}

die() {
    printf '[entrypoint] ERROR: %s\n' "$*" >&2
    exit 1
}

is_uint() {
    case "$1" in
        '' | *[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

to_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------

validate_env() {
    if ! is_uint "$PORT" || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
        die "PORT must be an integer between 1 and 65535 (got '${PORT}')."
    fi
    if [ "$PORT" -eq "$ZELLIJ_WEB_PORT" ]; then
        die "PORT ${PORT} is reserved for the internal Zellij web server; choose another port."
    fi

    case "$(to_lower "$USE_HTTPS")" in
        true | 1 | yes | on) USE_HTTPS=true ;;
        false | 0 | no | off | '') USE_HTTPS=false ;;
        *) die "USE_HTTPS must be 'true' or 'false' (got '${USE_HTTPS}')." ;;
    esac

    is_uint "$PUID" || die "PUID must be a non-negative integer (got '${PUID}')."
    is_uint "$PGID" || die "PGID must be a non-negative integer (got '${PGID}')."
}

# ---------------------------------------------------------------------------
# User and group handling (works across glibc, musl and minimal images)
# ---------------------------------------------------------------------------

# lookup_entry DB FIELD KEY
# Prints the first line of DB (passwd or group) whose FIELD (1 = name,
# 3 = numeric id) equals KEY. Uses getent when available (covers NSS sources)
# and falls back to parsing /etc/passwd or /etc/group with awk.
lookup_entry() {
    _le_db=$1
    _le_field=$2
    _le_key=$3
    _le_line=""
    if command -v getent >/dev/null 2>&1; then
        _le_line=$(getent "$_le_db" "$_le_key" 2>/dev/null |
            awk -F: -v f="$_le_field" -v k="$_le_key" '$f == k { print; exit }') || _le_line=""
    fi
    if [ -z "$_le_line" ] && [ -r "/etc/${_le_db}" ]; then
        _le_line=$(awk -F: -v f="$_le_field" -v k="$_le_key" '$f == k { print; exit }' "/etc/${_le_db}")
    fi
    printf '%s' "$_le_line"
}

# pick_name DB BASE ID: prints BASE if the name is free in DB, else BASE+ID.
pick_name() {
    if [ -z "$(lookup_entry "$1" 1 "$2")" ]; then
        printf '%s' "$2"
    else
        printf '%s%s' "$2" "$3"
    fi
}

ensure_group() {
    _eg_entry=$(lookup_entry group 3 "$PGID")
    if [ -n "$_eg_entry" ]; then
        RUN_GROUP=${_eg_entry%%:*}
        log "Using existing group '${RUN_GROUP}' (GID ${PGID})."
        return 0
    fi

    _eg_name=$(pick_name group zellij "$PGID")
    if command -v groupadd >/dev/null 2>&1; then
        groupadd -g "$PGID" "$_eg_name" >/dev/null 2>&1 || _eg_name=""
    elif command -v addgroup >/dev/null 2>&1; then
        addgroup -g "$PGID" "$_eg_name" >/dev/null 2>&1 || _eg_name=""
    elif [ -w /etc/group ]; then
        printf '%s:x:%s:\n' "$_eg_name" "$PGID" >>/etc/group || _eg_name=""
    else
        _eg_name=""
    fi

    if [ -n "$_eg_name" ] && [ -n "$(lookup_entry group 3 "$PGID")" ]; then
        RUN_GROUP=$_eg_name
        log "Created group '${RUN_GROUP}' (GID ${PGID})."
    else
        warn "Could not create a group for GID ${PGID}; continuing with the numeric GID."
    fi
}

ensure_user() {
    _eu_entry=$(lookup_entry passwd 3 "$PUID")
    if [ -n "$_eu_entry" ]; then
        RUN_USER=${_eu_entry%%:*}
        log "Using existing user '${RUN_USER}' (UID ${PUID})."
        return 0
    fi

    _eu_name=$(pick_name passwd zellij "$PUID")
    if [ -z "$RUN_GROUP" ]; then
        _eu_name=""
    elif command -v useradd >/dev/null 2>&1; then
        useradd -l -M -d /config -s /bin/sh -c zellij \
            -u "$PUID" -g "$PGID" "$_eu_name" >/dev/null 2>&1 || _eu_name=""
    elif command -v adduser >/dev/null 2>&1; then
        adduser -D -H -h /config -s /bin/sh -g zellij \
            -u "$PUID" -G "$RUN_GROUP" "$_eu_name" >/dev/null 2>&1 || _eu_name=""
    elif [ -w /etc/passwd ]; then
        printf '%s:x:%s:%s:zellij:/config:/bin/sh\n' "$_eu_name" "$PUID" "$PGID" >>/etc/passwd ||
            _eu_name=""
    else
        _eu_name=""
    fi

    if [ -n "$_eu_name" ] && [ -n "$(lookup_entry passwd 3 "$PUID")" ]; then
        RUN_USER=$_eu_name
        log "Created user '${RUN_USER}' (UID ${PUID}, GID ${PGID})."
    else
        warn "Could not create a user for UID ${PUID} (no usable useradd/adduser or" \
            "read-only /etc/passwd); falling back to numeric gosu ${PUID}:${PGID}." \
            "Interactive shells may show 'I have no name!'."
    fi
}

# ---------------------------------------------------------------------------
# Directories and generated configuration
# ---------------------------------------------------------------------------

# ensure_dir DIR: creates DIR if missing and hands only newly created
# directories to the runtime user (no recursive chown of the host volume).
ensure_dir() {
    if [ ! -d "$1" ]; then
        mkdir -p "$1"
        if [ "$DO_CHOWN" = true ]; then
            chown "${PUID}:${PGID}" "$1" || warn "Could not chown '$1'."
        fi
    fi
}

prepare_dirs() {
    mkdir -p /config
    ensure_dir "$ZELLIJ_DIR"
    ensure_dir "$XDG_CONFIG_HOME"
    ensure_dir "${XDG_DATA_HOME%/*}"
    ensure_dir "$XDG_DATA_HOME"
    ensure_dir "$ZELLIJ_DATA_DIR"
    ensure_dir "$XDG_CACHE_HOME"
}

write_zellij_config() {
    if [ -e "$ZELLIJ_CONFIG_FILE" ]; then
        log "Keeping existing ${ZELLIJ_CONFIG_FILE}."
        return 0
    fi
    cat >"$ZELLIJ_CONFIG_FILE" <<EOF
// Zellij configuration generated by the b0unt9/zellij entrypoint on first start.
// This file is never overwritten: edit it freely, or delete it to regenerate it.
//
// Keep the web server on ${ZELLIJ_WEB_IP}:${ZELLIJ_WEB_PORT}. The embedded Caddy reverse
// proxy forwards all traffic there and handles TLS and optional Basic Auth; the server
// itself is never reachable from outside the container.
web_server_ip "${ZELLIJ_WEB_IP}"
web_server_port ${ZELLIJ_WEB_PORT}
dangerously_allow_web_serving_without_a_certificate true
EOF
    log "Generated ${ZELLIJ_CONFIG_FILE}."
}

# caddy_quote VALUE: prints VALUE as a double-quoted Caddyfile token.
caddy_quote() {
    printf '"%s"' "$(printf '%s' "$1" | sed 's/[\\"]/\\&/g')"
}

write_caddyfile() {
    _wc_tls=""
    if [ "$USE_HTTPS" = true ]; then
        _wc_site="https://:${PORT}"
        if [ -f "$TLS_CERT" ] && [ -f "$TLS_KEY" ]; then
            _wc_tls=custom
            log "HTTPS enabled with the custom certificate ${TLS_CERT}."
        else
            _wc_tls=internal
            if [ -f "$TLS_CERT" ] || [ -f "$TLS_KEY" ]; then
                warn "Only one of ${TLS_CERT} and ${TLS_KEY} exists; both are required." \
                    "Falling back to Caddy's internal (self-signed) certificate authority."
            else
                log "HTTPS enabled with Caddy's internal (self-signed) certificate authority."
            fi
        fi
    else
        _wc_site="http://:${PORT}"
        log "HTTP mode: TLS is disabled (set USE_HTTPS=true to enable HTTPS)."
    fi

    _wc_hash=""
    if [ -n "$AUTH_USER" ] && [ -n "$AUTH_PASS" ]; then
        _wc_hash=$(caddy hash-password --plaintext "$AUTH_PASS") ||
            die "Failed to hash AUTH_PASS with 'caddy hash-password'."
        log "Caddy Basic Auth enabled for user '${AUTH_USER}'."
    elif [ -z "$AUTH_USER" ] && [ -z "$AUTH_PASS" ]; then
        log "Caddy Basic Auth is disabled (AUTH_USER and AUTH_PASS are not set);" \
            "Zellij web token authentication remains active."
    else
        warn "Caddy Basic Auth is disabled: both AUTH_USER and AUTH_PASS must be set" \
            "to enable it, but only one of them is. Zellij web token authentication" \
            "remains active."
    fi

    _wc_tmp="${CADDYFILE}.tmp"
    (
        umask 077
        {
            printf '%s\n' \
                '# Generated by the b0unt9/zellij entrypoint on every start.' \
                '# Do not edit: changes are overwritten. Use environment variables instead.' \
                ''
            printf '{\n'
            printf '\tadmin off\n'
            printf '\tpersist_config off\n'
            printf '\tauto_https off\n'
            printf '\tstorage file_system %s\n' "$ZELLIJ_DIR"
            printf '}\n\n'
            printf '%s {\n' "$_wc_site"
            case "$_wc_tls" in
                custom) printf '\ttls %s %s\n' "$TLS_CERT" "$TLS_KEY" ;;
                internal) printf '\ttls internal {\n\t\ton_demand\n\t}\n' ;;
            esac
            if [ -n "$_wc_hash" ]; then
                printf '\tbasic_auth {\n\t\t%s %s\n\t}\n' "$(caddy_quote "$AUTH_USER")" "$_wc_hash"
            fi
            printf '\treverse_proxy %s:%s\n' "$ZELLIJ_WEB_IP" "$ZELLIJ_WEB_PORT"
            printf '}\n'
        } >"$_wc_tmp"
    )
    mv -f "$_wc_tmp" "$CADDYFILE"
    log "Generated ${CADDYFILE}."
}

fix_ownership() {
    [ "$DO_CHOWN" = true ] || return 0
    # /config non-recursively (it may be a large host volume), /config/zellij
    # recursively (managed files, certificates and Caddy storage only).
    chown "${PUID}:${PGID}" /config || warn "Could not chown /config."
    chown -R "${PUID}:${PGID}" "$ZELLIJ_DIR" || warn "Could not chown -R ${ZELLIJ_DIR}."
    # The web token database must be writable by the runtime user even if the
    # directories already existed (e.g. created by an earlier run with another
    # PUID/PGID). Non-recursive: only the data directories and tokens.db files.
    for _fo_path in "$XDG_DATA_HOME" "$ZELLIJ_DATA_DIR" \
        "${ZELLIJ_DATA_DIR}/tokens.db" "${ZELLIJ_DATA_DIR}/tokens.db-wal" \
        "${ZELLIJ_DATA_DIR}/tokens.db-shm" "${ZELLIJ_DATA_DIR}/tokens.db-journal"; do
        if [ -e "$_fo_path" ]; then
            chown "${PUID}:${PGID}" "$_fo_path" || warn "Could not chown ${_fo_path}."
        fi
    done
}

# ---------------------------------------------------------------------------
# Stage 2: initial web login token
# ---------------------------------------------------------------------------

print_token_banner() {
    printf '\n'
    printf '%s\n' \
        '==============================================================================' \
        '  ZELLIJ WEB LOGIN TOKEN (initial token, created on first start)' \
        '==============================================================================' \
        ''
    if [ -n "$2" ]; then
        printf '  Token name: %s\n' "$1"
        printf '  Token:      %s\n' "$2"
    else
        printf '%s\n' "$1" | sed 's/^/  /'
    fi
    printf '%s\n' \
        '' \
        '  This token is displayed ONLY ONCE. Zellij stores only a hash of it under' \
        "  ${ZELLIJ_DATA_DIR}, so it cannot be shown again. Save it now."
    if [ -n "$3" ]; then
        printf '%s\n' \
            '' \
            "  A plaintext copy was saved to $3 (mode 0600)." \
            '  You can safely delete that file after copying the token; it will not' \
            '  be recreated on restart.'
    fi
    printf '%s\n' \
        '' \
        '  Manage tokens with:' \
        '    docker exec -it -u PUID:PGID <container> zellij web --create-token' \
        '    docker exec -it -u PUID:PGID <container> zellij web --list-tokens' \
        '    docker exec -it -u PUID:PGID <container> zellij web --revoke-token <name>' \
        '==============================================================================' \
        ''
}

# Creates and prints an initial token only when no token is registered yet,
# so restarts never create duplicates. Runs as the runtime user, so the
# SQLite token database is created with PUID:PGID ownership.
#
# `zellij web --list-tokens` prints one "<name>: created at <time>" line per
# token on stdout and nothing at all when there are none (exit 0); database
# errors are reported on stderr with a non-zero exit status.
ensure_initial_token() {
    _it_rc=0
    _it_list=$(zellij web --list-tokens) || _it_rc=$?
    _it_count=$(printf '%s\n' "$_it_list" | grep -c ': created at ' || true)

    if [ "$_it_rc" -eq 0 ] && [ "$_it_count" -gt 0 ]; then
        log "Found ${_it_count} existing Zellij web token(s); not creating a new one."
        return 0
    fi

    if [ "$_it_rc" -eq 0 ] && [ -n "$(printf '%s' "$_it_list" | tr -d '[:space:]')" ] &&
        ! printf '%s\n' "$_it_list" | grep -qi 'no tokens'; then
        warn "Unrecognized 'zellij web --list-tokens' output; not creating a token" \
            "to avoid duplicates. Create one manually with 'zellij web --create-token'."
        return 0
    fi

    if [ "$_it_rc" -ne 0 ]; then
        warn "'zellij web --list-tokens' failed (status ${_it_rc}); the token database is" \
            "probably not initialized yet. Trying to create the initial token."
    else
        log "No Zellij web tokens found; creating the initial token."
    fi

    _it_rc=0
    _it_out=$(zellij web --create-token) || _it_rc=$?
    if [ "$_it_rc" -ne 0 ]; then
        warn "Failed to create the initial Zellij web token (status ${_it_rc})." \
            "Create one manually with 'zellij web --create-token'."
        return 0
    fi

    # Expected output: "Created token successfully", a blank line, "<name>: <token>".
    _it_line=$(printf '%s\n' "$_it_out" | awk 'NF { last = $0 } END { print last }' | tr -d '\r')
    _it_name=""
    _it_token=""
    case "$_it_line" in
        *': '*)
            _it_name=${_it_line%%: *}
            _it_token=${_it_line#*: }
            # Drop any trailing annotation such as " (read-only)"; tokens are UUIDs.
            _it_token=${_it_token%% *}
            ;;
    esac

    if [ -z "$_it_token" ]; then
        warn "Could not parse the token from 'zellij web --create-token' output;" \
            "showing it as-is. It was NOT saved to ${TOKEN_FILE}."
        print_token_banner "$_it_out" "" ""
        return 0
    fi

    _it_saved=""
    if save_token_file "$_it_token"; then
        _it_saved=$TOKEN_FILE
    else
        warn "Could not save the initial token to ${TOKEN_FILE}; it is only shown below."
    fi
    print_token_banner "$_it_name" "$_it_token" "$_it_saved"
}

# save_token_file TOKEN: writes TOKEN to TOKEN_FILE with mode 0600. Runs as
# the runtime user, so the file is owned by PUID:PGID. The temporary file is
# created under umask 077, so the token is never world-readable, not even
# briefly, and the final rename is atomic.
save_token_file() {
    _sf_tmp="${TOKEN_FILE}.tmp.$$"
    if (
        umask 077
        printf '%s\n' "$1" >"$_sf_tmp"
    ) && chmod 600 "$_sf_tmp" && mv -f "$_sf_tmp" "$TOKEN_FILE"; then
        return 0
    fi
    rm -f "$_sf_tmp" 2>/dev/null || true
    return 1
}

# ---------------------------------------------------------------------------
# Stage 2: process supervision
# ---------------------------------------------------------------------------

stop_services() {
    trap '' INT TERM
    for _ss_pid in "$CADDY_PID" "$ZELLIJ_PID" "$SLEEP_PID"; do
        if [ -n "$_ss_pid" ]; then
            kill -TERM "$_ss_pid" 2>/dev/null || true
        fi
    done

    # Give both processes up to 10 seconds to exit, then force them.
    _ss_tries=0
    while [ "$_ss_tries" -lt 10 ]; do
        _ss_alive=false
        for _ss_pid in "$CADDY_PID" "$ZELLIJ_PID"; do
            if [ -n "$_ss_pid" ] && kill -0 "$_ss_pid" 2>/dev/null; then
                _ss_alive=true
            fi
        done
        [ "$_ss_alive" = true ] || break
        sleep 1
        _ss_tries=$((_ss_tries + 1))
    done
    for _ss_pid in "$CADDY_PID" "$ZELLIJ_PID"; do
        if [ -n "$_ss_pid" ] && kill -0 "$_ss_pid" 2>/dev/null; then
            warn "Process ${_ss_pid} did not exit in time; sending SIGKILL."
            kill -KILL "$_ss_pid" 2>/dev/null || true
        fi
        if [ -n "$_ss_pid" ]; then
            wait "$_ss_pid" 2>/dev/null || true
        fi
    done
}

on_signal() {
    log "Received termination signal; stopping zellij web and caddy..."
    stop_services
    log "Shutdown complete."
    exit 0
}

supervise() {
    # gosu resets HOME from the passwd entry; restore the image layout.
    export HOME=/config
    if [ -z "${SHELL:-}" ]; then
        if [ -x /bin/bash ]; then
            SHELL=/bin/bash
        else
            SHELL=/bin/sh
        fi
    fi
    export SHELL

    ensure_initial_token

    trap on_signal INT TERM

    log "Starting zellij web on ${ZELLIJ_WEB_IP}:${ZELLIJ_WEB_PORT} as $(id -u):$(id -g)..."
    zellij web --start --ip "$ZELLIJ_WEB_IP" --port "$ZELLIJ_WEB_PORT" &
    ZELLIJ_PID=$!

    log "Starting caddy on port ${PORT}..."
    caddy run --config "$CADDYFILE" --adapter caddyfile &
    CADDY_PID=$!

    # Caddy is the primary service. Polling with an interruptible `wait` keeps
    # the traps responsive, and the container stops if either process exits.
    while :; do
        if ! kill -0 "$CADDY_PID" 2>/dev/null; then
            _sv_rc=0
            wait "$CADDY_PID" || _sv_rc=$?
            CADDY_PID=""
            warn "caddy exited unexpectedly (status ${_sv_rc}); stopping."
            stop_services
            exit 1
        fi
        if ! kill -0 "$ZELLIJ_PID" 2>/dev/null; then
            _sv_rc=0
            wait "$ZELLIJ_PID" || _sv_rc=$?
            ZELLIJ_PID=""
            warn "zellij web exited unexpectedly (status ${_sv_rc}); stopping."
            stop_services
            exit 1
        fi
        sleep 2 &
        SLEEP_PID=$!
        wait "$SLEEP_PID" || true
        SLEEP_PID=""
    done
}

# ---------------------------------------------------------------------------
# Stage 1: setup as root, then drop privileges
# ---------------------------------------------------------------------------

# Runs /config/init.sh once per container, as root, before privileges are
# dropped (e.g. to install extra packages). The marker is created only after a
# successful run; a failing script aborts startup so it can be fixed and retried.
run_init_script() {
    [ -f "$INIT_SCRIPT" ] || return 0

    if [ -e "$INIT_MARKER" ]; then
        log "${INIT_SCRIPT} was already executed for this container; skipping."
        return 0
    fi

    if [ "$(id -u)" -ne 0 ]; then
        warn "${INIT_SCRIPT} was skipped because the container was not started as root" \
            "(UID $(id -u))."
        return 0
    fi

    log "Executing ${INIT_SCRIPT} as root (first start of this container)..."
    _ri_rc=0
    sh "$INIT_SCRIPT" || _ri_rc=$?
    if [ "$_ri_rc" -ne 0 ]; then
        die "${INIT_SCRIPT} failed with exit status ${_ri_rc}; aborting startup." \
            "Fix the script and start the container again to retry."
    fi

    mkdir -p "${INIT_MARKER%/*}"
    : >"$INIT_MARKER"
    log "${INIT_SCRIPT} completed successfully."
}

# Points /etc/localtime (and /etc/timezone) at TZ so tools that read
# /etc/localtime directly agree with the TZ environment variable. Runs as root;
# never fails startup (TZ itself is still honored by the C library).
sync_timezone() {
    [ -n "${TZ:-}" ] || return 0

    # A leading ':' is valid TZ syntax for "zone file name".
    _tz_name=${TZ#:}
    case "$_tz_name" in
        /* | *..*)
            warn "Ignoring unsafe TZ value '${TZ}' (absolute paths and '..' are not allowed);" \
                "/etc/localtime was not updated."
            return 0
            ;;
    esac

    _tz_file="${ZONEINFO_DIR}/${_tz_name}"
    if [ ! -f "$_tz_file" ]; then
        warn "Timezone '${TZ}' was not found in ${ZONEINFO_DIR}; /etc/localtime was not" \
            "updated. Use an IANA name such as 'Etc/UTC' or 'Asia/Seoul'."
        return 0
    fi

    if ! ln -snf "$_tz_file" /etc/localtime 2>/dev/null; then
        warn "Could not update /etc/localtime for TZ '${TZ}' (read-only filesystem?)."
        return 0
    fi
    if [ -e /etc/timezone ] || [ -w /etc ]; then
        printf '%s\n' "$_tz_name" >/etc/timezone 2>/dev/null ||
            warn "Could not write /etc/timezone."
    fi
    log "Timezone set to '${_tz_name}'."
}

main() {
    if [ "${1:-}" = "$SUPERVISE_ARG" ]; then
        shift
        supervise
    fi

    validate_env
    run_init_script

    if [ "$(id -u)" -eq 0 ]; then
        DO_CHOWN=true
        sync_timezone
        if [ "$PUID" -ne 0 ] || [ "$PGID" -ne 0 ]; then
            ensure_group
            ensure_user
        fi
    else
        warn "Container started as non-root UID $(id -u); PUID/PGID are ignored and" \
            "no privileges are dropped."
    fi

    prepare_dirs
    write_zellij_config
    write_caddyfile
    fix_ownership

    # Default: supervise zellij web and caddy. Any other arguments are executed
    # as the runtime user instead (e.g. `docker run ... zellij --version`).
    if [ "$#" -eq 0 ]; then
        set -- "$0" "$SUPERVISE_ARG"
    fi

    if [ "$(id -u)" -ne 0 ] || { [ "$PUID" -eq 0 ] && [ "$PGID" -eq 0 ]; }; then
        log "Running as $(id -u):$(id -g)."
        exec "$@"
    fi

    log "Dropping privileges to ${RUN_USER:-$PUID}:${RUN_GROUP:-$PGID} (${PUID}:${PGID})."
    exec gosu "${PUID}:${PGID}" "$@"
}

main "$@"
