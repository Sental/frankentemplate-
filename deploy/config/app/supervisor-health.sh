#!/usr/bin/env bash
# =============================================================================
# stack-health: the health check of the cron and consumers containers (the compose
# templates run it; the image's own check is the app's HTTP one).
#
#   healthy    every Supervisor program has been RUNNING for MIN_UPTIME (30 s) or more,
#              or the container is idle on purpose (stack-entrypoint's idle() leaves
#              /tmp/stack-idle)
#   unhealthy  any program RUNNING for less, or in another state (STARTING, BACKOFF:
#              retrying a failed start, EXITED, STOPPED, FATAL, UNKNOWN), or Supervisor
#              doesn't answer
#
# Why the uptime: a program that fails after startsecs (5 s) counts as started, so
# Supervisor restarts it at once and it never shows BACKOFF. With RabbitMQ down, each
# consumer ran about 11 s and failed, again and again: RUNNING most of the time, so a
# check of the state alone passed by chance. Each run is short of 30 s, so this check
# fails every time instead. It also means a program that can never start doesn't pass
# Docker's first check, which is all `up --wait` needs to count the container healthy.
#
# Routine restarts: a consumer restarts after CONSUMER_MAX_MESSAGES, and fails the check
# for its first 30 s. The compose templates mark the container unhealthy only after 3
# failed checks in a row, 30 s apart, and one restart spans at most two. The cost:
# restarts less than 30 s apart for 90 s in a row (several consumers working through
# their messages under heavy load) show unhealthy, though nothing is wrong and nothing
# slows down.
#
# Docker restarts nothing on an unhealthy container; the state shows in bin/status,
# makes the waits for cron and the consumers (setup, bin/release) fail, and is what
# Dozzle's alerts watch. The lines printed go into Docker's health log (docker inspect).
# =============================================================================
set -uo pipefail

readonly IDLE_MARKER=/tmp/stack-idle
readonly SUPERVISOR_CONF=/tmp/supervisord.conf
readonly MIN_UPTIME=30

if [ -f "$IDLE_MARKER" ]; then
    printf 'idle: %s\n' "$(cat "$IDLE_MARKER")"
    exit 0
fi

# The states are read from supervisorctl's output, so the lines that fail can be printed.
status=$(supervisorctl -c "$SUPERVISOR_CONF" status 2>&1)
if [ -z "$status" ]; then
    echo "Supervisor listed no programs"
    exit 1
fi
# A RUNNING line ends "pid 585, uptime 0:02:52", or "uptime 3 days, 2:03:04" past a day.
# Every line that fails is printed: another state, an uptime under MIN_UPTIME, or a line
# that can't be read.
not_ready=$(printf '%s\n' "$status" | awk -v min="$MIN_UPTIME" '
    $2 != "RUNNING" { print; next }
    {
        i = index($0, "uptime ")
        if (i == 0) { print; next }
        up = substr($0, i + 7)
        if (up ~ /day/) next
        if (split(up, t, ":") != 3) { print; next }
        if (t[1] * 3600 + t[2] * 60 + t[3] < min) print
    }')
if [ -n "$not_ready" ]; then
    printf '%s\n' "$not_ready"
    exit 1
fi
echo "every program running for ${MIN_UPTIME} s or more"
