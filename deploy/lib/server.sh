# shellcheck shell=bash
# =============================================================================
# Host provisioning for `deploy/setup server`, on Ubuntu or Debian.
#
# Each step checks first and acts only if it has to, so a re-run changes nothing
# that's already right. With --stack-only, no step installs or changes anything: each
# one only checks, every unmet prerequisite is collected, and setup stops listing
# them all.
# =============================================================================

UNMET=()

# server_need DESCRIPTION: records an unmet prerequisite (--stack-only) or stops.
server_need() {
    if [ "${STACK_ONLY:-0}" = "1" ]; then
        UNMET+=("$1")
    else
        die "$1"
    fi
}

server_report_unmet() {
    [ "${#UNMET[@]}" -eq 0 ] && return 0
    printf 'setup: --stack-only installs nothing, and these prerequisites are missing:\n' >&2
    printf '  - %s\n' "${UNMET[@]}" >&2
    printf 'Run setup server without --stack-only to install them, or fix them by hand.\n' >&2
    exit 1
}

# mem_mib VALUE: a Compose memory value (3g, 512m, 2048k, 1gb, or plain bytes) in MiB.
# Fails, printing nothing, on anything else, such as a fraction like 1.5g.
mem_mib() {
    local v=${1,,}
    v=${v%b}
    case "$v" in
        *[!0-9kmg]* | "" ) return 1 ;;
        *g) [[ "${v%g}" =~ ^[0-9]+$ ]] && echo $(( ${v%g} * 1024 )) ;;
        *m) [[ "${v%m}" =~ ^[0-9]+$ ]] && echo $(( ${v%m} )) ;;
        *k) [[ "${v%k}" =~ ^[0-9]+$ ]] && echo $(( ${v%k} / 1024 )) ;;
        *)  [[ "$v" =~ ^[0-9]+$ ]] && echo $(( v / 1048576 )) ;;
    esac
}

# server_memory_check: what the stack's memory caps add up to during a release, when
# both app colours run at once, against the host's RAM. It only warns: how much to run
# on a host is the operator's decision, and the caps are ceilings, not usage.
server_memory_check() {
    local host_kib host_mib total=0 spec key def count value mib
    local -a lines=()
    host_kib=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
    if [ -z "$host_kib" ]; then
        warn "can't read the host's RAM from /proc/meminfo, so the memory caps aren't checked"
        return 0
    fi
    host_mib=$(( host_kib / 1024 ))
    for spec in APP_MEM_LIMIT:3g:2 CRON_MEM_LIMIT:2g:1 CONSUMERS_MEM_LIMIT:2g:1 \
                MARIADB_MEM_LIMIT:2g:1 OPENSEARCH_MEM_LIMIT:3g:1 DOZZLE_MEM_LIMIT:256m:1; do
        IFS=: read -r key def count <<< "$spec"
        value=$(env_get "$key" "$def")
        if ! mib=$(mem_mib "$value"); then
            warn "can't add up $key=$value (use whole numbers with k, m or g), so the memory caps aren't checked"
            return 0
        fi
        total=$(( total + mib * count ))
        lines+=("$(printf '  %d x %-20s %6s = %6d MiB' "$count" "$key" "$value" $(( mib * count )))")
    done
    if [ "$total" -le "$host_mib" ]; then
        info "memory caps during a release: $total MiB of the host's $host_mib MiB"
        return 0
    fi
    warn "the stack's memory caps add up to $total MiB during a release, more than the host's $host_mib MiB:"
    printf '%s\n' "${lines[@]}" >&2
    printf '%s\n' \
        "  Not capped, on top of that: Valkey (VALKEY_*_MEMORY), RabbitMQ, Varnish (VARNISH_SIZE) and Caddy." \
        "  The caps are ceilings, not usage, so this may be fine. If it isn't, lower the caps or the" \
        "  FRANKENPHP_*_WORKERS in .env (.env.example has the sizing rule), then re-run setup." >&2
}

