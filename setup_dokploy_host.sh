#!/bin/bash

# setup_dokploy_host.sh
# Post-Dokploy host hardening: creates a non-root sudo+docker user,
# hardens SSH, installs and enables UFW + Fail2Ban, turns on automatic updates.
# Run as root after Dokploy has been installed.
# --auto-updates-only runs just the automatic-updates phase on an existing box.

set -e

# Color codes
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

print_error()   { echo -e "${RED}[ERROR]${NC} $1" >&2; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
print_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
print_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
print_step()    { echo -e "${CYAN}[STEP]${NC} $1"; }

handle_error() {
    print_error "$1"
    print_error "Setup failed. Exiting..."
    exit 1
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

preflight() {
    print_step "Preflight checks..."

    if [[ $EUID -ne 0 ]]; then
        handle_error "This script must be run as root (use sudo)"
    fi
    print_success "Running as root"

    if [[ ! -f /etc/os-release ]]; then
        handle_error "/etc/os-release not found — cannot detect OS"
    fi
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-}" in
        ubuntu|debian)
            print_success "Detected supported OS: ${PRETTY_NAME:-$ID}"
            ;;
        *)
            handle_error "Unsupported OS: ${PRETTY_NAME:-$ID}. This script targets Ubuntu/Debian."
            ;;
    esac

    if [[ -d /etc/dokploy ]] && command_exists docker; then
        print_success "Dokploy environment detected (/etc/dokploy + docker)"
    else
        print_warning "Dokploy not detected (/etc/dokploy missing or 'docker' not on PATH)"
        print_warning "This script is intended to run AFTER Dokploy installation."
        print_warning "It will continue, but Dokploy-specific verifications will not run."
    fi
}

