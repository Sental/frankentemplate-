#!/usr/bin/env bash
# =============================================================================
# stack-entrypoint: the entrypoint for every PHP role in the stack.
#
#   web        FrankenPHP serving Magento (the default)
#   cron       Supervisor running one loop per CRON_GROUPS entry (stack-cron-group),
#              each at its own minutes if it lists any, plus logrotate
#   consumers  Supervisor running one program per MAGENTO_CONSUMERS entry, or idle
#              when CONSUMERS_RUNNER=cron (cron starts them, in the cron container)
#   <command>  anything else, run as given as www-data
#              (set STACK_RUN_AS=root to keep root, e.g. for a debugging shell)
#
# Each mode first does the privileged preparation as root (trusting the OpenSearch
# CA, creating and owning the writable directories, writing env.php), then drops to
# www-data. PHP never runs as root here: root-owned files in var/ and generated/ would
# break the www-data workers. Supervisor itself stays root so it can
# write to the container's stdout, but every program it starts runs as www-data.
# =============================================================================
set -euo pipefail

readonly MAGENTO_ROOT=/app
readonly APP_USER=www-data
readonly APP_HOME=/var/www
readonly CA_SOURCE=/run/stack/opensearch-root-ca.pem
readonly CA_TARGET=/usr/local/share/ca-certificates/stack-opensearch-root-ca.crt
# Left by idle(), with its reason: stack-health counts an idle container as healthy.
readonly IDLE_MARKER=/tmp/stack-idle
# Supervisor retries a program that dies within startsecs, waiting one second longer each
# time, and gives up for good (FATAL) after startretries failures in a row. A program it
# gave up on would stay down until the container restarted, so it never gives up: 100000
# failures in a row take over a century. A consumer whose RabbitMQ or database is down
# comes back by itself once they're back, within about 85 s of an hour-long outage
# ending. Meanwhile stack-health reports the container unhealthy.
readonly SUPERVISOR_START_RETRIES=100000

log() { printf '[stack-entrypoint] %s\n' "$*" >&2; }

is_root() { [ "$(id -u)" -eq 0 ]; }

# The code is a Magento root once it has a composer.json. Until then (before
# `composer create-project` in a new project), touch nothing in /app.
is_magento_root() { [ -f "$MAGENTO_ROOT/composer.json" ]; }

# Magento counts as installed once .env carries its immutable values.
installed() { [ -n "${INSTALL_DATE:-}" ] && [ -n "${CRYPT_KEY:-}" ]; }

run_as_app() {
    if is_root; then
        setpriv --reuid="$APP_USER" --regid="$APP_USER" --init-groups -- env HOME="$APP_HOME" "$@"
    else
        "$@"
    fi
}

exec_as_app() {
    if is_root; then
        exec setpriv --reuid="$APP_USER" --regid="$APP_USER" --init-groups -- env HOME="$APP_HOME" "$@"
    fi
    exec "$@"
}

# Wait forever with a reason. Used by roles that can't do anything useful yet.
# Sleeping beats exiting: an exit would put the container in a restart loop that
# hides the reason. The marker tells stack-health the container is idle on purpose.
idle() {
    log "$*"
    printf '%s\n' "$*" > "$IDLE_MARKER"
    # A stop is a clean exit 0, as in cron's logrotate loop: sleep would die from Docker's
    # SIGTERM, exit 143, and that reads as a crash. bash runs the trap only while it waits.
    # idle never returns: if the sleep ends any other way, the container ends with its
    # status, as it did when idle exec'd sleep.
    local status=0
    trap 'exit 0' TERM INT
    sleep infinity &
    wait "$!" || status=$?
    exit "$status"
}

# -----------------------------------------------------------------------------
# Privileged preparation
# -----------------------------------------------------------------------------

trust_opensearch_ca() {
    [ -f "$CA_SOURCE" ] || return 0
    # ElasticSuite only offers a verify on/off switch, not a CA file, so the
    # stack's private CA must be in the system trust store for TLS verification.
    if ! cmp -s "$CA_SOURCE" "$CA_TARGET" 2>/dev/null; then
        cp "$CA_SOURCE" "$CA_TARGET"
        update-ca-certificates >/dev/null
        log "now trusting the OpenSearch CA from $CA_SOURCE"
    fi
}

