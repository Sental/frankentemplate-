# shellcheck shell=bash
# =============================================================================
# Dozzle's logins and alert rules on a server (deploy/README.md, Monitoring), for
# deploy/setup, bin/dozzle-user and bin/dozzle-alerts. Sourced after deploy/bin/_lib.sh.
#
# A server's Dozzle asks for a login (DOZZLE_AUTH_PROVIDER=simple), and reads its users
# from DATA_DIR/dozzle/users.yml when it starts. With no users.yml it exits, and Docker
# restarts it in a loop. Dev's Dozzle has no login: Caddy serves it on 127.0.0.1 only.
# Its alert rules are in DATA_DIR/dozzle/notifications.yml, seeded once from
# deploy/config/dozzle.
# =============================================================================

# Dozzle can read every container's logs, customer data included.
readonly DOZZLE_MIN_PASSWORD_LENGTH=12

# server_dozzle_alerts DATA_DIR: seeds the server's Dozzle with the template's alert
# rules, once: deploy/config/dozzle/subscriptions.yml, with {{PROJECT}} replaced, then
# dispatcher-<ALERT_WEBHOOK_FORMAT>.yml, written as DATA_DIR/dozzle/notifications.yml.
# - A notifications.yml already there is kept: Dozzle's Notifications page owns it.
# - With ALERT_WEBHOOK_URL empty, nothing is written: a seed with no destination would
#   only fail to send. A later run (setup, bin/dozzle-alerts) seeds it.
# - A wrong ALERT_WEBHOOK_FORMAT stops here, naming the formats.
# The file holds no secret: the URL stays the literal ${ALERT_WEBHOOK_URL}, which Dozzle
# expands when it sends. Dozzle reads the file only when it starts, so a running Dozzle
# is restarted after the file is written.
server_dozzle_alerts() {
    local dir="$1/dozzle" format name rules running tmp
    local file="$dir/notifications.yml"
    if [ -f "$file" ]; then
        info "Dozzle's alerts: $file (kept: Dozzle's Notifications page owns it)"
        return 0
    fi
    if [ -z "$(env_get ALERT_WEBHOOK_URL)" ]; then
        info "Dozzle's alerts aren't set up: set ALERT_WEBHOOK_URL and ALERT_WEBHOOK_FORMAT in .env, then run bin/dozzle-alerts (deploy/README.md, Monitoring)"
        return 0
    fi
    # One for each dispatcher-<format>.yml in deploy/config/dozzle.
    format=$(env_get ALERT_WEBHOOK_FORMAT)
    case "$format" in
        slack|discord|ntfy|teams) ;;
        *) die "ALERT_WEBHOOK_FORMAT must be slack, discord, ntfy or teams (got '$format')" ;;
    esac
    [ -w "$dir" ] || die "$dir isn't writable by $(id -un), so Dozzle's alerts can't be stored"

    name=$(project)
    rules=$(< "$DEPLOY_DIR/config/dozzle/subscriptions.yml")
    tmp="$file.tmp.$$"
    {
        printf '%s\n' "${rules//"{{PROJECT}}"/$name}"
        cat "$DEPLOY_DIR/config/dozzle/dispatcher-$format.yml"
    } > "$tmp"
    chmod 0644 "$tmp"
    mv "$tmp" "$file"
    info "Dozzle's alerts: seeded $file ($format)"
    # Assigned alone, so a compose failure stops here rather than reading as "not running".
    running=$(compose ps -q --status running "$(service dozzle)")
    if [ -n "$running" ]; then
        info "restarting Dozzle, which reads its alerts only when it starts"
        compose restart "$(service dozzle)"
    fi
}

# dozzle_user_exists NAME FILE: true when FILE's `users:` map has the key NAME. The keys
# are the map's first indentation level; the fields under each user (name, email,
# filter, ...) are deeper, so a user called "name" isn't mistaken for a field.
dozzle_user_exists() {
    NAME="$1" awk '
        BEGIN { name = ENVIRON["NAME"]; found = 0 }
        /^users:/ { in_users = 1; next }
        in_users && /^[^[:space:]]/ { in_users = 0 }
        in_users && /^[[:space:]]+[^[:space:]#]/ {
            match($0, /^[[:space:]]+/)
            if (!first) first = RLENGTH
            if (RLENGTH == first) {
                key = $0
                sub(/^[[:space:]]+/, "", key)
                sub(/:.*$/, "", key)
                if (key == name) found = 1
            }
        }
        END { exit found ? 0 : 1 }' "$2"
}

# dozzle_add_user NAME FILE: asks for NAME's password twice, without echo, and adds NAME
# to FILE, creating it (mode 0600) if it's missing. A user already in FILE is refused:
# remove their entry first to replace them.
# The password reaches Dozzle's own `generate` on stdin, never a command line, and
# Dozzle keeps only its bcrypt hash. generate runs in a one-off Dozzle container, so it
# needs the rendered compose files, and it works while Dozzle itself is down.
# The caller checks for a terminal: its message says what to do without one.
dozzle_add_user() {
    local name=$1 file=$2 password again generated tmp
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || die "a user name is letters, digits, '.', '_' and '-' (got '$name')"
    if [ -f "$file" ] && dozzle_user_exists "$name" "$file"; then
        die "$name is already in $file: remove their entry first to replace them"
    fi

    read -r -s -p "Password for $name: " password
    echo >&2
    [ "${#password}" -ge "$DOZZLE_MIN_PASSWORD_LENGTH" ] \
        || die "the password must be at least $DOZZLE_MIN_PASSWORD_LENGTH characters: Dozzle can read every container's logs"
    read -r -s -p "Again: " again
    echo >&2
    [ "$password" = "$again" ] || die "the two passwords differ"

    # One user's users.yml on stdout: `users:`, then the user's entry.
    generated=$(printf '%s\n' "$password" | compose run --rm --no-deps -T "$(service dozzle)" generate "$name") \
        || die "Dozzle's generate failed (above)"
    [ "$(printf '%s\n' "$generated" | head -n 1)" = "users:" ] \
        || die "Dozzle's generate printed something other than a users.yml: nothing was written"

    tmp="$file.tmp.$$"
    # The redirect is inside the subshell, after umask: one outside it would create the
    # file before umask applies, readable by everyone.
    (
        umask 077
        {
            if [ -f "$file" ]; then
                cat "$file"
                # A file that doesn't end in a newline would join its last line to the new entry.
                if [ -n "$(tail -c 1 "$file")" ]; then echo; fi
                printf '%s\n' "$generated" | tail -n +2
            else
                printf '%s\n' "$generated"
            fi
        } > "$tmp"
    )
    mv "$tmp" "$file"
}
