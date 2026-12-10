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
- a reboot time for updates that need one (default `05:30`, in the server's own time zone)

The script then:
- creates the user, adds it to `sudo` and `docker` groups
- writes `/home/<user>/.ssh/authorized_keys`
- backs up and rewrites `/etc/ssh/sshd_config` (PasswordAuth off, PermitRootLogin prohibit-password, etc.)
- strips conflicting directives from `/etc/ssh/sshd_config.d/*.conf`
- installs and enables Fail2Ban with a standard sshd jail
- installs UFW, opens 22/tcp + 80/tcp + 443/tcp + 443/udp, and enables it
- turns on automatic security updates with an automatic reboot (see below)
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

The box installs updates every day, on the distro's own schedule and from the sources the distro allows for unattended installs. On Ubuntu that means security updates, at about 06:00 server time; on Debian it also covers point-release updates. When the system has a reboot pending, it reboots at the time you picked.

Pick the reboot time for when the host's own jobs are idle. A reboot stops every container until the box is back up.

- The time is in the server's own time zone. The prompt shows the server clock, so you can check it.
- The reboot comes at the next occurrence of that time. With a reboot time of 05:30, an update installed at 06:30 leads to a reboot the next morning.
- The trigger is the system's reboot marker (`/run/reboot-required`), which the daily update run checks. A kernel update you install by hand therefore leads to a reboot too if it leaves the marker in place, at the reboot time that follows the next daily run.
- On the two days a year when the clocks change, a host that is not on UTC can reboot an hour off.
- Installing the updates does not restart Docker: Ubuntu's `needrestart` leaves it alone. Other services can be restarted after a library update, containerd among them.

To turn this on for a box that is already set up, or to change its reboot time, run only this phase. Update the checkout first: the copy an earlier setup left on the box does not know the option and would run the whole setup.

As the non-root user that the first setup created (the repo copy lives in that user's home):

```bash
cd ~/vps_setup && git pull && sudo bash setup_dokploy_host.sh --auto-updates-only
```

As root there is no `~/vps_setup`. Use a fresh clone:

```bash
git clone https://github.com/vossiman/vps_setup.git /root/vps_setup && cd /root/vps_setup && bash setup_dokploy_host.sh --auto-updates-only
```

Check it afterwards:

```bash
apt-config dump | grep -E 'Automatic-Reboot|Periodic::Unattended'
sudo cat /var/log/unattended-upgrades/unattended-upgrades.log   # exists after the first run
```

Things to know:

- **Docker Engine is not updated automatically.** `docker-ce` comes from Docker's own repository, which the stock configuration does not list as an update source. The script also puts `docker-ce` and Ubuntu's own `docker.io` on the update blacklist, because Ubuntu's security updates carry new major versions of `docker.io`. A new major version can break the proxy: Docker 29 rejects the API version that Traefik 3.1 uses, and the sites behind it go offline while the container keeps running. Dokploy's own installer pins Docker for the same reason. Update Docker by hand, together with Dokploy and Traefik.
- **Containers after a reboot.** Docker tries each container on the swarm network `dokploy-network` once when it starts, can do that before the network exists, and then does not try again ([moby#32607](https://github.com/moby/moby/issues/32607)). When that hits `dokploy-traefik`, every site on the box goes offline; when it hits an app, that app stays down. Dokploy repairs only Traefik and only on the panel host ([Dokploy docs](https://docs.dokploy.com/docs/core/troubleshooting/instance#traefik-is-not-running-after-a-reboot)). The script installs `vps-setup-overlay-recover.service`, which runs on every Docker start. It starts `dokploy-traefik` whenever it is stopped, and any other container on `dokploy-network` with a restart policy that Docker could not start because a network was missing. The helper leaves a container stopped with `docker stop` alone, since that leaves no such error; Docker itself still restarts a stopped `--restart always` container when the daemon starts. It replaces the older `vps-setup-traefik-recover.service`, which the script removes. Read what it did with `journalctl -u vps-setup-overlay-recover`. A Docker upgrade does not fix this: Dokploy reproduced it on Docker 29.9.3.
- **Also not covered:** the Dokploy panel itself (update it in the panel under Settings), the Traefik version of each server (also in the panel), and the app containers, which only change when they are redeployed.

To take this script's settings away again, delete `/etc/apt/apt.conf.d/52vps-setup-auto-updates`. What remains is whatever the other files in that directory say; on a stock Ubuntu that is daily security updates without a reboot. To be sure reboots are off, check that `apt-config dump | grep Automatic-Reboot` shows nothing or `"false"`. A reboot that is already queued keeps its time; `shutdown -c` cancels it. To stop automatic installs altogether, delete that file and also set `APT::Periodic::Unattended-Upgrade "0";` in `/etc/apt/apt.conf.d/20auto-upgrades`. Then check that `apt-config dump | grep Periodic::Unattended-Upgrade` reports `"0"`: a later file in that directory can still switch it on.

## Re-running

`setup_dokploy_host.sh` is safe to re-run after a Dokploy upgrade that flipped a hardened setting back; it re-asserts the desired state and timestamped backups preserve prior runs.

Caveat: the SSH-key prompt always runs and overwrites `~user/.ssh/authorized_keys` with the freshly pasted key. If you don't want to replace the key, hit Ctrl-C at the SSH-key prompt — earlier phases will already have completed.

## What's intentionally NOT here

- Docker installation — Dokploy handles it.
- Homebrew / lazydocker / python3.12-venv — installed ad-hoc when actually needed.
- The `chaifeng/ufw-docker` "Docker bypasses UFW" fix — incompatibilities with Docker Swarm and Dokploy's overlay network; not needed when apps stay behind Traefik on 80/443.
- Custom SSH ports, aggressive Fail2Ban modes — security through obscurity / operator-lockout footguns.

See `docs/superpowers/specs/2026-04-29-dokploy-adaption-design.md` for the full design rationale.
