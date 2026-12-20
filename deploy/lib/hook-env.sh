#!/usr/bin/env bash
# =============================================================================
# hook-env.sh MAGENTO_ROOT: prints HOOK_ENV for a production image build, with
# NAME=<commit> added for each gitlink HOOK_GITLINKS names. bin/build runs it, and so
# does CI (.github/workflows/image.yml). Both values come from the environment.
#
# HOOK_GITLINKS holds space-separated NAME=PATH pairs, each PATH relative to the Magento
# root: a folder the repository records as a gitlink, a commit of another repository (a
# submodule is one). A build hook that installs such a module needs that commit, but the
# build context has no .git, so nothing inside the build can read it. This reads it from
# the checkout's HEAD (git ls-tree), so an image is built from the committed gitlink,
# never from a change that isn't committed yet. With HOOK_GITLINKS empty it prints
# HOOK_ENV unchanged, and doesn't need git.
#
# Fails, printing nothing on stdout, when a pair isn't NAME=PATH, a NAME is already set,
# MAGENTO_ROOT isn't a git checkout, or a PATH isn't a gitlink in HEAD.
# =============================================================================
set -euo pipefail

root=${1:?usage: hook-env.sh <magento root>}
hook_env=${HOOK_ENV:-}

fail() {
    printf 'hook-env: %s\n' "$*" >&2
    exit 1
}

# read -a splits on whitespace without expanding globs.
read -r -a links <<< "${HOOK_GITLINKS:-}"
read -r -a pairs <<< "$hook_env"

out=$hook_env
for link in "${links[@]}"; do
    name=${link%%=*}
    path=${link#*=}
    if [[ "$link" != *=* || ! "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ || -z "$path" ]]; then
        fail "HOOK_GITLINKS: '$link' isn't NAME=PATH (NAME a variable name, PATH a folder relative to the Magento root)"
    fi
    for pair in "${pairs[@]}"; do
        [ "${pair%%=*}" != "$name" ] || fail "HOOK_GITLINKS: $name is already set, in HOOK_ENV or earlier in HOOK_GITLINKS"
    done
    entry=$(git -C "$root" ls-tree HEAD -- "$path") \
        || fail "HOOK_GITLINKS needs git to read HEAD in $root, and that failed (above): is it a git checkout?"
    # A gitlink's entry: "160000 commit <hash><TAB><path>".
    read -r mode type commit _ <<< "$entry"
    if [ "${mode:-}" != 160000 ] || [ "${type:-}" != commit ]; then
        if [ -z "$entry" ]; then
            fail "HOOK_GITLINKS: $root's HEAD has nothing at $path"
        fi
        fail "HOOK_GITLINKS: $path in $root's HEAD is a $type, not a gitlink"
    fi
    out="${out:+$out }$name=$commit"
    pairs+=("$name=$commit")
done
printf '%s\n' "$out"
