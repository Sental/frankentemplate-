#!/usr/bin/env bash
# =============================================================================
# deploy/ci/deploy.sh: CI's side of a deploy, run on the runner by the deploy and
# sync-deploy workflows. It reaches the server over SSH as the deploy user, and works in
# the stack root there (deploy/README.md, "Deploying").
#
#   bash deploy/ci/deploy.sh sync            make the server's deploy/ match this checkout
#   bash deploy/ci/deploy.sh release IMAGE   pull IMAGE on the server, then bin/release IMAGE
#   bash deploy/ci/deploy.sh rollback        bin/release --rollback
#
# Settings come from the environment; the workflows map the deploy environment's to them:
#   DEPLOY_HOST          the server
#   DEPLOY_PATH          the stack root on it, e.g. /opt/myshop
#   DEPLOY_KNOWN_HOSTS   the server's host keys, as `ssh-keyscan` prints them. No other
#                        host key is accepted.
#   DEPLOY_SSH_KEY       the deploy user's private key
#   DEPLOY_PORT          default 22
#   DEPLOY_USER          default deploy
#   REGISTRY_USERNAME, REGISTRY_TOKEN
#                        a read-only registry token, for a private image. It's held in
#                        memory for one pull and never written to the server's disk:
#                        Docker gets it from ci/credential-helper, so the server keeps no
#                        login.
# =============================================================================
set -euo pipefail

die()  { printf 'deploy: %s\n' "$*" >&2; exit 1; }
info() { printf 'deploy: %s\n' "$*" >&2; }

usage() {
    cat >&2 <<'USAGE'
Usage:
  bash deploy/ci/deploy.sh sync            make the server's deploy/ match this checkout
  bash deploy/ci/deploy.sh release IMAGE   pull IMAGE on the server, then bin/release IMAGE
  bash deploy/ci/deploy.sh rollback        bin/release --rollback
USAGE
    exit 1
}

# The checkout's deploy/: this script lives in deploy/ci/.
DEPLOY_DIR=$(cd "$(dirname "$0")/.." && pwd)

for name in DEPLOY_HOST DEPLOY_PATH DEPLOY_KNOWN_HOSTS DEPLOY_SSH_KEY; do
    [ -n "${!name:-}" ] || die "$name is empty: set it in the deploy environment (deploy/README.md, \"Deploying\")"
