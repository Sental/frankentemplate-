#!/usr/bin/env bash
# =============================================================================
# stack-cron-group GROUP [MINUTES]: one cron group's loop. Supervisor runs it in the
# cron container, one program per CRON_GROUPS entry (stack-entrypoint writes them).
#
#   MINUTES  comma-separated minutes of the hour to run at, already checked by
#            cron-schedule.php. Without it, the group runs every minute.
#
# The group runs in the foreground, with --bootstrap=standaloneProcessStarted=1. For a
# group with use_separate_process=1, a plain `cron:run --group` starts the real run in
# the background (its output in var/log/magento.cron.<group>.log) and returns at once,
# so the work would run outside this program. The flag is the one Magento gives that
# background run itself: the run happens here instead, still under the group's lock.
#
# One run at a time. A run still going at a listed minute skips that minute: the next
# run is at the first listed minute after it ends.
# =============================================================================
set -euo pipefail

readonly MAGENTO_ROOT=/app
readonly group=${1:?usage: stack-cron-group GROUP [MINUTES]}
readonly minutes=${2:-}

log() { printf '[stack-cron-group %s] %s\n' "$group" "$*" >&2; }

# seconds_to_next: seconds until the start of the next listed minute after the current
# one, or of the next minute when there's no list. Minutes of the hour come from the
# epoch, so they're UTC's (the same minutes as any whole-hour time zone).
seconds_to_next() {
    local now minute m ahead best=3600
    now=$(date +%s)
    if [ -z "$minutes" ]; then
        printf '%d' $(( 60 - now % 60 ))
        return
    fi
    minute=$(( now / 60 % 60 ))
    for m in ${minutes//,/ }; do
        # Whole minutes from the start of this minute to the start of minute m, 1 to 60:
        # m itself, when it's the current minute, comes round again in an hour.
        ahead=$(( (m - minute + 59) % 60 + 1 ))
        if [ "$ahead" -lt "$best" ]; then
            best=$ahead
        fi
    done
    printf '%d' $(( best * 60 - now % 60 ))
}

# Supervisor stops the program's whole process group (stopasgroup), so a TERM reaches
# the sleep or the cron run as well as this loop.
trap 'exit 0' TERM INT

if [ -n "$minutes" ]; then
    log "running at minutes $minutes of each hour"
else
    log "running every minute"
fi
while :; do
    # In the background, so a TERM is handled at once rather than when the sleep ends.
    sleep "$(seconds_to_next)" &
    wait $!
    php "$MAGENTO_ROOT/bin/magento" cron:run --group="$group" --bootstrap=standaloneProcessStarted=1 \
        || log "cron:run exited $?"
done