server_require_root() {
    [ "$(id -u)" -eq 0 ] || die "setup server must run as root (sudo -E deploy/setup server ...), unless --stack-only"
}

server_os() {
    [ -r /etc/os-release ] || die "can't identify the OS (/etc/os-release is missing)"
    # shellcheck disable=SC1091 # a system file, read for ID and the codename only
    . /etc/os-release
    case "${ID:-}" in
        ubuntu|debian) printf '%s' "$ID" ;;
        *) die "setup server supports Ubuntu and Debian (this is '${ID:-unknown}'). Install Docker yourself and use --stack-only." ;;
    esac
}

# Docker Engine and the compose plugin, from Docker's own apt repository
# (https://docs.docker.com/engine/install/ubuntu/), not the distro's older packages.
server_docker() {
    if docker version --format '{{.Server.Version}}' >/dev/null 2>&1 \
        && docker compose version >/dev/null 2>&1 && docker buildx version >/dev/null 2>&1; then
        info "Docker Engine $(docker version --format '{{.Server.Version}}'), compose $(docker compose version --short): present"
        return 0
    fi
    if [ "${STACK_ONLY:-0}" = "1" ]; then
        server_need "Docker Engine with the compose and buildx plugins"
        return 0
    fi
    local os codename
    os=$(server_os)
    # shellcheck disable=SC1091
    codename=$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
    info "installing Docker Engine from download.docker.com ($os $codename)"
    apt-get update -q
    apt-get install -y -q ca-certificates curl
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL "https://download.docker.com/linux/$os/gpg" -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/$os
Suites: $codename
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
    apt-get update -q
    apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
}

# rsync: CI's sync of deploy/ runs it at both ends.
server_rsync() {
    if command -v rsync >/dev/null 2>&1; then
        info "rsync: present"
        return 0
    fi
    if [ "${STACK_ONLY:-0}" = "1" ]; then
        server_need "rsync (CI syncs deploy/ to this server with it)"
        return 0
    fi
    info "installing rsync"
    apt-get update -q
    apt-get install -y -q rsync
}

