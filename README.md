# VPS Setup Scripts (Dokploy edition)

Two scripts to harden a freshly Dokploy-installed Hetzner VPS:

1. `setup_dokploy_host.sh` — runs as **root** after Dokploy is installed. Creates a non-root user with sudo + docker group, hardens SSH, installs UFW + Fail2Ban, turns on automatic updates, copies this repo into the new user's home.
2. `setup_git.sh` — optional, runs as the **non-root user**. Configures Git identity and a GitHub SSH key for occasional manual git work on the server.

## Prerequisites

- A Hetzner Cloud VPS provisioned with your root SSH key (via Hetzner UI).
- Dokploy installed on that VPS (via Dokploy's UI/installer, run as root).
- Ubuntu LTS or recent Debian.

## Usage

### Phase 1: as `root`

After Dokploy install, SSH in as root, clone this repo, and run the host setup:

```bash
git clone https://github.com/vossiman/vps_setup.git
cd vps_setup
bash setup_dokploy_host.sh
```

You will be prompted for:
- a username (default `vossi`)
- a password for that user (used for `sudo`, not for SSH login)
- your SSH public key (paste the contents of your `.pub` file)
- a daily maintenance time (default `05:30`, in the server's own time zone)

The script then:
- creates the user, adds it to `sudo` and `docker` groups
- writes `/home/<user>/.ssh/authorized_keys`
- backs up and rewrites `/etc/ssh/sshd_config` (PasswordAuth off, PermitRootLogin prohibit-password, etc.)
- strips conflicting directives from `/etc/ssh/sshd_config.d/*.conf`
- installs and enables Fail2Ban with a standard sshd jail
- installs UFW, opens 22/tcp + 80/tcp + 443/tcp + 443/udp, and enables it
- turns on automatic updates with an automatic reboot (see below)
- copies this repo into the new user's home

**Test the new SSH login in a second terminal before closing the original session.** The script prints rollback instructions at the end in case anything goes wrong.

### Phase 2: as the new user (optional)

Only run this if you want to use git on the server (cloning a utility repo, inspecting compose files, etc.):

```bash
ssh <user>@<server-ip>
cd ~/vps_setup
bash setup_git.sh
```

Sets your global git identity and generates an ed25519 SSH key for GitHub.

## Automatic updates

Once a day, at the maintenance time you picked, the box installs pending security updates and Docker Engine updates. If one of them needs a reboot, it reboots right after. Nothing is installed or rebooted outside that slot.

Pick a time when the host's own jobs are idle:

- A Docker Engine update restarts the Docker daemon, and with it every container on the box, for about a minute.
- A reboot does the same.
- The time is in the server's own time zone. The prompt shows the server clock, so you can check it.
- If the box is switched off at its slot, the run waits for the next day. It does not catch up at boot.

To turn this on for a box that is already set up, or to change its slot, run only this phase:

```bash
sudo bash setup_dokploy_host.sh --auto-updates-only
```

Check it afterwards:

```bash
systemctl list-timers apt-daily-upgrade.timer     # next run
cat /var/log/unattended-upgrades/unattended-upgrades.log
```

To turn it off again, delete `/etc/apt/apt.conf.d/52vps-setup-auto-updates` and `/etc/systemd/system/apt-daily-upgrade.timer.d/vps-setup.conf`, then run `systemctl daemon-reload && systemctl restart apt-daily-upgrade.timer`.

Not covered: the Dokploy panel itself (update it in the panel under Settings), the Traefik proxy of each server (also in the panel), and the app containers, which only change when they are redeployed.

## Re-running

`setup_dokploy_host.sh` is safe to re-run after a Dokploy upgrade that flipped a hardened setting back; it re-asserts the desired state and timestamped backups preserve prior runs.

Caveat: the SSH-key prompt always runs and overwrites `~user/.ssh/authorized_keys` with the freshly pasted key. If you don't want to replace the key, hit Ctrl-C at the SSH-key prompt — earlier phases will already have completed.

## What's intentionally NOT here

- Docker installation — Dokploy handles it.
- Homebrew / lazydocker / python3.12-venv — installed ad-hoc when actually needed.
- The `chaifeng/ufw-docker` "Docker bypasses UFW" fix — incompatibilities with Docker Swarm and Dokploy's overlay network; not needed when apps stay behind Traefik on 80/443.
- Custom SSH ports, aggressive Fail2Ban modes — security through obscurity / operator-lockout footguns.

See `docs/superpowers/specs/2026-04-29-dokploy-adaption-design.md` for the full design rationale.