ensure_dirs() {
    # FrankenPHP's embedded Caddy keeps state under XDG_CONFIG_HOME and XDG_DATA_HOME
    # (/config and /data in the image), and must be able to write it as www-data.
    install -d -o "$APP_USER" -g "$APP_USER" /config/caddy /data/caddy
    chown "$APP_USER:$APP_USER" "$APP_HOME"

    is_magento_root || return 0
    local dir
    for dir in var var/log var/cache var/session var/tmp var/report var/import var/export \
               generated generated/code generated/metadata pub/static pub/media; do
        # setgid, so directories created later inherit the group and stay group-writable.
        [ -d "$MAGENTO_ROOT/$dir" ] || install -d -o "$APP_USER" -g "$APP_USER" -m 2775 "$MAGENTO_ROOT/$dir"
    done
}

fix_ownership() {
    is_magento_root || return 0
    local dir paths=()
    for dir in var generated pub/static pub/media app/etc; do
        if [ -d "$MAGENTO_ROOT/$dir" ]; then paths+=("$MAGENTO_ROOT/$dir"); fi
    done
    [ "${#paths[@]}" -gt 0 ] || return 0
    # Only touch what www-data doesn't already own. A blanket chown -R gets slower
    # with every image uploaded, and delays every start.
    find "${paths[@]}" \( ! -user "$APP_USER" -o ! -group "$APP_USER" \) \
        -exec chown -h "$APP_USER:$APP_USER" {} +
}

prepare() {
    is_root || return 0
    trust_opensearch_ca
    ensure_dirs
    fix_ownership
}

write_env_php() {
    is_magento_root || return 0
    if ! installed; then
        log "CRYPT_KEY or INSTALL_DATE is empty, so Magento counts as not installed: env.php left as it is"
        return 0
    fi
    run_as_app php /usr/local/lib/stack/generate-env-php.php --write
}

# -----------------------------------------------------------------------------
# Modes
# -----------------------------------------------------------------------------

mode_web() {
    installed || log "warning: Magento isn't installed yet, so requests will fail until setup has run"
    # Dev only, whatever FRANKENPHP_WATCH says.
    if [ "${STACK_ENV:-}" = dev ] && [ "${FRANKENPHP_WATCH:-0}" = "1" ]; then
        # FrankenPHP gives up for good on a watched directory that doesn't exist when it
        # starts, so modules added there later wouldn't restart the workers. A new
        # project has no app/code until it has a module of its own.
        if is_magento_root; then
            run_as_app mkdir -p /app/app/code
        fi
        # Injected into each worker block of /etc/frankenphp/Caddyfile. Caddy expands
        # {$VAR} before it parses the file, so each line becomes its own directive.
        # Never watch files written at runtime (logs, caches): every write would restart
        # the workers.
        export FRANKENPHP_WORKER_EXTRA=$'watch /app/app/code/**/*.{php,xml}\nwatch /app/app/etc/*.php\nwatch /app/vendor/composer/installed.json'
        log "watch mode on: workers restart when code under app/code or app/etc changes"
    fi
    exec_as_app frankenphp run --config /etc/frankenphp/Caddyfile --adapter caddyfile
}

# Appends a Supervisor program, run as www-data, to the config being built.
#   supervisor_program NAME COMMAND STOPWAITSECS
# stopasgroup and killasgroup: stopping the program also stops whatever it started (a
# cron run, the consumers a cron run starts), rather than leaving it orphaned.
supervisor_program() {
    cat >> /tmp/supervisord.conf <<EOF

[program:$1]
command=$2
directory=${MAGENTO_ROOT}
user=${APP_USER}
environment=HOME="${APP_HOME}"
autostart=true
autorestart=true
startsecs=5
startretries=${SUPERVISOR_START_RETRIES}
stopasgroup=true
killasgroup=true
stopwaitsecs=$3
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
redirect_stderr=true
EOF
}

# A restarted container keeps /tmp, so a marker left by an earlier, idle start would make
# stack-health pass whatever Supervisor's programs are doing now.
clear_idle_marker() { rm -f "$IDLE_MARKER"; }