# vm.max_map_count for OpenSearch, persisted in /etc/sysctl.d.
server_sysctl() {
    local current
    current=$(cat /proc/sys/vm/max_map_count)
    if [ "$current" -ge 262144 ] && grep -qs 'vm.max_map_count' /etc/sysctl.d/*.conf /etc/sysctl.conf; then
        info "vm.max_map_count=$current, persisted: present"
        return 0
    fi
    if [ "${STACK_ONLY:-0}" = "1" ]; then
        [ "$current" -ge 262144 ] || server_need "vm.max_map_count >= 262144 (now $current)"
        return 0
    fi
    printf 'vm.max_map_count = 262144\n' > /etc/sysctl.d/99-opensearch.conf
    sysctl -q --system
    info "vm.max_map_count set to 262144 (/etc/sysctl.d/99-opensearch.conf)"
}

# server_deploy_user USER [PUBKEY_FILE]: the user CI deploys as, in the docker group.
server_deploy_user() {
    local user=$1 key=${2:-} home
    if id "$user" >/dev/null 2>&1; then
        info "deploy user '$user': present"
    elif [ "${STACK_ONLY:-0}" = "1" ]; then
        server_need "the deploy user '$user'"
        return 0
    else
        useradd -m -s /bin/bash "$user"
        info "created user '$user' (no password; SSH keys only)"
    fi
    if id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
        :
    elif [ "${STACK_ONLY:-0}" = "1" ]; then
        server_need "'$user' in the docker group"
    else
        usermod -aG docker "$user"
        info "added '$user' to the docker group"
    fi
    [ -n "$key" ] || return 0
    [ "${STACK_ONLY:-0}" = "1" ] && return 0
    [ -f "$key" ] || die "--deploy-key: no such file: $key"
    home=$(getent passwd "$user" | cut -d: -f6)
    install -d -m 0700 -o "$user" -g "$user" "$home/.ssh"
    touch "$home/.ssh/authorized_keys"
    if ! grep -qxF "$(cat "$key")" "$home/.ssh/authorized_keys"; then
        cat "$key" >> "$home/.ssh/authorized_keys"
        info "added the key from $key to $user's authorized_keys"
    fi
    chown "$user:$user" "$home/.ssh/authorized_keys"
    chmod 0600 "$home/.ssh/authorized_keys"
}

# The firewall: SSH, HTTP and HTTPS (and HTTP/3). SSH is allowed BEFORE ufw is
# enabled, so enabling it can't lock you out. Docker publishes only Caddy's ports, so
# nothing else is reachable even though Docker bypasses ufw for published ports.
server_firewall() {
    [ "${NO_FIREWALL:-0}" = "1" ] && { info "firewall: skipped (--no-firewall)"; return 0; }
    if ! command -v ufw >/dev/null 2>&1; then
        if [ "${STACK_ONLY:-0}" = "1" ]; then
            warn "ufw isn't installed; firewall not checked"
            return 0
        fi
        apt-get install -y -q ufw
    fi
    local status
    status=$(ufw status 2>/dev/null | head -n1)
    if [ "${STACK_ONLY:-0}" = "1" ]; then
        [[ "$status" == *active* && "$status" != *inactive* ]] || warn "ufw isn't active"
        return 0
    fi
    ufw allow 22/tcp >/dev/null
    ufw allow 80/tcp >/dev/null
    ufw allow 443/tcp >/dev/null
    ufw allow 443/udp >/dev/null
    if [[ "$status" == *inactive* ]]; then
        ufw --force enable >/dev/null
        info "ufw enabled: 22, 80, 443 (tcp) and 443 (udp) allowed"
    else
        info "ufw active; 22, 80 and 443 allowed"
    fi
}

# server_data_dirs DATA_DIR USER: owned the way each container needs. MariaDB runs as uid
# 999; Magento in the prod image as www-data, uid 33. Dozzle's (its users and alert
# rules) is private: server_stack_owner hands it to the deploy user, whose bin/dozzle-user
# writes the users, and Dozzle reads it as the container's root. With --stack-only, the
# snapshots directory must exist too, owned by USER, the deploy user: bin/release, as that
# user, snapshots the database there before each release that runs setup:upgrade, and
# stops without it. Without --stack-only, server_stack_owner creates it.
server_data_dirs() {
    local data=$1 user=$2
    if [ "${STACK_ONLY:-0}" = "1" ]; then
        local d
        for d in mysql media var dozzle; do
            [ -d "$data/$d" ] || server_need "the data directory $data/$d"
        done
        if [ ! -d "$data/snapshots" ]; then
            server_need "the data directory $data/snapshots, owned by '$user' (bin/release's database snapshots)"
        elif [ "$(stat -c %u "$data/snapshots")" != "$(id -u "$user")" ]; then
            server_need "$data/snapshots owned by '$user', not $(stat -c %U "$data/snapshots") (bin/release's database snapshots)"
        fi
        return 0
    fi
    install -d -m 0750 -o 999 -g 999 "$data/mysql"
    install -d -m 2775 -o 33 -g 33 "$data/media" "$data/var"
    install -d -m 0700 "$data/dozzle"
    info "data directories under $data: present"
}

# server_dozzle_login DATA_DIR [FILE]: gives the server's Dozzle its first login, which
# it needs to start (lib/dozzle.sh). A users.yml already there (a re-run) is kept. FILE
# (--dozzle-users) is a users.yml made elsewhere, by bin/dozzle-user or Dozzle's
# `generate`; without it, setup asks for a name and a password, which needs a terminal.
# Run after bin/render: the login is made with generate, through compose.
server_dozzle_login() {
    local dir="$1/dozzle" from=${2:-} name
    local file="$dir/users.yml"
    if [ -f "$file" ]; then
        if [ -n "$from" ]; then
            warn "--dozzle-users applies only when Dozzle has no login yet, and $file has its logins: ignoring it"
        fi
        info "Dozzle's logins: $file (kept)"
        return 0
    fi
    [ -w "$dir" ] || die "$dir isn't writable by $(id -un), so Dozzle's login can't be stored"
    if [ -n "$from" ]; then
        if [ ! -f "$from" ] || [ ! -r "$from" ]; then die "--dozzle-users $from isn't a readable file"; fi
        grep -q '^users:' "$from" || die "--dozzle-users $from isn't a Dozzle users.yml: it has no 'users:' line"
        install -m 0600 "$from" "$file"
        info "Dozzle's logins: copied from $from to $file"
        return 0
    fi
    [ -t 0 ] || die "Dozzle needs a login on a server, and its password is typed: re-run setup in a terminal, or pass --dozzle-users FILE (deploy/README.md, Monitoring)"
    info "Dozzle (the container logs and the alerts) needs a login on a server. bin/dozzle-user adds more later."
    read -r -p "Dozzle login name: " name
    dozzle_add_user "$name" "$file"
    info "Dozzle's logins: $name added to $file"
}

# server_stack_owner USER DATA_DIR: hands the deploy user what CI's deploy writes as that
# user. The sync replaces deploy/; bin/render renames new files into the stack root and
# .stack/, reads .stack/opensearch/hashes.env and rewrites .env; bin/release writes .env,
# .stack/release and the snapshots; bin/dozzle-user writes Dozzle's users. Membership of
# the docker group already makes the user root's equal on this host, so this grants
# nothing new. Two things keep their owners:
# OpenSearch's certificates and CA key, which OpenSearch's uid reads, and the data
# directories (MariaDB's and www-data's). setup runs this last, because its own renders,
# as root, replace files with root's.
server_stack_owner() {
    local user=$1 data=$2 stack="$STACK_ROOT/.stack" path
    if [ "$DEPLOY_DIR" != "$STACK_ROOT/deploy" ]; then
        warn "this stack runs $DEPLOY_DIR, but CI's deploy syncs $STACK_ROOT/deploy: keep deploy/ inside the project root"
    fi
    if [ "$(id -u)" -ne 0 ]; then
        if [ "$(id -un)" != "$user" ]; then
            warn "the stack's files stay yours (not root, so nothing is handed over): CI deploys as '$user', and its bin/render and bin/release need to write .env, .stack/ and deploy/"
        fi
        return 0
    fi
    install -d -m 0700 -o "$user" -g "$user" "$data/snapshots" "$data/dozzle"
    # Written as root by server_dozzle_login and server_dozzle_alerts. bin/dozzle-user reads
    # users.yml to add a user. Dozzle, as root, still rewrites notifications.yml.
    for path in "$data/dozzle/users.yml" "$data/dozzle/notifications.yml"; do
        if [ -f "$path" ]; then chown "$user:$user" "$path"; fi
    done
    install -d -m 0755 -o "$user" -g "$user" "$stack/release"
    chown "$user:$user" "$STACK_ROOT" "$stack" "$ENV_FILE"
    for path in "$STACK_ROOT"/compose*.yaml "$stack/opensearch/hashes.env"; do
        if [ -e "$path" ]; then chown "$user:$user" "$path"; fi
    done
    for path in "$STACK_ROOT/deploy" "$stack/caddy" "$stack/varnish" "$stack/opensearch/security" "$stack/release"; do
        if [ -e "$path" ]; then chown -R "$user:$user" "$path"; fi
    done
    info "handed to '$user' for CI's deploy: the project root, .env, the compose files, deploy/, .stack/ except OpenSearch's certificates, $data/snapshots, and $data/dozzle with its users.yml"
}