done
# The credential helper puts the registry login into JSON as it is (ci/credential-helper).
for name in REGISTRY_USERNAME REGISTRY_TOKEN; do
    case "${!name:-}" in
        *[\"\\]*|*[[:cntrl:]]*)
            die "$name contains a quote, a backslash or a control character (a newline pasted with it counts), which the registry login can't carry" ;;
    esac
done
TARGET="${DEPLOY_USER:-deploy}@$DEPLOY_HOST"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
(
    umask 077
    printf '%s\n' "$DEPLOY_SSH_KEY" > "$TMP/key"
    printf '%s\n' "$DEPLOY_KNOWN_HOSTS" > "$TMP/known_hosts"
)
# StrictHostKeyChecking with DEPLOY_KNOWN_HOSTS as the only known_hosts: a host key that
# isn't listed there is refused, never learned. The keepalives make a dead connection fail
# within about a minute rather than hang.
SSH=(ssh -p "${DEPLOY_PORT:-22}" -i "$TMP/key" -o IdentitiesOnly=yes -o BatchMode=yes
     -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$TMP/known_hosts"
     -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

# remote SCRIPT [ARG...]: runs SCRIPT with bash on the server, in the stack root, under
# set -euo pipefail, with each ARG quoted for the remote shell as $1, $2, ...
remote() {
    local script=$1 cmd args=""
    shift
    printf -v cmd 'cd %q && bash -c %q _' "$DEPLOY_PATH" "set -euo pipefail
$script"
    if [ $# -gt 0 ]; then
        printf -v args ' %q' "$@"
    fi
    "${SSH[@]}" "$TARGET" "$cmd$args"
}

# connect: fails early, and plainly, on a wrong host, key, host key or path.
connect() {
    remote 'test -d deploy' \
        || die "can't reach $DEPLOY_PATH/deploy on $TARGET (above). Check DEPLOY_HOST, DEPLOY_USER, DEPLOY_SSH_KEY, DEPLOY_KNOWN_HOSTS and DEPLOY_PATH, and that setup server has run there."
}

cmd_sync() {
    local rsh changes
    local -a rsync
    printf -v rsh '%q ' "${SSH[@]}"
    # -c compares content, so a file edited by hand on the server counts as a difference.
    # -p keeps the exec bits. --delete removes what this commit doesn't have: a hook deleted
    # from the repository would otherwise keep running.
    rsync=(rsync -rlpc --delete --itemize-changes -e "$rsh" "$DEPLOY_DIR/" "$TARGET:$DEPLOY_PATH/deploy/")
    changes=$("${rsync[@]}" --dry-run) || die "rsync couldn't compare deploy/ with the server's (above)"
    if [ -z "$changes" ]; then
        info "the server's deploy/ already matches this commit"
        return 0
    fi
    info "the server's deploy/ differs from this commit (rsync's list: *deleting is a file only the server has):"
    printf '%s\n' "$changes" >&2
    "${rsync[@]}" >/dev/null || die "rsync failed (above)"
    info "synced. Rendering, then reloading Caddy."
    remote 'bin/render && bin/caddy-reload'
    info "a changed compose file reaches a running service only when it's recreated: a release recreates the app, cron and the consumers, and bin/start <service> the others"
}

# registry_of IMAGE: the registry IMAGE comes from, or nothing for Docker Hub, whose address
# the pull fills in.
registry_of() {
    local first=${1%%/*}
    if [ "$first" != "$1" ] && { [[ "$first" == *.* ]] || [[ "$first" == *:* ]] || [ "$first" = localhost ]; }; then
        printf '%s' "$first"
    fi
}

# pull IMAGE: pulls IMAGE on the server unless it's there already. CI's tags never move, so
# one that's there is that image.
pull() {
    local image=$1 script
    # shellcheck disable=SC2016 # $1 expands on the server
    if remote 'docker image inspect "$1" >/dev/null 2>&1' "$image"; then
        info "$image is already on the server"
        return 0
    fi
    if [ -z "${REGISTRY_TOKEN:-}" ]; then
        info "pulling $image on the server, without a login (REGISTRY_TOKEN is empty)"
        # shellcheck disable=SC2016 # $1 expands on the server
        remote 'docker pull "$1"' "$image"
        return 0
    fi
    [ -n "${REGISTRY_USERNAME:-}" ] || die "REGISTRY_TOKEN is set, but REGISTRY_USERNAME is empty"
    info "pulling $image on the server, with the registry login held in memory for this pull only"
    # The token arrives on stdin, never on a command line, and then lives only in the
    # environment of docker pull and of the credential helper Docker asks for it. The
    # throwaway Docker config names the helper and holds nothing secret. Docker Hub's address
    # is the one Docker asks the helper about for a Hub image.
    script=$(cat <<'SH'
helper=deploy/ci/credential-helper
[ -x "$helper/docker-credential-deploy" ] \
    || { echo "deploy: $PWD/$helper/docker-credential-deploy is missing or not executable: sync deploy/ first" >&2; exit 1; }
config=$(mktemp -d)
trap 'rm -rf "$config"' EXIT
IFS= read -r token
echo '{"credsStore": "deploy"}' > "$config/config.json"
DEPLOY_REGISTRY=${3:-https://index.docker.io/v1/} DEPLOY_REGISTRY_USERNAME=$1 DEPLOY_REGISTRY_TOKEN=$token \
    PATH="$PWD/$helper:$PATH" DOCKER_CONFIG=$config docker pull "$2"
SH
)
    printf '%s\n' "$REGISTRY_TOKEN" | remote "$script" "$REGISTRY_USERNAME" "$image" "$(registry_of "$image")"
}

# pull_previous: for a rollback, pulls the image from before the last release, if it's no
# longer on the server. With none recorded, bin/release says why it can't roll back.
pull_previous() {
    local previous
    previous=$(remote 'if [ -f .stack/release/last ]; then sed -n "s/^previous=//p" .stack/release/last; fi')
    if [ -n "$previous" ]; then
        pull "$previous"
    fi
}

# summary STATUS: bin/release's outcome lines, for the job's summary page.
summary() {
    local status=$1 lines
    [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
    lines=$(grep -E 'window lasted|is live on|release of .* failed|rollback to .* failed|THE STORE IS ONLY PARTLY UP|MAINTENANCE MODE IS ON' "$TMP/release.log" || true)
    {
        printf '### bin/release on %s: exit %s\n\n' "$DEPLOY_HOST" "$status"
        printf '~~~\n%s\n~~~\n' "${lines:-(no outcome line: see the step log)}"
    } >> "$GITHUB_STEP_SUMMARY"
}

# run_release ARG...: bin/release ARG... on the server, started with nohup. If the
# connection drops, the release carries on there instead of stopping in its window. This
# follows its log until it ends, and exits with its exit code.
run_release() {
    local id="${GITHUB_RUN_ID:-manual}-${GITHUB_RUN_ATTEMPT:-1}" script status=0
    script=$(cat <<'SH'
id=$1
shift
log=".stack/release/ci-$id.log"
code=".stack/release/ci-$id.exit"
mkdir -p .stack/release
# The newest 20 runs' logs are kept.
find .stack/release -maxdepth 1 -name 'ci-*.log' -printf '%T@ %p\n' | sort -rn | tail -n +21 | cut -d' ' -f2- \
    | while IFS= read -r old; do rm -f "$old" "${old%.log}.exit"; done
rm -f "$code"
nohup bash -c 'code=$1; shift; bin/release "$@"; echo "$?" > "$code"' _ "$code" "$@" > "$log" 2>&1 < /dev/null &
pid=$!
echo "deploy: bin/release runs on the server as process $pid, logging to $PWD/$log" >&2
tail -n +1 -f --pid="$pid" "$log"
if [ ! -f "$code" ]; then
    echo "deploy: bin/release ended without an exit code, so it was killed. Its log: $PWD/$log" >&2
    exit 1
fi
exit "$(cat "$code")"
SH
)
    remote "$script" "$id" "$@" | tee "$TMP/release.log" || status=$?
    summary "$status"
    if [ "$status" -eq 255 ]; then
        die "the SSH connection failed or dropped. If bin/release had started, it carries on on the server: its log is $DEPLOY_PATH/.stack/release/ci-$id.log"
    fi
    return "$status"
}

case "${1:-}" in
    sync)
        [ $# -eq 1 ] || usage
        connect
        cmd_sync
        ;;
    release)
        [ $# -eq 2 ] || usage
        connect
        pull "$2"
        run_release "$2"
        ;;
    rollback)
        [ $# -eq 1 ] || usage
        connect
        pull_previous
        run_release --rollback
        ;;
    *)
        usage
        ;;
esac