mode_cron() {
    clear_idle_marker
    installed || idle "cron waits for the install: recreate this container once setup has written CRYPT_KEY and INSTALL_DATE"
    local schedule group minutes count=0
    # One line per group, "<group> <minutes>", from the one parser for CRON_GROUPS. A
    # value it can't use stops the container here, with the parser's message above.
    schedule=$(run_as_app php /usr/local/lib/stack/cron-schedule.php) \
        || { log "CRON_GROUPS can't be used, so cron isn't starting"; exit 1; }
    cp /etc/stack/supervisord.conf /tmp/supervisord.conf
    while read -r group minutes; do
        [ -n "$group" ] || continue
        # Each group's loop starts its runs on a minute boundary and
        # runs them in the foreground (stack-cron-group says why).
        supervisor_program "cron-${group}" "/usr/local/bin/stack-cron-group ${group} ${minutes}" 10
        count=$((count + 1))
    done <<< "$schedule"
    [ "$count" -gt 0 ] || idle "CRON_GROUPS is empty, so there's no cron to run"
    # logrotate keeps var/log bounded, once a day. The trap makes a stop a clean exit 0,
    # as with the cron groups: without it, sh dies of the TERM and Supervisor logs a
    # warning on every stop. The sleep runs in the background so `wait` returns at once
    # when the TERM arrives, rather than when the sleep would have ended.
    supervisor_program logrotate \
        "/bin/sh -c 'trap \"exit 0\" TERM; while :; do sleep 86400 & wait \$!; logrotate -s ${MAGENTO_ROOT}/var/logrotate.state /etc/stack/logrotate.conf || echo \"[stack-cron] logrotate exited \$?\"; done'" \
        10
    log "running ${count} cron group(s) under Supervisor: ${CRON_GROUPS:-default index}"
    exec supervisord -c /tmp/supervisord.conf
}

mode_consumers() {
    clear_idle_marker
    installed || idle "consumers wait for the install: recreate this container once setup has written CRYPT_KEY and INSTALL_DATE"
    local conf=/tmp/supervisord.conf name program count=0 listed="${MAGENTO_CONSUMERS:-}"
    local -a consumers=() programs=()
    # With CONSUMERS_RUNNER=cron, cron's consumers group starts them (generate-env-php.php
    # writes the settings). This container stays up, idle, so the commands that name it
    # (bin/release, setup, bin/consumers) work the same in both modes.
    if [ "${CONSUMERS_RUNNER:-supervisor}" = cron ]; then
        [ -n "${listed//[[:space:],]/}" ] || idle "MAGENTO_CONSUMERS is empty, so there are no consumers to run"
        idle "CONSUMERS_RUNNER=cron: cron's consumers group starts the consumers in the cron container, so this one has nothing to run"
    fi
    cp /etc/stack/supervisord.conf "$conf"
    IFS=',' read -r -a consumers <<< "${MAGENTO_CONSUMERS:-}"
    for name in "${consumers[@]}"; do
        name="${name//[[:space:]]/}"
        [ -n "$name" ] || continue
        program="${name//[^A-Za-z0-9_-]/_}"
        cat >> "$conf" <<EOF

[program:${program}]
command=php ${MAGENTO_ROOT}/bin/magento queue:consumers:start ${name} --max-messages=${CONSUMER_MAX_MESSAGES:-1000}
directory=${MAGENTO_ROOT}
user=${APP_USER}
environment=HOME="${APP_HOME}"
autostart=true
autorestart=true
startsecs=5
startretries=${SUPERVISOR_START_RETRIES}
stopwaitsecs=30
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
redirect_stderr=true
EOF
        programs+=("$program")
        count=$((count + 1))
    done
    [ "$count" -gt 0 ] || idle "MAGENTO_CONSUMERS is empty, so there are no consumers to run"
    # One group, so a stop reaches every consumer at once. Otherwise each program is a
    # group of its own, and Supervisor stops the groups one after another: about a second
    # per consumer, or stopwaitsecs for one that doesn't die, while Docker kills the
    # container after its stop timeout. supervisorctl names them consumers:<program>.
    printf '\n[group:consumers]\nprograms=%s\n' "$(IFS=,; printf '%s' "${programs[*]}")" >> "$conf"
    log "running ${count} consumer(s): ${MAGENTO_CONSUMERS}"
    exec supervisord -c "$conf"
}

mode_command() {
    if [ "${STACK_RUN_AS:-app}" = "root" ]; then
        exec "$@"
    fi
    exec_as_app "$@"
}

main() {
    prepare
    write_env_php
    case "${1:-web}" in
        web)       mode_web ;;
        cron)      mode_cron ;;
        consumers) mode_consumers ;;
        *)         mode_command "$@" ;;
    esac
}

main "$@"