phase_user() {
    print_step "Phase 1: User account"

    local username
    while true; do
        read -r -p "Enter username to create/configure [vossi]: " username
        username="${username:-vossi}"
        if [[ "$username" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
            break
        fi
        print_warning "Invalid username. Use lowercase letters, numbers, underscores, or hyphens."
    done
    print_info "Using username: $username"

    if id "$username" &>/dev/null; then
        print_success "User '$username' already exists"
        SETUP_USER_PREEXISTED=true
    else
        SETUP_USER_PREEXISTED=false
        if adduser --disabled-password --gecos "" "$username"; then
            print_success "User '$username' created"
        else
            handle_error "Failed to create user '$username'"
        fi

        echo
        print_info "Set a password for '$username' (used for sudo, not SSH login):"
        if passwd "$username"; then
            print_success "Password set for '$username'"
        else
            print_warning "Failed to set password — you can set it later with: passwd $username"
        fi
    fi

    if usermod -aG sudo "$username"; then
        print_success "Added '$username' to sudo group"
    else
        handle_error "Failed to add '$username' to sudo group"
    fi

    if usermod -aG docker "$username"; then
        print_success "Added '$username' to docker group"
    else
        handle_error "Failed to add '$username' to docker group (is the docker group present? Dokploy installs Docker which creates it)"
    fi

    # Dokploy was installed as root; its server-health check inspects whether
    # the install user (root) is in the docker group. Adding root to docker
    # is a no-op for capabilities (root already has all privileges) but
    # silences Dokploy's check.
    if usermod -aG docker root; then
        print_success "Added 'root' to docker group (satisfies Dokploy's check)"
    else
        print_warning "Could not add 'root' to docker group — Dokploy may continue to flag it"
    fi

    if ! groups "$username" | grep -qw sudo; then
        handle_error "Verification failed: '$username' is not in sudo group"
    fi
    if ! getent group docker | grep -qw "$username"; then
        handle_error "Verification failed: '$username' is not in docker group"
    fi
    print_success "Verified: '$username' is in both sudo and docker groups"

    # Export for use by later phases
    SETUP_USERNAME="$username"
}

validate_ssh_key() {
    local key="$1"
    if [[ ! "$key" =~ ^(ssh-(rsa|dss|ed25519|ecdsa)|sk-(ssh-ed25519|ecdsa-sha2-nistp256))(@openssh\.com)? ]]; then
        return 1
    fi
    local parts_count
    parts_count=$(echo "$key" | wc -w)
    if [[ $parts_count -lt 2 ]]; then
        return 1
    fi
    return 0
}

phase_ssh_key() {
    print_step "Phase 2: SSH public key for '$SETUP_USERNAME'"

    if [[ "$SETUP_USER_PREEXISTED" == true ]]; then
        print_info "User '$SETUP_USERNAME' pre-existed — assuming SSH key is already configured."
        print_info "Skipping SSH key install. To force re-install, remove the user (or"
        print_info "  ~/.ssh/authorized_keys) and re-run this script."
        SETUP_SSH_KEY_INSTALLED=false
        return 0
    fi
    SETUP_SSH_KEY_INSTALLED=true

    local home_dir="/home/$SETUP_USERNAME"
    local ssh_dir="$home_dir/.ssh"
    local auth_keys="$ssh_dir/authorized_keys"
    local ssh_key=""

    echo
    echo "═══════════════════════════════════════════════════════════════════════════════"
    print_info "PURPOSE: Enable passwordless SSH login for '$SETUP_USERNAME'"
    print_info "KEY TYPE: Paste your SSH PUBLIC KEY (the .pub file, NOT the private key)"
    echo "═══════════════════════════════════════════════════════════════════════════════"
    echo
    print_step "👉 PASTE YOUR SSH PUBLIC KEY NOW (then press Enter):"
    echo
    printf "> "
    read -r ssh_key

    if [[ -z "$ssh_key" ]]; then
        handle_error "No SSH key provided"
    fi
    if ! validate_ssh_key "$ssh_key"; then
        handle_error "Invalid SSH key format. Expected one of: ssh-rsa, ssh-ed25519, ssh-ecdsa, ssh-dss, sk-ssh-ed25519@openssh.com, sk-ecdsa-sha2-nistp256@openssh.com"
    fi
    print_success "SSH key format looks valid"

    sudo -u "$SETUP_USERNAME" mkdir -p "$ssh_dir"     || handle_error "Failed to create $ssh_dir"
    sudo -u "$SETUP_USERNAME" chmod 700 "$ssh_dir"    || handle_error "Failed to chmod 700 $ssh_dir"
    sudo -u "$SETUP_USERNAME" touch "$auth_keys"      || handle_error "Failed to create $auth_keys"
    sudo -u "$SETUP_USERNAME" chmod 600 "$auth_keys"  || handle_error "Failed to chmod 600 $auth_keys"

    if echo "$ssh_key" | sudo -u "$SETUP_USERNAME" tee "$auth_keys" > /dev/null; then
        print_success "Wrote authorized_keys for '$SETUP_USERNAME'"
    else
        handle_error "Failed to write authorized_keys"
    fi

    if ! sudo -u "$SETUP_USERNAME" grep -q '^ssh-' "$auth_keys"; then
        handle_error "Verification failed: no SSH key in $auth_keys"
    fi
    print_success "Verified: SSH key written"
}

backup_ssh_config() {
    local config_file="/etc/ssh/sshd_config"
    local backup_file
    backup_file="/etc/ssh/sshd_config.backup.$(date +%Y%m%d_%H%M%S)"

    if cp "$config_file" "$backup_file"; then
        print_success "Backed up sshd_config to: $backup_file"
        SSHD_BACKUP_FILE="$backup_file"
    else
        handle_error "Failed to back up sshd_config"
    fi
}

handle_sshd_config_d() {
    local config_dir="/etc/ssh/sshd_config.d"
    local backup_dir
    backup_dir="/etc/ssh/sshd_config.d.backup.$(date +%Y%m%d_%H%M%S)"

    if [[ ! -d "$config_dir" ]]; then
        print_info "No sshd_config.d directory found, skipping"
        return 0
    fi

    print_step "Scrubbing conflicting settings from sshd_config.d/*.conf..."

    if cp -r "$config_dir" "$backup_dir" 2>/dev/null; then
        print_success "Backed up $config_dir to: $backup_dir"
    fi

    local conflicting_settings=(
        "PasswordAuthentication"
        "PubkeyAuthentication"
        "PermitRootLogin"
        "ChallengeResponseAuthentication"
        "KbdInteractiveAuthentication"
        "UsePAM"
        "X11Forwarding"
        "PrintMotd"
        "AcceptEnv"
        "Subsystem"
    )

    local fixed_count=0
    while IFS= read -r -d '' file; do
        [[ -f "$file" ]] || continue
        local filename
        filename=$(basename "$file")
        local has_conflicts=false
        for setting in "${conflicting_settings[@]}"; do
            if grep -qE "^[[:space:]]*${setting}([[:space:]]|$)" "$file" 2>/dev/null; then
                if [[ "$has_conflicts" == false ]]; then
                    print_warning "Stripping conflicting settings from $filename"
                    has_conflicts=true
                    fixed_count=$((fixed_count + 1))
                fi
                sed -i -E "/^[[:space:]]*${setting}([[:space:]]|$)/d" "$file"
            fi
        done
    done < <(find "$config_dir" -type f -name "*.conf" -print0 2>/dev/null)

    if [[ $fixed_count -gt 0 ]]; then
        print_success "Scrubbed $fixed_count file(s) in sshd_config.d"
    else
        print_info "No conflicting settings in sshd_config.d"
    fi
}

set_ssh_config() {
    local setting="$1"
    local value="$2"
    local config_file="/etc/ssh/sshd_config"
    sed -i -E "/^#*[[:space:]]*${setting}([[:space:]]|$)/d" "$config_file"
    echo "$setting $value" >> "$config_file"
}

phase_ssh_harden() {
    print_step "Phase 3: Hardening SSH"

    backup_ssh_config
    handle_sshd_config_d

    print_step "Writing hardened sshd_config..."
    set_ssh_config "PasswordAuthentication"          "no"
    set_ssh_config "PubkeyAuthentication"            "yes"
    set_ssh_config "PermitRootLogin"                 "prohibit-password"
    set_ssh_config "ChallengeResponseAuthentication" "no"
    set_ssh_config "KbdInteractiveAuthentication"    "no"
    set_ssh_config "UsePAM"                          "yes"
    set_ssh_config "X11Forwarding"                   "no"
    set_ssh_config "PrintMotd"                       "no"
    set_ssh_config "AcceptEnv"                       "LANG LC_*"
    set_ssh_config "Subsystem"                       "sftp /usr/lib/openssh/sftp-server"
    print_success "Wrote hardened sshd_config"

    print_step "Validating sshd_config syntax..."
    if sshd -t; then
        print_success "sshd config syntax valid"
    else
        handle_error "sshd -t failed — config invalid. NOT restarting sshd. Restore from $SSHD_BACKUP_FILE"
    fi

    print_step "Restarting ssh service..."
    if systemctl restart ssh; then
        print_success "ssh service restarted"
    else
        handle_error "Failed to restart ssh — restore from $SSHD_BACKUP_FILE"
    fi
    sleep 2
    if systemctl is-active --quiet ssh; then
        print_success "ssh service is running"
    else
        handle_error "ssh service is not running — restore from $SSHD_BACKUP_FILE"
    fi
}

phase_fail2ban() {
    print_step "Phase 4: Fail2Ban"

    if ! command_exists fail2ban-client; then
        print_step "Installing fail2ban..."
        export DEBIAN_FRONTEND=noninteractive
        if ! apt-get update >/dev/null; then
            handle_error "apt-get update failed (see stderr for details)"
        fi
        if ! apt-get install -y fail2ban >/dev/null; then
            handle_error "Failed to install fail2ban (see stderr for details)"
        fi
        print_success "fail2ban installed"
    else
        print_success "fail2ban already installed"
    fi

    # Dokploy's server audit reads /etc/fail2ban/jail.local specifically
    # (see Dokploy: packages/server/src/setup/server-audit.ts validateFail2ban).
    # If we wrote to jail.d/sshd.local instead, fail2ban itself would honor
    # it but Dokploy's UI would still report SSH Protection as disabled.
    # backend=systemd reads from journald (Ubuntu 24.04+ stopped writing
    # /var/log/auth.log by default).
    local jail_file="/etc/fail2ban/jail.local"
    print_step "Writing $jail_file..."
    cat > "$jail_file" <<'EOF'
[sshd]
enabled = true
port = ssh
backend = systemd
maxretry = 5
findtime = 10m
bantime = 10m
EOF
    print_success "Wrote sshd jail config"

    # Remove the legacy jail.d/sshd.local from prior runs of this script.
    # Both files defining [sshd] would work for fail2ban (no conflict), but
    # a single source of truth is cleaner.
    if [[ -f /etc/fail2ban/jail.d/sshd.local ]]; then
        rm -f /etc/fail2ban/jail.d/sshd.local
        print_info "Removed legacy /etc/fail2ban/jail.d/sshd.local"
    fi

    if systemctl enable --now fail2ban >/dev/null 2>&1; then
        print_success "fail2ban enabled and started"
    else
        handle_error "Failed to enable/start fail2ban"
    fi

    sleep 1
    if systemctl is-active --quiet fail2ban; then
        print_success "fail2ban service is active"
    else
        handle_error "fail2ban service did not start cleanly — check 'journalctl -u fail2ban'"
    fi
}

phase_ufw() {
    print_step "Phase 5: UFW firewall"

    if ! command_exists ufw; then
        print_step "Installing ufw..."
        export DEBIAN_FRONTEND=noninteractive
        if ! apt-get update >/dev/null; then
            handle_error "apt-get update failed (see stderr for details)"
        fi
        if ! apt-get install -y ufw >/dev/null; then
            handle_error "Failed to install ufw (see stderr for details)"
        fi
        print_success "ufw installed"
    else
        print_success "ufw already installed"
    fi

    print_step "Setting default policies..."
    ufw default deny incoming  >/dev/null || handle_error "Failed: ufw default deny incoming"
    ufw default allow outgoing >/dev/null || handle_error "Failed: ufw default allow outgoing"
    print_success "Defaults: deny incoming, allow outgoing"

    print_step "Adding allow rules (SSH first, before enabling)..."
    ufw allow 22/tcp  comment 'SSH'                       >/dev/null || handle_error "Failed: allow 22/tcp"
    ufw allow 80/tcp  comment 'HTTP / Traefik'            >/dev/null || handle_error "Failed: allow 80/tcp"
    ufw allow 443/tcp comment 'HTTPS / Traefik'           >/dev/null || handle_error "Failed: allow 443/tcp"
    ufw allow 443/udp comment 'HTTP/3 (QUIC) / Traefik'   >/dev/null || handle_error "Failed: allow 443/udp"
    print_success "Rules added: 22/tcp, 80/tcp, 443/tcp, 443/udp"

    print_step "Enabling ufw..."
    if ufw --force enable >/dev/null; then
        print_success "ufw enabled"
    else
        handle_error "Failed to enable ufw"
    fi

    if systemctl is-active --quiet ufw; then
        print_success "ufw service is active"
    else
        print_warning "ufw service not reported active by systemctl — verify with 'ufw status'"
    fi

    print_info "Current ufw status:"
    ufw status verbose
}

# Prints what is wrong with the update policy that apt config file $1 leads
# to, for reboot time $2, or prints nothing. Scalars are read the way apt
# reads them (key names are case-insensitive), not matched as text.
apt_policy_problem() {
    local p_enable=1 p_lists="" p_unattended="" p_reboot="" p_time=""
    eval "$(APT_CONFIG="$1" apt-config shell \
        p_enable APT::Periodic::Enable \
        p_lists APT::Periodic::Update-Package-Lists \
        p_unattended APT::Periodic::Unattended-Upgrade \
        p_reboot Unattended-Upgrade::Automatic-Reboot \
        p_time Unattended-Upgrade::Automatic-Reboot-Time)"
    if [[ "$p_enable" =~ ^0+$ ]]; then
        echo 'APT::Periodic::Enable is "0" in /etc/apt/apt.conf.d, so no automatic update would run.'
        return 0
    fi
    if [[ "$p_lists" != 1 || "$p_unattended" != 1 || "$p_reboot" != true || "$p_time" != "$2" ]]; then
        echo "Another file in /etc/apt/apt.conf.d overrides the update policy (package lists '$p_lists', unattended upgrade '$p_unattended', automatic reboot '$p_reboot' at '$p_time')."
        return 0
    fi
    local blacklist
    blacklist=$(APT_CONFIG="$1" apt-config dump | grep -i '^Unattended-Upgrade::Package-Blacklist::' || true)
    if ! grep -qF '"docker.io"' <<<"$blacklist" || ! grep -qF '"docker-ce"' <<<"$blacklist"; then
        echo "The Docker entries of the update blacklist are not in effect."
    fi
    return 0
}

phase_auto_updates() {
    print_step "Phase 6: Automatic updates"

    # Security updates install on the distro's own daily schedule. They never
    # restart Docker (needrestart skips it), so the reboot is what stops the
    # containers and only the reboot gets a per-host time.
    print_info "Server clock now: $(date '+%H:%M %Z')"
    local reboot_time
    while true; do
        read -r -p "Reboot time when an update needs one, HH:MM in server time [05:30]: " reboot_time
        reboot_time="${reboot_time:-05:30}"
        if [[ "$reboot_time" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
            break
        fi
        print_error "Use 24-hour HH:MM, for example 05:30"
    done
    SETUP_REBOOT_TIME="$reboot_time"

    if ! command_exists unattended-upgrade; then
        print_step "Installing unattended-upgrades..."
        export DEBIAN_FRONTEND=noninteractive
        if ! apt-get update >/dev/null; then
            handle_error "apt-get update failed (see stderr for details)"
        fi
        if ! apt-get install -y unattended-upgrades >/dev/null; then
            handle_error "Failed to install unattended-upgrades (see stderr for details)"
        fi
        print_success "unattended-upgrades installed"
    else
        print_success "unattended-upgrades already installed"
    fi

    # Goes in before the reboot policy below: unattended reboots are only safe
    # with it. When Docker starts, it tries each container on the swarm
    # network dokploy-network once, can do that before the network exists,
    # and does not try again (moby#32607). That left umami down after two
    # reboots of infrabox, and it leaves every site on a box offline when it
    # hits dokploy-traefik. Dokploy heals Traefik itself on the panel host
    # only (Dokploy docs: "Traefik is not running after a reboot").
    cat > /usr/local/sbin/vps-setup-overlay-recover <<'EOF'
#!/bin/sh
# Written by vps_setup (setup_dokploy_host.sh).
# The local daemon, whatever Docker context root has selected.
export DOCKER_HOST=unix:///var/run/docker.sock
net=dokploy-network
traefik=dokploy-traefik

# Starts dokploy-traefik when it exists and is stopped, whether or not the
# overlay is up: it may be startable on its other networks.
traefik_up() {
    found=$(docker ps -aq --filter "name=^${traefik}\$") || return 1
    [ -z "$found" ] && return 0
    running=$(docker inspect -f '{{.State.Running}}' "$traefik") || return 1
    [ "$running" = true ] && return 0
    docker start "$traefik" >/dev/null 2>&1 || return 1
    echo "started $traefik"
}

# Prints the containers on dokploy-network that have a restart policy and
# that Docker could not start because a network was missing. One stopped by
# hand has no such error. Fails when the scan could not be completed.
stalled() {
    ids=$(docker ps -aq --filter status=exited --filter status=created) || return 1
    for id in $ids; do
        info=$(docker inspect -f '{{.Name}}|{{.HostConfig.RestartPolicy.Name}}|{{.HostConfig.NetworkMode}} {{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}|{{.State.Error}}' "$id") || return 1
        name=${info%%|*}
        rest=${info#*|}
        policy=${rest%%|*}
        rest=${rest#*|}
        nets=${rest%%|*}
        err=${rest#*|}
        [ "$name" = "/$traefik" ] && continue
        case "$policy" in always|unless-stopped|on-failure) ;; *) continue ;; esac
        case " $nets " in *" $net "*) ;; *) continue ;; esac
        case "$err" in *network*"not found"*) echo "$id" ;; esac
    done
}

# Docker may still be making its own attempts, so the run ends only after
# three complete scans in a row found nothing to start.
tries=0
clean=0
while [ "$tries" -lt 30 ]; do
    tries=$((tries + 1))
    ok=true
    traefik_up || ok=false
    if docker network inspect "$net" >/dev/null 2>&1 && ids=$(stalled); then
        for id in $ids; do
            ok=false
            if docker start "$id" >/dev/null 2>&1; then
                echo "started $(docker inspect -f '{{.Name}}' "$id" 2>/dev/null)"
            fi
        done
    else
        ok=false
    fi
    if $ok; then
        clean=$((clean + 1))
        [ "$clean" -ge 3 ] && exit 0
    else
        clean=0
    fi
    sleep 10
done
echo "recovery not complete after 5 minutes; still stopped: $(stalled | tr '\n' ' ')" >&2
exit 1
EOF
    chmod 755 /usr/local/sbin/vps-setup-overlay-recover \
        || handle_error "Failed to chmod vps-setup-overlay-recover"
    # WantedBy=docker.service: runs on every Docker start, at boot and after a
    # daemon restart alike.
    cat > /etc/systemd/system/vps-setup-overlay-recover.service <<'EOF'
[Unit]
Description=Start containers Docker left stopped because dokploy-network was not ready
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-setup-overlay-recover

[Install]
WantedBy=docker.service
EOF
    systemctl daemon-reload || handle_error "systemctl daemon-reload failed"
    systemctl enable vps-setup-overlay-recover.service >/dev/null 2>&1 \
        || handle_error "Failed to enable vps-setup-overlay-recover.service"
    # Its Traefik-only predecessor; the new unit covers Traefik too.
    if [ -e /etc/systemd/system/vps-setup-traefik-recover.service ]; then
        systemctl disable vps-setup-traefik-recover.service >/dev/null 2>&1 || true
        rm -f /etc/systemd/system/vps-setup-traefik-recover.service \
            /usr/local/sbin/vps-setup-traefik-recover
        systemctl daemon-reload || handle_error "systemctl daemon-reload failed"
    fi
    print_success "Overlay recovery runs on every Docker start"

    systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 \
        || handle_error "Failed to enable the apt timers"

    # The only apt file this script owns, published last. It sorts after the
    # distro's 20auto-upgrades and 50unattended-upgrades, so its values win,
    # and deleting it takes its settings away again.
    #
    # It is checked in a staged copy of apt.conf.d and only then moved into
    # place. A file sorting after ours can still override it, and half of the
    # policy in effect could mean a reboot at a time nobody chose.
    local apt_conf="/etc/apt/apt.conf.d/52vps-setup-auto-updates"
    local stage
    stage=$(mktemp -d /etc/apt/.vps-setup-stage.XXXXXX) \
        || handle_error "Failed to create a staging directory in /etc/apt"
    if ! cp -a /etc/apt/apt.conf.d "$stage/parts"; then
        rm -rf "$stage"
        handle_error "Failed to copy /etc/apt/apt.conf.d for the policy check"
    fi
    cat > "$stage/parts/${apt_conf##*/}" <<EOF
// Written by vps_setup (setup_dokploy_host.sh). Re-run the script to change it.
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "$reboot_time";
// Docker Engine is updated by hand. Ubuntu's own docker.io package would
// otherwise follow the security pocket to a new major version.
Unattended-Upgrade::Package-Blacklist {
        "docker.io";
        "docker-ce";
};
EOF
    printf 'Dir::Etc::Parts "%s";\n' "$stage/parts" > "$stage/apt.conf"

    local problem
    problem=$(apt_policy_problem "$stage/apt.conf" "$reboot_time")
    if [[ -n "$problem" ]]; then
        rm -rf "$stage"
        handle_error "$problem The update policy was not changed."
    fi
    if ! mv -f "$stage/parts/${apt_conf##*/}" "$apt_conf"; then
        rm -rf "$stage"
        handle_error "Failed to write $apt_conf"
    fi
    rm -rf "$stage"
    print_success "Security updates daily, reboot at $reboot_time when one is pending"

    if [[ -e /run/systemd/shutdown/scheduled ]]; then
        print_warning "A shutdown or reboot is already queued (see /run/systemd/shutdown/scheduled). This run did not change it."
        print_warning "'shutdown -c' cancels it."
    fi
}

phase_deploy_repo() {
    print_step "Phase 7: Copy repo to /home/$SETUP_USERNAME/"

    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
    local repo_name
    repo_name="$(basename "$script_dir")"
    local target_repo_dir="/home/$SETUP_USERNAME/$repo_name"

    if [[ "$script_dir" == "$target_repo_dir" ]]; then
        print_info "Repository is already at $target_repo_dir, nothing to do"
        DEPLOYED_REPO_DIR="$target_repo_dir"
        return 0
    fi

    if [[ -e "$target_repo_dir" ]]; then
        print_warning "Target already exists: $target_repo_dir"
        print_warning "Skipping deploy. To re-deploy: rm -rf $target_repo_dir, then re-run."
        DEPLOYED_REPO_DIR="$target_repo_dir"
        return 0
    fi

    if cp -a "$script_dir" "/home/$SETUP_USERNAME/"; then
        print_success "Copied repo to $target_repo_dir"
    else
        handle_error "Failed to copy repo"
    fi

    if chown -R "$SETUP_USERNAME:$SETUP_USERNAME" "$target_repo_dir"; then
        print_success "chowned $target_repo_dir to $SETUP_USERNAME:$SETUP_USERNAME"
    else
        handle_error "Failed to chown $target_repo_dir"
    fi

    if chmod 700 "$target_repo_dir/setup_git.sh" 2>/dev/null; then
        print_success "setup_git.sh is executable"
    else
        print_warning "Could not chmod setup_git.sh (file may be missing)"
    fi

    DEPLOYED_REPO_DIR="$target_repo_dir"
}

phase_summary() {
    local server_ip
    server_ip=$(hostname -I | awk '{print $1}')

    echo
    echo "======================================================================"
    print_success "🎉 Dokploy host setup complete"
    echo "======================================================================"
    echo
    print_info "User"
    print_info "  • Username:      $SETUP_USERNAME"
    print_info "  • Groups:        sudo, docker"
    if [[ "$SETUP_SSH_KEY_INSTALLED" == true ]]; then
        print_info "  • SSH key:       installed in /home/$SETUP_USERNAME/.ssh/authorized_keys"
    else
        print_info "  • SSH key:       skipped (user pre-existed; assumed already configured)"
    fi
    echo
    print_info "SSH"
    print_info "  • PasswordAuthentication: disabled"
    print_info "  • PubkeyAuthentication:   enabled"
    print_info "  • PermitRootLogin:        prohibit-password (root key still works)"
    print_info "  • Backup of old config:   $SSHD_BACKUP_FILE"
    echo
    print_info "Firewall + Fail2Ban"
    print_info "  • UFW:        active (22/tcp, 80/tcp, 443/tcp, 443/udp)"
    print_info "  • Fail2Ban:   active (sshd jail, 5 fails / 10 min / 10 min ban)"
    echo
    print_info "Automatic updates"
    print_info "  • Updates:    security updates daily (Docker Engine is not updated)"
    print_info "  • Reboot:     $SETUP_REBOOT_TIME server time, only when one is pending"
    echo
    print_info "Connection details"
    print_info "  • SSH:        ssh $SETUP_USERNAME@$server_ip"
    if [[ -n "$DEPLOYED_REPO_DIR" ]]; then
        print_info "  • Optional:   bash $DEPLOYED_REPO_DIR/setup_git.sh   (run as $SETUP_USERNAME)"
    fi
    echo
    print_warning "🚨 Test the new login in a SECOND terminal before closing this one."
    echo
    print_info "If the new SSH login fails, restore the old sshd_config:"
    print_info "  cp $SSHD_BACKUP_FILE /etc/ssh/sshd_config && systemctl restart ssh"
    print_info "If you ever need to disable UFW from this session:  ufw disable"
    echo
}

main() {
    # Files written below must not inherit a loose umask from the root shell.
    umask 022

    local SETUP_USERNAME=""
    local SETUP_USER_PREEXISTED=false
    local SETUP_SSH_KEY_INSTALLED=false
    local SSHD_BACKUP_FILE=""
    local DEPLOYED_REPO_DIR=""
    local SETUP_REBOOT_TIME=""

    if [[ "${1:-}" == "--auto-updates-only" ]]; then
        preflight
        echo
        phase_auto_updates
        return 0
    elif [[ $# -gt 0 ]]; then
        handle_error "Unknown argument: $1 (the only option is --auto-updates-only)"
    fi

    echo
    print_info "🚀 Starting Dokploy host setup..."
    echo
    preflight
    echo
    phase_user
    echo
    phase_ssh_key
    echo
    phase_ssh_harden
    echo
    phase_fail2ban
    echo
    phase_ufw
    echo
    phase_auto_updates
    echo
    phase_deploy_repo
    echo
    phase_summary
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
