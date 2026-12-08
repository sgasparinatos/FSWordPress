# FSWordPress: plan for a hardened WordPress VM

Status: **scripts implemented (see README.md); not yet run on a real host.** Written 2026-12-08. Updated 2026-12-08 with all review fixes A1–E35 (see [REVIEW.md](REVIEW.md)).

## At a glance

**What you get:** one Debian VM per website, hardened to the CIS benchmark, running WordPress in read-only containers behind Cloudflare. Nothing in the VM is reachable from the internet or the LAN; visitors arrive through an outbound Cloudflare Tunnel, and the VM can't connect to the host or the LAN. Admin pages sit behind Cloudflare Access, every request passes a WAF, and the site can only call out to an allow-list of domains. Backups are pulled nightly by the host and copied off-site. Everything is driven by two files per site, kept in a private GitHub repository with the passwords encrypted.

**The commands, in order:**
1. **On your machine:** copy `services/minimal.conf` to `services/<name>.conf` and fill it in; run `fswp.sh --service <name> config init-secrets` (generates passwords); run `fswp.sh --service <name> cloudflare-checklist` and do its steps, pasting the tunnel token and Turnstile keys into the two files; `config check`; commit and push (§10).
2. **On the host:** `git pull`, then `fswp.sh --service <name> preflight` (checks the host, §4.6).
3. `fswp.sh --service <name> all` (host network, VM, CIS hardening, rootless Docker, image builds, stack).
4. `fswp.sh --service <name> verify` (§13).
5. Day-to-day work is `fswpctl` on the host (§9 "Ops"); credential changes go back to step 1.

**What you do by hand in Cloudflare and elsewhere** (D19): create the tunnel and its hostnames; the Access application for the admin pages (with the AJAX bypass); the Turnstile widget; the WAF and rate-limit rules; an external uptime monitor; the off-site storage bucket and its keys; your SMTP provider account.

New terms are explained in the glossary (§17).

## 1. Goal and what "done" means

One script, run on a Debian host, that:

1. Creates a QEMU/KVM virtual machine running Debian, hardened to the CIS benchmark.
2. Installs **rootless** Docker inside that VM.
3. Runs a Docker Compose stack with WordPress (PHP-FPM), nginx, MySQL, ModSecurity (OWASP CRS), a Cloudflare Tunnel, a background-task worker, and **optionally Redis**.
4. Uses read-only containers, keeps WordPress plugins (and the rest of `wp-content`) on the VM's own disk outside the containers, and still lets admins install plugins from the WordPress dashboard.
5. Sets up the host firewall so **the VM cannot open connections to the host (or the LAN), but the host can connect to the VM**.
6. Protects the site with **WAF layers beyond ModSecurity**: Cloudflare edge rules, bot protection, rate limits and login hardening (§7.5).
7. Is **tracked in git**: scripts, templates and every service's settings live in one repository, with credentials encrypted (§11).

Everything specific to the hosted service (its name, domain, site details, credentials, sizing, mail, analytics, Redis, backups) comes from **one settings file per service plus its encrypted credentials file** (§10). The script itself contains no site-specific values.

"Done" = every check in §13 (Verification) passes.

## 2. Assumptions (say if any are wrong)

| # | Assumption | Why it matters |
|---|---|---|
| A1 | ~~Plugins on the physical host via virtiofs~~ → **Decided: plugins live on the VM's own disk** (a dedicated `wp-content` volume). | No virtiofs and no host↔VM file sharing. The host gets the files through the nightly backup pull. |
| A2 | Host and VM both run **Debian 13 (trixie)**, the current stable release. | Package names, CIS benchmark version. |
| A3 | The tunnel is a **remotely-managed Cloudflare Tunnel** (created in the Zero Trust dashboard, run with a token). | No `config.yml` or credentials JSON is needed in the VM, only the token. |
| A4 | One WordPress site, low or moderate traffic. **Default** VM size: 2 vCPU, 4 GB RAM, 30 GB OS disk, 40 GB data disk. **All sizes are configurable** per service (§10.3). | Sizing and limits. |
| A5 | Host is x86_64 with KVM (VT-x/AMD-V) enabled. | Performance. Without KVM the VM runs under TCG emulation and is much slower. |
| A6 | Nothing on the stack is exposed by a listening port. All public traffic arrives through the Cloudflare Tunnel, which is outbound-only. | The VM needs no inbound ports apart from SSH from the host. |
| A7 | **Decided (D7): one service = one settings file + one credentials file = one VM.** In this plan `fswp` is the example service name; every name and path written as `fswp` actually comes from `SERVICE_NAME`. | A second service is a second config file with its own VM, subnet and tunnel. Nothing is shared between services. |

### Decisions confirmed (2026-12-08)
| # | Decision |
|---|---|
| D1 | Plugins and all of `wp-content` are stored on the **VM's own disk**, not the physical host. |
| D2 | `/wp-admin` and `/wp-login.php` go behind **Cloudflare Access** (Zero Trust). |
| D3 | **Plugin lock/unlock** mode is accepted: plugins and themes are read-only except during an unlock window. |
| D4 | WordPress **must send email** (SMTP is required, not optional). |
| D5 | Default VM size is right, and **CPU, RAM, disk and partition sizes must all be configurable** in the service config file. |
| D6 | The **email provider is a setting** (`SMTP_PROVIDER` preset or a custom host), not fixed in the script. |
| D7 | **One VM per service.** |
| D8 | **Google Analytics is optional**, switched on and configured per service. |
| D9 | Data stays on the **VM's own disk** (separate virtual data disk by default). |
| D10 | **WAF in layers**, not ModSecurity alone (§7.5). |
| D11 | **Credentials** (WordPress admin, database, Redis, SMTP, Cloudflare, backups, VM admin) are part of each service's configuration, kept in an **encrypted companion file** (§10.4). |
| D12 | **Redis is optional** in the compose stack, together with a background-task worker for scheduled/async jobs (§7.7, §7.8). |
| D13 | The project is **tracked in git** (§11). |
| D14 | Credentials live in a **separate encrypted file** per service, next to the settings file (§10.1). |
| D15 | The repository is hosted on **GitHub** (private) (§11.5). |
| D16 | **One admin** holds an age key. The **recovery key** is kept in that admin's password vault (§11.2). The host has its own separate age key so it can decrypt when deploying (REVIEW A3). |
| D17 | **Cloudflare Free plan** for now. Edge rules are sized for Free; upgrading later means changing `CF_PLAN` only. |
| D18 | Plugin vulnerability feed: **WPScan** (§7.11). |
| D19 | **Cloudflare is configured by hand** in the dashboard by the admin. The script does not hold a Cloudflare API token. It generates a checklist for each service and checks the result from outside (§7.5). |

## 3. Architecture

```
                         Internet
                            │
                   Cloudflare edge (DNS, WAF, Access, rate limits)
                            │  (outbound tunnel, started from inside)
┌───────────────────────── HOST (Debian 13) ─────────────────────────────┐
│ nftables: br-fswp → host  = DROP  (except replies to host-initiated)   │
│           br-fswp → LAN   = DROP                                       │
│           br-fswp → WAN   = ACCEPT + masquerade                        │
│           host → VM       = ACCEPT (SSH, backups pull)                 │
│                                                                        │
│ /srv/fswp/backups  ◄── pulled over SSH from VM (DB dump + wp-content)  │
│                                                                        │
│  ┌──────────────── VM "fswp" (Debian 13, CIS L1) ───────────────────┐  │
│  │ 10.66.0.10/24 on br-fswp (host side 10.66.0.1), static IP        │  │
│  │ nftables: in = SSH from 10.66.0.1 only; out = allow-list         │  │
│  │                                                                  │  │
│  │ user "wpsvc" ── rootless dockerd (systemd --user, linger)        │  │
│  │ /srv/fswp/wp-content (own volume: plugins, themes, uploads)      │  │
│  │                                                                  │  │
│  │  [cloudflared] ─net:edge─► [waf: nginx+ModSecurity+CRS]          │  │
│  │   │ net:tunnel → Cloudflare    │ net:web                         │  │
│  │                         [nginx: static + fastcgi]                │  │
│  │                              │ net:app                           │  │
│  │                         [wordpress: php-fpm] [cron]              │  │
│  │                              │ net:db / net:cache                │  │
│  │                         [mysql 8.4] [redis] (optional)           │  │
│  │  wordpress, cron ─net:proxy─► [egress-proxy] → domain allow-list │  │
│  │                            ─► [smtp-forward] → SMTP_HOST only    │  │
│  │  (all networks internal except net:tunnel and net:egress)        │  │
│  └──────────────────────────────────────────────────────────────────┘  │
└────────────────────────────────────────────────────────────────────────┘
```

Request path: visitor → Cloudflare → cloudflared → **waf** (ModSecurity inspects) → **nginx** (serves static files, passes PHP to FPM) → **wordpress** (PHP-FPM) → **mysql**.

Outbound path: only three containers can reach the internet. `cloudflared` (to Cloudflare), `egress-proxy` (HTTP/HTTPS to an allow-list of domains, §7.12) and `smtp-forward` (to `SMTP_HOST` only). WordPress, the cron worker and wp-cli sit on internal networks and go out only through those two.

ModSecurity runs as its own reverse-proxy container in front of a plain nginx. That keeps the WAF rules separate from the WordPress web-server config, and either can be updated without touching the other. (Alternative: one nginx+ModSecurity container. That is one container fewer but mixes the two concerns. Not recommended.)

## 4. Host setup (physical machine)

### 4.1 Packages
`qemu-system-x86`, `qemu-utils`, `libvirt-daemon-system`, `virtinst`, `ovmf`, `nftables`, `xorriso` (for the preseed ISO), `gpg` (to verify the installer image), `rsync`, `restic` (backups), `msmtp` (alerts), `sops` + `age` (credentials), `podman` + `trivy` (image builds and scans, §7.1).

### 4.2 Virtual network: isolated bridge, owned by our firewall
- libvirt network `fswp` with **`<forward mode='open'/>`**, so libvirt adds no firewall rules of its own and our nftables ruleset decides everything.
- Bridge `br-<SERVICE_NAME>` (`br-fswp`), host IP `10.66.0.1/24`. **No DHCP and no DNS** from libvirt (`<dns enable='no'/>`). The VM gets a static IP and uses public resolvers, so it never needs to talk to a service on the host.
- IPv6 disabled on the bridge (fewer rules to get right; can be added later).
- `net.ipv4.ip_forward=1` on the host (via `/etc/sysctl.d/`), needed so the VM can reach the internet through the host.

### 4.3 Host nftables (one shared table for all services, does not replace the existing ruleset)
```
table inet fswp {                                   # shared by every service on this host
  set vm_bridges  { type ifname; elements = { "br-fswp" } }            # one entry per service
  set vm_subnets  { type ipv4_addr; flags interval; elements = { 10.66.0.0/24 } }
  set private4    { type ipv4_addr; flags interval;
    elements = { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16,
                 100.64.0.0/10, 169.254.0.0/16, 127.0.0.0/8 } }
  set fwd_allow   { type ifname; elements = { } }  # from HOST_FORWARD_ALLOW_IFACES (hosts/<host>.conf)

  chain input {                                      # traffic addressed to the host itself
    type filter hook input priority -10; policy accept;   # host's own inbound policy stays with the host firewall
    iifname @vm_bridges ct state established,related accept      # replies to host→VM sessions
    iifname @vm_bridges limit rate 10/minute log prefix "fswp-vm2host "
    iifname @vm_bridges counter drop
  }
  chain forward {                                    # traffic routed through the host
    type filter hook forward priority -10; policy drop;
    ct state established,related accept
    iifname @vm_bridges ip daddr @private4 counter drop        # VM → host LAN, other VMs, other services
    iifname @vm_bridges oifname $WAN accept                    # VM → internet
    iifname @fwd_allow accept                                  # other forwarding users that must keep working
    oifname @fwd_allow accept
    limit rate 10/minute log prefix "fswp-fwd-drop "
  }
  chain postrouting {
    type nat hook postrouting priority srcnat;
    ip saddr @vm_subnets oifname $WAN masquerade
  }
}
```
- Because the host is the VM's gateway, "VM → internet" goes through **forward** and "VM → host" goes through **input**. That is what lets us allow one and block the other.
- Host → VM works without extra rules: the host's own traffic leaves through the output chain, and the VM's replies are matched as `established` in input.
- **The forward chain defaults to drop.** `net.ipv4.ip_forward=1` is a host-wide switch, so with `policy accept` anything else on the host that routes traffic would be waved through this table. With `policy drop`, only the VM flows above, replies, and the interfaces explicitly listed in `HOST_FORWARD_ALLOW_IFACES` are forwarded. IPv6 forwarding is covered too, because the table is `inet`.
- **One table for all services, not one per service.** In nftables a packet must be accepted by every base chain on the same hook, so two per-service tables that each default to drop would drop each other's traffic. Each service only adds its bridge to `vm_bridges` and its subnet to `vm_subnets`; removing a service removes those two entries.
- **Preflight lists everything else that forwards through the host** (other bridges such as `docker0` or libvirt's `virbr0`, VPN interfaces such as `wg0`) and stops until each one is either listed in `HOST_FORWARD_ALLOW_IFACES` or confirmed as not needed. It also detects **firewalld, ufw or a host Docker install** (Docker sets the iptables FORWARD policy to DROP), which can silently break VM internet access.
- The ruleset is loaded atomically (`nft -f`), checked first with `nft -c`, and the previous ruleset is kept so preflight can roll back if the host loses its own connectivity.

### 4.4 Host directories
```
/srv/fswp/
  vm/            fswp-os.qcow2, fswp-data.qcow2, preseed ISO
  backups/       restic repository (pulled from VM)
  secrets/       0700, root-only: only the restic password file for the backup timer
                 (all other credentials come from the encrypted file in the repo, §10.4)
```

### 4.5 VM definition (virt-install)
- UEFI with Secure Boot (OVMF + Debian shim), q35 machine type, `host-passthrough` CPU.
- vCPU, RAM and disk sizes come from the service config (`VM_VCPUS`, `VM_RAM_MB`, `VM_OS_DISK_GB`, `VM_DATA_DISK_GB`).
- Disks virtio, `cache=none`, `discard=unmap`. Disk 1 = OS (LVM, CIS partitions). Disk 2 = data (LVM: Docker/MySQL volume and `wp-content` volume). Keeping data on its own disk means the OS disk can be rebuilt without touching the site. Setting `VM_DATA_DISK_GB=0` puts the data volumes on the single OS disk instead.
- No host directories are shared into the VM.
- Headless: no graphics, no sound, no USB tablet, no `memballoon`. Serial console only.
- Optional: emulated TPM 2.0 (swtpm), for measured boot later.
- libvirt's AppArmor (sVirt) confinement stays on (Debian default).
- `virsh autostart fswp`, and libvirt-guests set to shut the VM down cleanly when the host shuts down.

### 4.6 Host hardening (the host is a trusted machine)
The host holds an age key that can decrypt every service's credentials (§11.2), the local backups, and the firewall that isolates the VMs. If the host is compromised, everything is. Preflight checks each item below and refuses to continue on the ones marked **required**.

| Area | Requirement | |
|---|---|---|
| Disk | **Full-disk encryption** (LUKS) on the host, at least on `/` and `/srv`. The age key file must sit on an encrypted filesystem. | required |
| Credentials key | `/root/.config/sops/age/keys.txt`, root-owned, mode 0400 (§11.2) | required |
| SSH | Keys only, no root login, `AllowUsers` limited to the admin account, reachable only from the admin's network | required |
| Updates | `unattended-upgrades` for security updates; reboots inside `MAINTENANCE_WINDOW` when the kernel changes | required |
| Firewall (inbound) | The host's own inbound policy is **default deny**, allowing only SSH from the admin's network. If the host has no firewall of its own, the script offers a minimal `inet host-fw` table that does exactly that. Our `fswp` table never opens anything inbound. | required |
| Services | Nothing else listens on the VM bridges; no other services on the host apart from what this project needs (libvirt, SSH). Preflight lists listening ports and warns about unexpected ones. | warning |
| libvirt | Only root manages VMs (`qemu:///system`); no users in the `libvirt` group. | warning |
| Audit | `auditd` on the host with rules for the age key file, `/srv/*/secrets`, the nftables ruleset and `sudo`. | warning |
| Baseline | `lynis audit system` on the host, report saved next to the VM's CIS report. Full CIS hardening of the host is recommended if it is a dedicated server, but not enforced, since the host may also be used for other things. | warning |

## 5. VM installation and CIS hardening

### 5.1 Install method: Debian netinst + preseed (unattended)
Cloud images ship with a single root partition, which fails the CIS "separate partition" checks. A **preseeded netinst install** creates the full layout in one unattended run:

Default sizes below; every size is set in the config (`VM_LV_SIZES`, `WPCONTENT_SIZE_GB`).

| Mount | Default size | Options (CIS) |
|---|---|---|
| /boot/efi | 512 MB | `umask=0077` |
| /boot | 1 GB | `nodev,nosuid,noexec` |
| / | 6 GB | |
| /var | 6 GB | `nodev,nosuid` |
| /var/tmp | 2 GB | `nodev,nosuid,noexec` |
| /var/log | 3 GB | `nodev,nosuid,noexec` |
| /var/log/audit | 2 GB | `nodev,nosuid,noexec` |
| /home | 2 GB | `nodev,nosuid` |
| /tmp | tmpfs 1 GB | `nodev,nosuid,noexec` |
| /dev/shm | tmpfs | `nodev,nosuid,noexec` |
| swap | 2 GB | |
| **/srv/fswp** (disk 2, LV `data`) | rest of disk 2 | `nodev,nosuid` (Docker data and MySQL. **Not** `noexec`, because container binaries run from here) |
| **/srv/fswp/wp-content** (disk 2, LV `wpcontent`) | 10 GB | `nodev,nosuid,noexec` (PHP reads plugin files, it does not execute them as binaries). Its own volume so uploads can't fill up the database's disk space. |

Each logical volume leaves free space in the volume group, so any of them can be grown later with `lvextend` without downtime.

The preseed's `late_command` writes the static network config, the admin user's SSH public key, and disables password login. The installer ISO is checked against Debian's signed `SHA512SUMS` before use.

### 5.2 Users
- `fsadmin`: SSH key only, sudo **with password** (CIS), used by the admin from the host to manage the VM.
- `fsops`: for **unattended** jobs from host timers (nightly backup, inventory for WPScan). No password, no shell. Its SSH key in `authorized_keys` is restricted: `restrict,from="<VM_HOST_IP>",command="/usr/local/sbin/fswp-export-ssh"`. That wrapper reads the requested verb from `SSH_ORIGINAL_COMMAND` and allows only `backup-db`, `backup-files`, `inventory` and `health`; anything else is refused and logged. Each verb runs `sudo -u wpsvc /usr/local/sbin/fswp-export <verb>` through one sudoers line: `fsops ALL=(wpsvc) NOPASSWD: /usr/local/sbin/fswp-export`. Output streams back over SSH:
  - `backup-db`: `mysqldump --single-transaction` from the `mysql` container (credentials read from the secret file inside the container), to stdout.
  - `backup-files`: `tar` of `wp-content/{plugins,themes,uploads,languages}` from a one-off `wpcli` container, to stdout. A container is used because the files belong to mapped uid 100032, which `wpsvc` itself cannot read.
  - `inventory`: `wp core version`, `wp plugin list`, `wp theme list` as JSON.
  - `health`: one JSON status report (container health, disk use per volume, last AIDE result, WAF blocks and egress-proxy denials since the last call, plugin lock state, pending security updates). Read-only.
- `fsops` cannot open a shell, forward ports, or run any other command, and its key only works from the host.
- `wpsvc`: no password, no sudo, no SSH. Owns the rootless Docker daemon. Admins reach it with `sudo machinectl shell wpsvc@`.
- root: locked password, no SSH.

### 5.3 CIS benchmark
- Target: **CIS Debian Linux Benchmark, Level 1 – Server**, plus selected Level 2 items (separate partitions, auditd rules, AIDE). Use the Debian 13 benchmark if CIS has published it; otherwise the Debian 12 benchmark with the differences noted.
- Apply with a maintained tool rather than hand-written rules. Candidates: **ansible-lockdown** (DEBIAN12/13-CIS role, run from the host over SSH) or **OVH `debian-cis`** (shell scripts with apply and audit modes, easy to embed). Recommendation: `debian-cis`, since the deliverable is a shell script and it audits as well as applies.
- Main controls: SSH hardening (keys only, no root, only from 10.66.0.1, modern ciphers, idle timeout), auditd with CIS rules (immutable `-e 2`), AppArmor enforcing, AIDE with a daily check, chrony with **NTS** to `time.cloudflare.com`, systemd-resolved with **DNS over TLS** to `VM_DNS`, password and lockout policy, login banners, `unattended-upgrades` (security only), unused kernel modules disabled, core dumps off, ASLR on, sysctl network hardening, journald persistent and forwarded, cron/at restricted, file permission audits.
- Independent check after applying: `lynis audit system` plus the `debian-cis` audit report, both saved to the host.

### 5.4 Documented CIS exceptions (needed for rootless Docker)
Each is a deliberate deviation, recorded in `cis-exceptions.md` with the reason:

| Control | Exception | Reason |
|---|---|---|
| Disable `overlay` filesystem module | Keep `overlay` loaded | Docker storage driver. |
| Disable `fuse` | Keep if fuse-overlayfs is used (not needed on kernel ≥ 5.11 native overlay) | Fallback only. |
| User namespaces | `kernel.unprivileged_userns_clone=1`, `user.max_user_namespaces > 0` | Rootless Docker depends on them. |
| AIDE scope | Exclude `/srv/fswp/docker`, `/home/wpsvc/.local/share/docker` | Image layers change on every update. |
| `/srv/fswp` exec | No `noexec` | Container binaries live here. |
| Passwordless sudo | `fsops ALL=(wpsvc) NOPASSWD: /usr/local/sbin/fswp-export` (one command, as `wpsvc`, not root) | Unattended backups from the host (§5.2). Re-authentication is still required for every other sudo use, so the CIS rule "re-authentication not disabled globally" still holds. |

`net.ipv4.ip_forward` **stays 0** in the VM. Rootless Docker forwards inside its own network namespace, so this CIS control does not need an exception. That is one of the benefits of running rootless.

### 5.5 VM firewall (nftables, default deny both ways)
- **Input:** `lo`, established/related, SSH (tcp 22) **only from 10.66.0.1**, and sshd's `AllowUsers fsadmin fsops`. Everything else is dropped.
- **Output** is an allow-list per local user (`meta skuid`); anything else is dropped:

  | Who | Allowed out | Why |
  |---|---|---|
  | `_apt` (Debian package downloads) | tcp 80, 443 | Security updates. Packages are signature-checked, so plain HTTP mirrors are safe. |
  | `_chrony` | tcp 4460 + udp 123 to `time.cloudflare.com` | Time sync with **NTS** (authenticated NTP) |
  | `systemd-resolve` | tcp 853 to `VM_DNS` | DNS over TLS for the OS |
  | `wpsvc` (all containers) | tcp 443 (egress proxy and cloudflared), tcp + udp 7844 (tunnel), tcp/udp 53 to `VM_DNS` only, `SMTP_HOST:SMTP_PORT` | The containers' outbound needs, nothing more. Docker image pulls are **not** needed: images are built and scanned on the host and copied in (§7.1). |
  | everyone | **drop** to 10.66.0.1 and all private ranges | Second layer behind the host rule |

- Container DNS uses plain port 53 to the configured resolvers only, because Docker's embedded DNS can't forward over TLS from a rootless network namespace. The OS itself uses DNS over TLS.
- **Log flood protection:** every drop rule logs through `limit rate 10/minute burst 20`, so a misbehaving plugin can't fill `/var/log`. journald is capped with `SystemMaxUse=JOURNAL_MAX_USE` (default 1G) and its own rate limit; container logs go to journald too (§6.2).
- Rootless Docker traffic leaves through the `wpsvc` user's pasta process, which is why `meta skuid "wpsvc"` matches all container traffic.

## 6. Rootless Docker

### 6.1 Install
- Docker's official apt repository (key fingerprint checked): `docker-ce`, `docker-ce-cli`, `docker-ce-rootless-extras`, `docker-compose-plugin`, plus `uidmap`, `dbus-user-session`, `passt` (or `slirp4netns`).
- **Disable the root daemon:** `systemctl disable --now docker.service docker.socket containerd.service`.
- As `wpsvc`: `dockerd-rootless-setuptool.sh install`, then `loginctl enable-linger wpsvc` so the daemon starts at boot without anyone logged in.
- `/etc/subuid` and `/etc/subgid`: `wpsvc:100000:65536`.

### 6.2 Daemon config (`~wpsvc/.config/docker/daemon.json`)
- `"data-root": "/srv/fswp/docker"`
- `"log-driver": "journald"`, so container logs share journald's size cap (`JOURNAL_MAX_USE`) and rate limit (§5.5)
- `"no-new-privileges": true`, `"live-restore": false`, `"userland-proxy": false` where supported
- Network driver for rootlesskit: **pasta** (`DOCKERD_ROOTLESS_ROOTLESSKIT_NET=pasta`), which performs better than slirp4netns.

### 6.3 cgroup v2 delegation
Drop-in `/etc/systemd/system/user@.service.d/delegate.conf` with `Delegate=cpu cpuset io memory pids`. Without it, memory, CPU and PID limits in the compose file are **silently ignored** in rootless mode.

### 6.4 UID mapping and the wp-content directory
- In rootless mode, `www-data` (uid 33) inside the container is uid **100032** in the VM (100000 + 33 − 1).
- So in the VM, `/srv/fswp/wp-content/{plugins,themes,uploads,languages,upgrade}` are owned by `100032:100032`: directories 0750, files 0640. Nothing is world-readable. The script sets this ownership and the verify phase checks it.
- **nginx gets read access through group 33.** The nginx container runs as uid 101 (100100 in the VM), which is neither the owner nor in the group. Compose gives it `group_add: ["33"]`: inside the container that is gid 33, which maps to gid **100032** in the VM, the group that owns the files. Combined with read-only mounts, nginx can read but never write.
- **New files must stay group-readable.** PHP-FPM, the cron worker and wpcli run with `umask 0027`, so uploads and newly installed plugins are created 0640/0750 with group 33 and nginx can serve them straight away.
- The `wordpress`, `cron` and `wpcli` containers run as uid 33 / gid 33 directly, so they need no extra group.

## 7. Compose stack

### 7.1 Rules for every container
- `read_only: true`, with `tmpfs` only where the process must write (`noexec,nosuid,nodev`, size-capped).
- `cap_drop: [ALL]`, no `cap_add` unless a container truly needs one.
- `security_opt: [no-new-privileges:true]` (Docker's default seccomp profile stays on).
- `user:` set explicitly. No container starts as root.
- Images **pinned by digest**, from official publishers only.
- **Built and scanned on the host, not in the VM** (C24). The host pulls third-party images by digest and builds the custom ones (`fswp/wordpress`, `fswp/nginx`, `fswp/egress-proxy`) with **rootless Podman**, scans them with **Trivy** (deploy stops on unfixed HIGH/CRITICAL findings unless listed in `stack/trivy-ignore.yaml` with a reason), then streams them into the VM with `podman save | ssh … docker load`. The VM never contacts a container registry, which matches the host → VM direction and keeps the VM's outbound list short. Podman is used on the host because it needs no daemon and does not touch the host firewall, unlike a host Docker install (§4.3).
- `mem_limit`, `cpus`, `pids_limit` set, and **`memswap_limit` equal to `mem_limit`** so no container can quietly use the VM's swap on top of its memory limit.
- `healthcheck` on every service; `depends_on: condition: service_healthy`.
- `restart: unless-stopped`.
- Secrets as **Docker Compose secrets** (files, mode 0400) and never as plain environment variables. Images that support `*_FILE` variables use those.
- **No `ports:`** anywhere. Nothing listens on the VM's network interface.

### 7.2 Services

| Service | Image | User | Writable paths | Networks |
|---|---|---|---|---|
| `cloudflared` | `cloudflare/cloudflared:<ver>@sha256:…` | 65532 (image default) | none | `tunnel`, `edge` |
| `waf` | `owasp/modsecurity-crs:<ver>-nginx-alpine@sha256:…` | 101 (nginx) | tmpfs: `/tmp`, `/var/cache/nginx`, `/var/run`, `/etc/nginx/conf.d`, `/etc/modsecurity.d` (templates are rendered here at startup) | `edge`, `web` |
| `nginx` | **custom** `fswp/nginx:<ver>`, built `FROM nginx:<ver>-alpine` in the same multi-stage Dockerfile as `fswp/wordpress`, with WordPress core copied in (§7.3); listens on unprivileged port 8080 | 101, plus group 33 (§6.4) | tmpfs: `/tmp`, `/var/cache/nginx`, `/var/run`; read-only binds of `wp-content/{plugins,themes,uploads,languages}` | `web`, `app` |
| `wordpress` | **custom** `fswp/wordpress:<ver>` built `FROM wordpress:<ver>-php8.3-fpm` | 33 (www-data) | bind: `wp-content/{plugins,themes,uploads,languages,upgrade}`; tmpfs: `/tmp` | `app`, `db`, `cache`, `proxy` |
| `mysql` | `mysql:8.4@sha256:…` (LTS) | 999 (mysql) | volume: `/var/lib/mysql`; tmpfs: `/tmp`, `/var/run/mysqld` | `db` |
| `cron` | same custom image; loops `wp cron event run --due-now` every `WP_CRON_INTERVAL` s (§7.8) | 33 | same mounts as wordpress (plugins/themes always read-only); tmpfs `/tmp` | `db`, `cache`, `proxy` |
| `redis` *(optional, profile `redis`)* | `redis:<ver>-alpine@sha256:…` or `valkey/valkey:<ver>-alpine` (§7.7) | 999 | tmpfs `/tmp`; volume `/data` only when `REDIS_ROLE=queue` | `cache` |
| `wpcli` *(profile `tools`, one-off runs)* | same custom image (wp-cli included) | 33 | same mounts as wordpress | `db`, `cache`, `proxy` |
| `egress-proxy` | **custom** `fswp/egress-proxy:<ver>`: Squid on a pinned Alpine base, no disk cache (§7.12) | squid's own uid | tmpfs: `/tmp`, `/var/run/squid`, `/var/cache/squid` | `proxy`, `egress` |
| `smtp-forward` | `fswp/nginx` image run with a stream-only config: TCP pass-through on port 1587 to `SMTP_HOST:SMTP_PORT` (§7.9) | 101 | tmpfs: `/tmp`, `/var/run` | `proxy`, `egress` |

Networks: `edge`, `web`, `app`, `db`, `cache` and `proxy` are `internal: true` (no internet). Only `tunnel` (cloudflared alone) and `egress` (egress-proxy and smtp-forward alone) can leave the VM. Every container that runs WordPress code is on internal networks only, so a compromised plugin can reach the internet only through the proxy's domain allow-list or the SMTP forwarder (§7.12). Optional services are switched with **Compose profiles** (`COMPOSE_PROFILES` is derived from the settings file), so `compose.yaml` is the same for every service.

### 7.3 WordPress image (why it is custom)
The official image copies WordPress core into `/var/www/html` and writes `wp-config.php` **at startup**. A read-only container cannot do that. The custom image:
- Copies WordPress core into the image **at build time**, so core is part of the read-only image.
- Ships `wp-config.php` (based on the image's `wp-config-docker.php`) that reads DB credentials and salts from `/run/secrets/*`.
- Runs php-fpm directly as uid 33 (pool config without `user`/`group`), so no root and no capabilities are needed.
- Includes **wp-cli** (pinned version, checksum-verified), so one image serves php-fpm, the cron worker and admin commands. The official `wordpress:cli` image is Alpine-based, where www-data is uid 82 instead of 33, which would break file ownership.
- Bakes in three **must-use plugins** (`wp-content/mu-plugins/`, part of the read-only image, cannot be switched off from the dashboard):
  - `fswp-smtp.php`: configures WordPress mail (PHPMailer) from the `SMTP_*` settings and the SMTP password secret (§7.9). It connects to `smtp-forward:1587` but verifies TLS against `SMTP_HOST` (PHPMailer `SMTPOptions` `peer_name`), so encryption is end-to-end with the provider and the forwarder only sees encrypted bytes. No third-party mail plugin needed.
  - `fswp-analytics.php`: adds Google Analytics only when `GA_ENABLED=yes` (§7.10).
  - `fswp-hardening.php`: blocks user enumeration, disables XML-RPC and application passwords unless enabled in the settings, hides the WordPress version, enforces 2FA for the roles in `WP_2FA_REQUIRED` (together with the Two-Factor plugin; `auto` rules in §7.5).
  - `fswp-turnstile.php`: adds the Turnstile widget to the login, lost-password, registration and comment forms when `TURNSTILE_ENABLED=yes`, and verifies each token server-side against `https://challenges.cloudflare.com/turnstile/v0/siteverify` with the secret key. If Cloudflare can't be reached the form is rejected (fail closed) and the error is logged. Forms added by other plugins (for example a contact-form plugin) need that plugin's own Turnstile integration; the site key and secret are available to them as constants.
- Bundles a hardened `php.ini`: `expose_php=Off`, `allow_url_include=Off`, `disable_functions` (`exec, passthru, shell_exec, system, proc_open, popen`, after checking plugins don't need them), sane upload/memory limits, OPcache on, sessions in `/tmp`.
- Bundles an **ImageMagick `policy.xml`** that disables the PS, EPS, PDF, XPS and MSL coders and caps memory, disk and image size. Uploaded images are processed by ImageMagick, and those coders are the classic route for upload-based exploits; WordPress only needs JPEG, PNG, GIF, WebP and AVIF.
- **PHP-FPM pool sized from the settings:** `pm = dynamic`, `pm.max_children` from `PHP_FPM_MAX_CHILDREN`. With `auto` (default) it is the `wordpress` container's memory limit minus 128 MB headroom, divided by `PHP_MEMORY_LIMIT`, at least 2 (768 MB and 256M → 2; raise `LIMIT_WORDPRESS` for busier sites). PHP-FPM's default of 5 children would let the container exceed its memory limit under load and get killed. `pm.max_requests = 500` recycles workers to contain slow memory leaks in plugins.
- `wp-config.php` settings:
  - `FS_METHOD='direct'`, so plugin installs write straight to the bind-mounted `plugins/` directory.
  - `DISALLOW_FILE_EDIT=true`, which turns off the theme/plugin code editor in the dashboard. Installing plugins still works.
  - `WP_AUTO_UPDATE_CORE=false`. Core is updated by rebuilding the image, never in place. A new core version often changes the database schema, so `fswpctl update` runs `wp core update-db` after deploying the new image (backup first; see §9 Updates).
  - `WP_PROXY_HOST=egress-proxy`, `WP_PROXY_PORT=3128`: every outbound HTTP request from WordPress goes through the egress proxy (§7.12).
  - `WP_HTTP_BLOCK_EXTERNAL=true` plus `WP_ACCESSIBLE_HOSTS` set to the **same domain list as the proxy** (`*.wordpress.org`, `challenges.cloudflare.com` when Turnstile is on, plus `EGRESS_ALLOW_EXTRA`). This is WordPress's own allow-list; with the proxy it becomes a second layer, and a plugin that bypasses the WordPress HTTP API still hits the proxy.
  - Trust the proxy headers: if `X-Forwarded-Proto: https`, set `$_SERVER['HTTPS']='on'`. Without this, a site behind the tunnel gets **redirect loops**.
  - `FORCE_SSL_ADMIN=true`, `WP_DEBUG=false`, `WP_POST_REVISIONS` capped.
  - `WP_ENVIRONMENT_TYPE` derived from `SERVICE_ENVIRONMENT` (`production` or `staging`), so plugins that behave differently on staging know where they are. It is not a separate setting, so the two can never disagree.
  - `DISABLE_WP_CRON=true` when `WP_CRON_MODE=worker` (§7.8).
  - When Redis is on: `WP_REDIS_HOST=redis`, password read from the secret file, `WP_REDIS_PREFIX=<SERVICE_NAME>:`, `WP_CACHE_KEY_SALT`.

Result: core files are immutable; plugins, themes, uploads and languages are writable and live on the VM's `wp-content` volume, outside the containers.

**Both web images come from one Dockerfile.** nginx serves WordPress's static files (`wp-includes/*.js`, `wp-admin/css/*`, the baked-in mu-plugins' assets), so it needs the same core files as PHP-FPM. The stock `nginx:alpine` image has none, and a shared named volume would not work: Docker fills a named volume only the first time, so a core upgrade would never reach nginx. Instead `stack/wordpress/Dockerfile` is multi-stage:
1. stage `core`: WordPress core at `WP_VERSION` + the mu-plugins + `wp-config.php`;
2. target `wordpress`: `FROM wordpress:<ver>-php<PHP_VERSION>-fpm`, `COPY --from=core`, plus wp-cli and the hardened `php.ini`;
3. target `nginx`: `FROM nginx:<ver>-alpine`, `COPY --from=core` (static files only; PHP files are copied too but nginx never executes them), plus the nginx config.

The two images are always built and tagged together (`fswp/wordpress:<tag>`, `fswp/nginx:<tag>`, same tag), so nginx and PHP-FPM can never serve different core versions.

### 7.4 nginx (WordPress server) config highlights
- `fastcgi_pass wordpress:9000`; static files served from the core files **baked into the `fswp/nginx` image** (§7.3) and from read-only mounts of `wp-content`.
- Deny PHP execution under `/wp-content/uploads/` (and under `plugins/*/` paths other than ones WordPress calls directly, if feasible).
- Block `xmlrpc.php` (unless needed), `wp-config.php`, `.git`, `.env`, `readme.html`, `license.txt`, dotfiles, backup extensions (`*.sql`, `*.bak`, `*.zip`).
- Security headers: `X-Content-Type-Options`, `Referrer-Policy`, `Permissions-Policy`, `X-Frame-Options SAMEORIGIN`. HSTS is set at Cloudflare. When Turnstile is on, the Content-Security-Policy allows scripts and frames from `challenges.cloudflare.com`.
- `client_max_body_size` matched to PHP's upload limit.

### 7.5 Web application firewall: layered defence
ModSecurity inspects each request for attack patterns, but it does not stop floods, bots, or someone logging in with a stolen password. The plan therefore uses layers. Each layer is switched and tuned in the settings file (§10.3, "Cloudflare" and "WAF" blocks).

| # | Layer | Where | What it stops | Settings | Default |
|---|---|---|---|---|---|
| 1 | **Cloudflare WAF**: managed rules, custom rules, rate limiting, bot protection, optional country challenge on admin paths | Cloudflare edge | Known exploits, bad bots and floods, before they reach the tunnel | `CF_PLAN`, `CF_BOT_MODE`, `CF_RATE_LIMIT_LOGIN`, `CF_GEO_ALLOW` | On |
| 2 | **Cloudflare Access + Turnstile** | Edge, and the login/comment/lost-password forms | Admin pages need SSO or an email code first (D2); Turnstile blocks scripted form submissions | `CF_ACCESS_ADMIN`, `CF_ACCESS_ALLOWED`, `TURNSTILE_ENABLED` | On |
| 3 | **ModSecurity + OWASP CRS v4** | `waf` container | SQL injection, XSS, remote code execution, path traversal, protocol abuse | `WAF_MODE`, `WAF_PARANOIA`, `WAF_ANOMALY_INBOUND`, `WAF_EXCLUSIONS_FILE` | Detect first, then block |
| 4 | **nginx request controls** | `waf` container | Abuse that gets past the edge: `limit_req` per real client IP on `wp-login.php`, `xmlrpc.php`, `wp-json`, search; `limit_conn`; HTTP method allow-list; body-size limit; blocks `?author=N` and anonymous `/wp-json/wp/v2/users` (user enumeration); blocks probing paths (`.env`, `.git`, backups) | `RATE_LIMIT_LOGIN`, `RATE_LIMIT_API`, `RATE_LIMIT_GENERAL` | On |
| 5 | **WordPress level** | `wordpress` (mu-plugin + Two-Factor plugin) | Stolen passwords (2FA); vulnerable plugins (daily check against a vulnerability feed, alert by email) | `WP_2FA_REQUIRED`, `VULN_SCAN_PROVIDER` | 2FA `auto` (see below); daily WPScan check (§7.11) |
| 6 | **CrowdSec** *(optional, phase 2)* | Extra container reading the WAF logs | IPs reported by the CrowdSec community and behaviour seen in our own logs; blocks are pushed to Cloudflare so they happen at the edge | `CROWDSEC_ENABLED` | Off |

**How the Cloudflare layers get configured (D19: by hand):**
- `fswp.sh --service <name> cloudflare-checklist` writes a checklist for that service, filled in from its settings: exact hostnames, rule expressions to paste, rate-limit values, the Access application paths and allowed emails, Turnstile widget domain, SSL/TLS and HSTS settings, cache rules, and Zaraz steps if `GA_METHOD=zaraz`. The order:
  1. Create the tunnel, then paste its token into the credentials file.
  2. Add the public hostname(s) → `http://waf:8080`.
  3. Create the Access application for `/wp-admin*` and `/wp-login.php`, **plus a second Access application with a Bypass policy** for the paths in `CF_ACCESS_BYPASS_PATHS` (default `/wp-admin/admin-ajax.php` and `/wp-admin/admin-post.php`). Themes and plugins call these from the public site for anonymous visitors (contact forms, search, "load more"); without the bypass those features break silently because visitors get the Access login page instead. Cloudflare applies the more specific path, so the bypass wins over `/wp-admin*`. The bypassed paths are still covered by the WAF, the rate limits and WordPress's own permission checks.
  4. Create the Turnstile widget, then copy the site key into the settings file and the secret key into the credentials file.
  5. Add the WAF custom rules and the rate-limiting rule, switch on Bot Fight Mode, and set SSL/TLS, HSTS and cache rules.
  6. Create an external uptime monitor for `https://<SITE_DOMAIN>/` (and a keyword check for a word that only appears on the real page, so an error page served by Cloudflare counts as down), alerting `ALERT_EMAIL`.
- The checklist template is in the repo (`stack/cloudflare/checklist.md.tmpl`), so changes to the recommended edge setup are reviewed like any other change. The generated checklist goes to `build/` and is not committed.
- The `stack` phase waits for the steps that block deployment (tunnel token, hostname) and reminds you of the rest.
- The `verify` phase checks from outside what it can without an API token: the site answers through the tunnel; `/wp-admin` redirects to Access; `xmlrpc.php` is blocked at the edge; the Turnstile widget is on the login page; HSTS header is present; repeated login requests hit the edge rate limit. Anything it can't see is listed as "check by hand".
- Because the edge setup is not version-controlled, a change made by hand in the dashboard should also be reflected in the template or the service's settings, so the next service gets it too.
- **Free plan (D17):** the one rate-limiting rule goes on `wp-login.php` + `xmlrpc.php`; the custom rules block `xmlrpc.php` (when `WP_XMLRPC=off`) and common probe paths, and challenge admin/login traffic from outside `CF_GEO_ALLOW`; Bot Fight Mode on; the Free Managed Ruleset is on automatically. Anything the Free plan can't do at the edge is covered by layer 4 (nginx) inside the VM.
- `CF_PLAN` selects which checklist steps appear. The Free plan has a small number of custom and rate-limiting rules and basic Bot Fight Mode. Pro adds the full Cloudflare and OWASP managed rulesets and Super Bot Fight Mode. Check the current plan limits in the dashboard; they change over time.

**Two-factor login, without asking for three factors.** With Cloudflare Access in front of the admin pages (D2), an admin already proves who they are with an Access login (email code or SSO) before WordPress's own password. Adding WordPress 2FA on top would mean three steps per login. So `WP_2FA_REQUIRED="auto"` (default) means: **no WordPress 2FA while `CF_ACCESS_ADMIN=yes`**, and 2FA for administrators and editors when Access is off. Any explicit list of roles overrides `auto`.

**Not used:** Wordfence's PHP firewall. It has to write its own files into the WordPress directory and load before every PHP file, which clashes with read-only containers and duplicates layers 1–4.

**ModSecurity details:**
- Reverse proxy to `http://nginx:8080`.
- **Real client IP:** `set_real_ip_from` the cloudflared container's subnet, `real_ip_header CF-Connecting-IP`. Without this, WAF logs, rate limits and WordPress only ever see the tunnel's IP.
- CRS **WordPress rule-exclusion plugin** enabled, to cut false positives in the editor and REST API.
- Rollout: **DetectionOnly for 1–2 weeks**, review the audit log, add exclusions, then switch to blocking. Paranoia level 1, raise to 2 later if the noise is manageable.
- Audit log as JSON to stdout, so it goes to journald.

### 7.6 Cloudflare Tunnel
- Remotely-managed tunnel. Public hostnames `SITE_DOMAIN` (e.g. `www.example.com`) and every `SITE_ALIASES` entry → `http://waf:8080`; nginx redirects the aliases to `SITE_DOMAIN`.
- Token read from a secret file (`--token-file` / `TUNNEL_TOKEN_FILE` on current cloudflared; the script checks the version supports it). The token comes from `CF_TUNNEL_TOKEN` in the service's **encrypted** credentials file (§10.4). It is never in the script, the compose file or the repo in plain text.
- `--metrics` on an internal port for the healthcheck. `--no-autoupdate`, because updates come from pinned images.

### 7.7 Redis (optional)
- Switched on with `REDIS_ENABLED=yes`. When off, the container is not started and WordPress uses its normal database-only behaviour.
- **What it is for:**
  - Persistent object cache: fewer database queries, faster admin pages. Uses the Redis Object Cache plugin; its `object-cache.php` drop-in is baked into the image at build time when Redis is on, so switching Redis on or off rebuilds the image.
  - Queues and async work for plugins that support a Redis backend.
- **Image:** `REDIS_IMAGE=redis` (default, as requested) or `valkey`, an open-source drop-in replacement. Recent Redis versions use RSAL/SSPL/AGPL licences. That is fine for self-hosting a site, but Valkey avoids the question.
- **Two roles** (`REDIS_ROLE`):
  - `cache`: no persistence (tmpfs only), `maxmemory-policy allkeys-lru`. Losing the data on restart is harmless.
  - `queue`: `noeviction` plus append-only persistence on a volume under `/srv/<SERVICE_NAME>/redis`, so queued jobs survive a restart.
- **Hardening:** read-only, uid 999, all capabilities dropped. Only on the internal `cache` network (wordpress, cron and wpcli; nothing else). An ACL file mounted as a secret disables the `default` user and gives WordPress one user limited to its own key prefix, without admin or dangerous commands (`CONFIG`, `DEBUG`, `KEYS`, `SHUTDOWN`…). `protected-mode yes`. Memory capped by `REDIS_MAXMEMORY`.
- Healthcheck: `redis-cli ping`, authenticating with the password from the secret file.

### 7.8 Background tasks (WP-Cron worker)
- By default WordPress runs scheduled tasks (WP-Cron) during visitors' page loads. That is unreliable on quiet sites and slows busy ones.
- With `WP_CRON_MODE=worker` (default), `DISABLE_WP_CRON=true` is set and the `cron` container runs `wp cron event run --due-now` every `WP_CRON_INTERVAL` seconds (default 60). If Action Scheduler is present (used by WooCommerce and many other plugins), it also runs `wp action-scheduler run`.
- Same image and read-only rules as `wordpress`. Plugins and themes are always mounted read-only here, so a scheduled job can never install code.
- Together with Redis in `queue` role, this covers plugins that queue work for later.
- `WP_CRON_MODE=builtin` keeps standard WordPress behaviour.

### 7.9 Email
- **Provider is a setting** (D6): `SMTP_PROVIDER` = `brevo`, `mailgun`, `postmark`, `ses`, `sendgrid` or `custom`. A preset fills host, port and encryption; any of them can be overridden. Username and password live in the credentials file.
- Delivered by the baked-in mu-plugin `fswp-smtp.php`.
- Microsoft 365 is **not** offered as a preset: Microsoft has been retiring basic username/password authentication for SMTP. Use a transactional provider, or `custom` with an OAuth-capable relay.
- WordPress has no direct internet access. Mail goes through the `smtp-forward` container, a plain TCP pass-through that can only reach `SMTP_HOST:SMTP_PORT` (PHPMailer cannot use an HTTP proxy, so the egress proxy cannot carry SMTP). TLS still runs end-to-end between WordPress and the provider.
- The verify phase sends a test email and checks that the `SMTP_FROM` domain has **SPF, DKIM and DMARC** records (warning if missing, since mail without them often lands in spam).

### 7.10 Google Analytics (optional)
- Off by default. `GA_ENABLED=yes` plus `GA_MEASUREMENT_ID` (format `G-XXXXXXXXXX`, validated).
- `GA_METHOD`:
  - `gtag`: the mu-plugin adds the Google tag to public pages.
  - `zaraz`: Cloudflare Zaraz loads GA from the edge. Nothing is added to WordPress, and Zaraz has its own consent tool. It is set up by hand from the Cloudflare checklist.
- **Consent (EU/GDPR):** the site serves EU visitors, so analytics cookies need consent first. With `GA_CONSENT_MODE=v2` (default) the tag starts with consent "denied" and only switches on when the visitor accepts. That needs a cookie-consent banner: `CONSENT_PLUGIN` (installed at first install). The settings check refuses `GA_METHOD=gtag` without a consent plugin. The cookie-policy wording itself is the site owner's responsibility.
- `GA_EXCLUDE_LOGGED_IN=yes` (default): admins and editors are not tracked.
- When GA is on, the nginx Content-Security-Policy template adds the Google Tag Manager and Analytics domains. GA is loaded by the visitor's browser, so no VM egress change is needed.

### 7.11 Plugin vulnerability check (WPScan)
- Daily, after the nightly backup, **on the host** (not in the VM), so the WPScan API token never enters the VM and the VM needs no extra outbound access.
- Input: the WordPress core, plugin and theme versions exported by the backup job through `fsops … inventory` (`wp core version`, `wp plugin list`, `wp theme list` as JSON).
- For each one, the host queries the **WPScan API** (`https://wpscan.com/api/v3/…`, token from `VULN_SCAN_API_TOKEN`) and compares the installed version with each vulnerability's "fixed in" version. The WPScan command-line scanner is not used: it would have to scan the site through Cloudflare and the WAF, which are built to block exactly that.
- **API quota:** the free WPScan plan allows only a small number of API requests per day (check the current limit on wpscan.com). To stay inside it, the job caches answers and only re-queries an item when its version changed or its cached answer is more than `VULN_SCAN_REFRESH_DAYS` days old, oldest first, up to `VULN_SCAN_DAILY_BUDGET` requests. If a site has more plugins than the budget covers, the report says which items weren't checked today, and the fix is a paid plan or a longer refresh period.
- Result: a report in the journal and in `BASE_DIR/reports/` on the host. If anything vulnerable is installed, an email goes to `ALERT_EMAIL` with the plugin, the installed version, the fixed version, the WPScan reference, and the command that fixes it (`fswpctl plugins update <slug>`, §8). Alerts are sent from the host through the same SMTP provider (`msmtp`, credentials from the encrypted file).
- `fswpctl vulnscan` runs it on demand, for example right after unlocking and installing a plugin.

### 7.12 Outbound traffic: egress proxy
Without this, any container on a network with internet access could reach any host on port 443. The IP addresses of WordPress.org and similar services change, so a firewall can't narrow that down; a proxy that filters by **domain name** can.
- **`egress-proxy`** (Squid, custom image built on the host): accepts HTTP and HTTPS `CONNECT` requests from the internal `proxy` network and allows them only to the domains in its allow-list. Everything else gets `403` and is logged. No disk cache, no TLS interception (it sees the domain name, not the content).
- **Built-in allow-list:** `api.wordpress.org`, `downloads.wordpress.org`, `wordpress.org` (plugin, theme, translation and core checks); `challenges.cloudflare.com` when `TURNSTILE_ENABLED=yes`. Add others per service with `EGRESS_ALLOW_EXTRA` (for example a payment gateway or a plugin's licence server). The same list is written into `WP_ACCESSIBLE_HOSTS`.
- **`smtp-forward`**: TCP pass-through to `SMTP_HOST:SMTP_PORT` only (§7.9).
- **Proxy log as an alarm:** denied requests from WordPress usually mean either a new plugin that needs a domain added, or a compromised plugin calling home. The health check counts them (§9).
- **VM firewall (§5.5)** still restricts the `wpsvc` user's traffic to ports 443, 7844 and the SMTP port, so even a container that escaped the networks above can't use other ports.

## 8. Plugin handling (writable, but controlled)

Allowing plugin installs means PHP can write code that PHP will later run. That is the biggest remaining risk in this design. Mitigations:

1. **Plugin lock mode** (confirmed, D3): `fswpctl plugins lock|unlock`. Normally `plugins/` and `themes/` are mounted **read-only**. `unlock` recreates only the wordpress container with them writable for a maintenance window, and `lock` switches back. Installing a plugin becomes a deliberate act, not something an attacker with an admin session can do at any time.
   - **Automatic relock:** `fswpctl plugins unlock [--minutes N]` (default `WP_UNLOCK_MINUTES`, 60) starts a timer in the VM (`systemd-run --user` as `wpsvc`) that relocks when it expires, so a forgotten unlock can't stay open. The timer lives in the VM, so it works even if the host is busy or offline. `fswpctl status` shows the remaining unlock time.
   - Each lock or unlock recreates the `wordpress` container: a few seconds of `502` for visitors. Do it inside the maintenance window on busy sites.
   - After every relock, the integrity check (item 3) and `fswpctl vulnscan` run straight away on what was just installed.
2. **Plugin updates while locked:** because locked plugins can't update themselves, `fswpctl plugins update [<slug>…|--all]` does it in one controlled step: fresh backup (database + `wp-content`) → unlock → `wp plugin update` → `wp plugin verify-checksums` → relock → health check. On failure it relocks and prints the restore command. The WPScan alert email (§7.11) includes the exact `fswpctl plugins update <slug>` command for each vulnerable plugin. Automatic plugin updates (`auto_update_plugin`) stay off, since they would need permanently writable plugins.
3. **Daily integrity check:** `wp plugin verify-checksums --all` and `wp core verify-checksums` via the `wpcli` container. Report changes.
4. **Change log:** an inotify watcher in the VM on `/srv/fswp/wp-content/plugins` and `themes` writes every add/change/delete to the journal.
5. **Admin access behind Cloudflare Access** (confirmed, D2; §9). Most plugin-install attacks need an admin login first.

## 9. Additional features (recommended)

| Area | Feature | Notes |
|---|---|---|
| Access | **Cloudflare Access** (Zero Trust) on `/wp-admin*` and `/wp-login.php` (confirmed, D2) | Email OTP or SSO before the login page is even shown. Free for up to 50 users. |
| Edge | Cloudflare WAF managed rules + **rate limiting** on `wp-login.php` and `xmlrpc.php` | fail2ban does not work here: every request appears to come from Cloudflare. |
| Edge | Cache rules for static assets; Always HTTPS; HSTS; TLS 1.2+ | |
| Backups | Nightly database dump + `wp-content` archive, encrypted with **restic** | **The host pulls** over SSH as the restricted `fsops` user (§5.2), which fits the "host → VM only" rule and needs no sudo password. The DB dump goes into restic via `--stdin`; the `wp-content` tar is unpacked into a staging directory on the host and backed up from there, so restic can deduplicate unchanged files. Retention: 7 daily, 4 weekly, 6 monthly. |
| Backups | **Off-site copy** (C20): after each nightly backup the host runs `restic copy` to `BACKUP_OFFSITE_REPO` (S3-compatible storage such as Backblaze B2 or AWS S3, or SFTP to another machine), with its own restic password and storage keys from the credentials file. Same retention. | A host disk failure, theft or ransomware on the host would otherwise take the site and its backups together. Use storage with **object lock / immutability** if available, so a compromised host can't delete the off-site history. Required for `SERVICE_ENVIRONMENT=production` unless explicitly set to `none`. |
| Backups | Monthly **restore test** into a throwaway compose project, **from the off-site copy** | A backup that has never been restored doesn't count, and restoring from the local copy doesn't prove the off-site one works. |
| Snapshots | `fswpctl snapshot` before OS or major stack upgrades, **inside the maintenance window**: clean VM shutdown → copy both disks and the UEFI variables file (`qemu-img convert`, sparse) to `/srv/<SERVICE_NAME>/vm/snapshots/<date>/` → start the VM. `fswpctl snapshot restore <date>` does the reverse. Keeps the last `SNAPSHOT_KEEP` (default 2). | libvirt's built-in internal snapshots don't work with UEFI firmware, and its external snapshots are awkward to roll back. A cold copy costs about a minute of downtime but always restores cleanly. Plugin updates don't need a VM snapshot; they use a fresh backup (§8). |
| Updates | VM: `unattended-upgrades` (security). Images: `fswpctl update` builds/pulls the new pinned versions on the host, scans with Trivy, loads them into the VM, takes a backup, recreates the containers, runs **`wp core update-db`** if `WP_VERSION` changed, then health-checks. On failure it switches back to the previous images. | **Database upgrades are one-way**: going back to an older core image after `update-db` needs the pre-update backup restored as well. `fswpctl update` prints that restore command before it starts. |
| Monitoring | **From outside:** an external uptime monitor on the public URL (a free hosted service such as UptimeRobot or Better Stack), alerting `ALERT_EMAIL`. **From the host:** `fswpctl health` (C21), run by a host timer every `HEALTH_INTERVAL` (default 5 min). | Cloudflare Health Checks are not on the Free plan (D17). The external monitor sees what visitors see and still alerts when the whole host is down; it is step 6 of the Cloudflare checklist. |
| Monitoring | **`fswpctl health` checks** (exit code 0 = OK, 1 = warning, 2 = critical): VM running; every container healthy; tunnel connected; disk use above `DISK_ALERT_PERCENT` (default 85) on `wp-content`, data, `/var/log` and the host's backup disk; last local backup older than 36 h; last off-site copy older than 48 h; AIDE reported changes; WAF blocks or egress-proxy denials above their usual level; plugins left unlocked; pending VM security updates older than 7 days. Data comes from the `fsops … health` report (§5.2) plus host-side checks. | Alerts go by email (host `msmtp`) to `ALERT_EMAIL`, and optionally to a chat webhook (`HEALTH_WEBHOOK`). Only **changes** of state alert (OK → warning, warning → OK…), plus one daily digest, so a lasting problem doesn't flood the inbox. Container logs, auditd and nftables drops stay in journald for investigation. |
| Email | **Required** (D4), provider configurable (D6), see §7.9 | Password resets, notifications. There is no mail server in the stack. |
| Egress | **Egress proxy** with a domain allow-list, SMTP forwarder, WordPress's own allow-list, and per-user nftables rules for `wpsvc` (§7.12) | Stops a compromised plugin from reaching arbitrary hosts. Denied requests show up in the health check. |
| Ops | `fswpctl` wrapper on the host: `status`, `health`, `logs`, `wp <args>`, `backup`, `restore`, `snapshot [restore]`, `update [--check]`, `plugins lock\|unlock\|update`, `site-sync`, `vulnscan`, `audit` (CIS + lynis), `incident isolate\|collect\|restore`, `shell`. Credential changes are not here: they happen on the admin's machine with `fswp.sh … secrets` (§10.2). | One entry point for day-2 tasks. §12 lists the same commands. |
| Optional later | CrowdSec (§7.5 layer 6); Cloudflare APO (edge HTML caching); a staging copy of each service | Not needed for launch. |

## 10. Service configuration: settings file + credentials file

### 10.1 What it is
Each hosted service is described by **two files** in the repository:

| File | Holds | Stored in git as |
|---|---|---|
| `services/<name>.conf` | All settings: service identity, site details, WordPress/PHP, database, Redis, email, Google Analytics, Cloudflare, WAF, VM size and network, limits, backups | Plain text |
| `services/<name>.secrets.env` | All credentials: WordPress admin and extra users, database, Redis, SMTP, Cloudflare tunnel token, Turnstile secret, backup and VM admin passwords | **Encrypted with SOPS + age** (key names readable, values encrypted) |

Together they are the service's configuration (D11).

Settings that belong to the **host**, not to one service, live in a third, small file: `hosts/<hostname>.conf` (plain text, committed). Today it has two keys:

```ini
HOST_WAN_IF="auto"                  # Interface to the internet; auto = interface of the default route.
HOST_FORWARD_ALLOW_IFACES=""        # Other interfaces whose routed traffic must keep working once the
                                    # shared forward chain defaults to drop (§4.3), e.g. "docker0 wg0".
```

The script is the same for every service:

```
fswp.sh --service fswp <phase>      # reads services/fswp.conf + services/fswp.secrets.env
```

**Why credentials are in a separate encrypted file, not in `<name>.conf`:** the project is tracked in git (D13). A password committed in plain text stays in the git history permanently, even after it is deleted, and is visible to everyone with access to the repository. SOPS encrypts each value but leaves the key names readable, so diffs still show *which* credential changed without showing the value. If you would rather have one single file, the whole settings file would have to be encrypted, and every diff of an ordinary setting would become unreadable.

### 10.2 Format and safety rules
- One `KEY=value` per line, `#` for comments. Lists are space-separated inside quotes. Same format in both files.
- The script **parses** the files with a strict pattern (`^[A-Z][A-Z0-9_]*=`). It never `source`s them, so a value like `$(rm -rf /)` is an error, not a command. The only expansion allowed is `${SERVICE_NAME}`.
- **Unknown keys are an error.** That catches typos such as `SITE_DOMIAN` instead of silently using a default.
- A credential key in `<name>.conf`, or a non-credential key in `<name>.secrets.env`, is an error. Passwords cannot end up in the plain file by accident.
- The script refuses a `*.secrets.env` that is not SOPS-encrypted, and a pre-commit hook refuses to commit one (§11).
- **Credentials are generated on the admin's machine, never on the host.** The host only reads the repository (read-only deploy key, §11.5), so it cannot write generated values back. Instead:
  1. On your own machine: `fswp.sh --service <name> config init-secrets` fills every empty password, salt and key in the encrypted file with a strong random value (`openssl rand`). Values that already exist are never overwritten.
  2. You add what has to come from outside: the Cloudflare tunnel token, the Turnstile secret, the SMTP login, the WPScan token, and any password you want to choose yourself (`sops services/<name>.secrets.env`).
  3. Commit and push. The host then `git pull`s and deploys.
- **The host refuses to deploy if any required credential is empty**, with a message naming the key and telling you to run `config init-secrets` on your machine.
- Decrypted values exist only in memory or in 0600 files on tmpfs during a run, are never printed (`config show` masks them as `••••`), and never go into the image, `.env` or logs.
- `fswp.sh --service <name> config check` validates both files and stops before touching anything. `config show` prints the final values, including defaults and derived values, with credentials masked.

### 10.3 Settings file: `services/example.conf`

Most keys have sensible defaults. Each block below is labelled **[required]**, **[common]** (you'll usually set these), **[optional]** (a feature you switch on) or **[advanced]** (leave alone unless you know why); individual keys that must always be set say `REQUIRED`. A new service can start from **`services/minimal.conf`**, which holds only what has no safe default:

```ini
# services/minimal.conf: copy to services/<name>.conf and fill in. Everything else uses defaults.
SERVICE_NAME="fswp"
SITE_DOMAIN="www.example.com"
SITE_TITLE="Example"
SITE_ADMIN_EMAIL="webmaster@example.com"
WP_VERSION="6.9"
SMTP_PROVIDER="brevo"
SMTP_FROM="no-reply@example.com"
CF_ZONE="example.com"
CF_ACCESS_ALLOWED="@example.com"
TURNSTILE_SITE_KEY="<from Cloudflare > Turnstile>"
VM_SUBNET="10.66.0.0/24"            # unique per service on this host
VM_HOST_IP="10.66.0.1"
VM_IP="10.66.0.10"
VM_ADMIN_SSH_PUBKEY="~/.ssh/fswp_admin.pub"
BACKUP_OFFSITE_REPO="s3:https://…"  # or "none" (warning)
ALERT_EMAIL="ops@example.com"
```

`config show` prints every key with its final value, so you can see which defaults a minimal file ends up with. The full file with every key and its default:

```ini
# ─────────────────────────────────────────────────────────────
#  Service identity   [required]
# ─────────────────────────────────────────────────────────────
SERVICE_NAME="fswp"                 # REQUIRED. Lowercase slug, 2-20 chars, [a-z0-9-]. Must match the file name.
                                    # Used for VM name, bridge, paths, compose project, nftables table.
SERVICE_DESCRIPTION="Example public website"
SERVICE_OWNER="marketing"           # Team or role that owns the content (not a person's name).
SERVICE_ENVIRONMENT="production"    # production | staging. Staging forces "discourage search engines"
                                    # and puts the whole site behind Cloudflare Access.

# ─────────────────────────────────────────────────────────────
#  Public site (what WordPress hosts)   [common]
# ─────────────────────────────────────────────────────────────
SITE_DOMAIN="www.example.com"       # REQUIRED. Primary hostname; becomes WP_HOME / WP_SITEURL.
SITE_ALIASES="example.com"          # Extra hostnames; routed through the tunnel and 301-redirected to SITE_DOMAIN.
SITE_TITLE="Example"                # REQUIRED. WordPress "Site Title".
SITE_TAGLINE="Devices as a service"
SITE_LANGUAGE="el"                  # WordPress locale: el, en_US, ...
SITE_TIMEZONE="Europe/Athens"
SITE_ADMIN_EMAIL="webmaster@example.com"   # REQUIRED. A role mailbox, not a personal address.
SITE_PERMALINKS="/%postname%/"
SITE_SEARCH_INDEXING="allow"        # allow | discourage
SITE_REGISTRATION="off"             # off | on: can visitors create accounts
SITE_COMMENTS="off"                 # off | on: comments on new posts (comment spam is the usual way a quiet site gets noisy)
SITE_THEME="twentytwentyfive"       # Installed and activated at first install.
SITE_PLUGINS="two-factor@0.13.0"    # slug@version, installed at first install. Versions are examples:
                                    # pin what you have tested. (Admin user/password: credentials file.)

# ─────────────────────────────────────────────────────────────
#  WordPress / PHP   [advanced: defaults are fine]
# ─────────────────────────────────────────────────────────────
WP_VERSION="6.9"                    # REQUIRED. Baked into the custom image.
PHP_VERSION="8.3"                   # Selects the wordpress:<ver>-php<PHP_VERSION>-fpm base image.
WP_PLUGIN_MODE="locked"             # locked | unlocked. Default state of plugins/themes mounts (§8).
WP_CRON_MODE="worker"               # worker | builtin (§7.8)
WP_CRON_INTERVAL="60"               # seconds
WP_2FA_REQUIRED="auto"              # auto = none while CF_ACCESS_ADMIN=yes (Access already is a second factor),
                                    # "administrator editor" when Access is off. Or list roles explicitly.
WP_XMLRPC="off"                     # off | on
WP_APP_PASSWORDS="off"              # off | on (REST API application passwords)
EGRESS_ALLOW_EXTRA=""               # Extra domains WordPress may call (egress proxy + WP_ACCESSIBLE_HOSTS, §7.12),
                                    # e.g. "api.stripe.com". Built in: *.wordpress.org, challenges.cloudflare.com.
PHP_MEMORY_LIMIT="256M"
PHP_UPLOAD_MAX_MB="64"              # Also sets nginx/WAF client_max_body_size.
PHP_MAX_EXECUTION_TIME="60"
PHP_FPM_MAX_CHILDREN="auto"         # auto = (LIMIT_WORDPRESS memory - 128 MB) / PHP_MEMORY_LIMIT, min 2 (§7.3)
WP_UNLOCK_MINUTES="60"              # Plugin unlock window before automatic relock (§8)

# ─────────────────────────────────────────────────────────────
#  Database   (passwords: credentials file)   [advanced]
# ─────────────────────────────────────────────────────────────
DB_IMAGE_VERSION="8.4"              # mysql:<ver>
DB_NAME="wordpress"
DB_USER="wp_fswp"                   # Account name only; its password is in the credentials file.
DB_TABLE_PREFIX=""                  # Empty = random "wp_xxxx_" generated at first install.
DB_INNODB_BUFFER_POOL="512M"

# ─────────────────────────────────────────────────────────────
#  Redis (optional, §7.7)   [optional]
# ─────────────────────────────────────────────────────────────
REDIS_ENABLED="no"                  # yes | no
REDIS_IMAGE="redis"                 # redis | valkey
REDIS_VERSION="7.4"
REDIS_ROLE="cache"                  # cache (no persistence, LRU) | queue (persistent, no eviction)
REDIS_MAXMEMORY="256mb"
REDIS_USER="wp"                     # ACL user name only; its password is in the credentials file.

# ─────────────────────────────────────────────────────────────
#  Email (required, §7.9)   (SMTP user/password: credentials file)   [common]
# ─────────────────────────────────────────────────────────────
SMTP_PROVIDER="brevo"               # brevo | mailgun | postmark | ses | sendgrid | custom
SMTP_HOST=""                        # Empty = provider preset. Required when SMTP_PROVIDER=custom.
SMTP_PORT=""                        # Empty = provider preset (usually 587)
SMTP_ENCRYPTION=""                  # starttls | tls; empty = provider preset
SMTP_FROM="no-reply@example.com"    # REQUIRED
SMTP_FROM_NAME="Example"

# ─────────────────────────────────────────────────────────────
#  Google Analytics (optional, §7.10)   [optional]
# ─────────────────────────────────────────────────────────────
GA_ENABLED="no"                     # yes | no
GA_MEASUREMENT_ID=""                # G-XXXXXXXXXX (required when GA_ENABLED=yes)
GA_METHOD="gtag"                    # gtag (tag in WordPress) | zaraz (Cloudflare loads it)
GA_CONSENT_MODE="v2"                # v2 (consent required, EU) | off (only for non-EU audiences)
GA_EXCLUDE_LOGGED_IN="yes"          # Don't track admins/editors.
CONSENT_PLUGIN=""                   # slug@version of the cookie-consent plugin; required for gtag + v2.

# ─────────────────────────────────────────────────────────────
#  Cloudflare   (configured by hand, D19; tunnel token and Turnstile secret: credentials file)   [common]
# ─────────────────────────────────────────────────────────────
CF_ZONE="example.com"               # Cloudflare zone of SITE_DOMAIN
CF_PLAN="free"                      # Decided (D17). free | pro | business: which edge rules to attempt
CF_TUNNEL_PROTOCOL="auto"           # auto | quic | http2
CF_ACCESS_ADMIN="yes"               # Decided (D2). /wp-admin and /wp-login.php behind Access.
CF_ACCESS_ALLOWED="@example.com"    # Emails or @domain to allow in the Access policy (written into the checklist)
CF_ACCESS_BYPASS_PATHS="/wp-admin/admin-ajax.php /wp-admin/admin-post.php"
                                    # Public endpoints under /wp-admin that must NOT require an Access login.
CF_BOT_MODE="bot-fight"             # off | bot-fight | super-bot-fight (Pro+)
CF_RATE_LIMIT_LOGIN="5/1m"          # Edge rate limit on login/xmlrpc per IP
CF_GEO_ALLOW=""                     # Empty = all. E.g. "GR CY": others get a challenge on admin/login paths.
TURNSTILE_ENABLED="yes"             # Turnstile on login, lost-password, registration, comments
TURNSTILE_SITE_KEY=""               # Public key from the Turnstile widget (secret key in credentials file).

# ─────────────────────────────────────────────────────────────
#  WAF (§7.5)   [advanced]
# ─────────────────────────────────────────────────────────────
WAF_MODE="detect"                   # detect (DetectionOnly) | block
WAF_PARANOIA="1"                    # 1-4
WAF_ANOMALY_INBOUND="5"             # CRS inbound anomaly threshold
WAF_EXCLUSIONS_FILE=""              # Optional extra CRS exclusions, path inside the repo.
RATE_LIMIT_LOGIN="10r/m"            # nginx, per real client IP
RATE_LIMIT_API="60r/m"              # anonymous /wp-json
RATE_LIMIT_GENERAL="20r/s"
VULN_SCAN_PROVIDER="wpscan"         # Decided (D18). wpscan | none (API token: credentials file)
VULN_SCAN_TIME="03:30"              # Host-side timer, after BACKUP_TIME
VULN_SCAN_DAILY_BUDGET="20"         # Max WPScan API requests per day (keep below your plan's limit)
VULN_SCAN_REFRESH_DAYS="3"          # Re-check an unchanged plugin at most every N days
CROWDSEC_ENABLED="no"               # Optional, phase 2

# ─────────────────────────────────────────────────────────────
#  VM and network (host side)   (VM admin password: credentials file)   [network: required per service; sizes: advanced]
# ─────────────────────────────────────────────────────────────
DEBIAN_RELEASE="13"
VM_VCPUS="2"                        # Defaults confirmed (D5); change freely per service.
VM_RAM_MB="4096"
VM_OS_DISK_GB="30"
VM_DATA_DISK_GB="40"                # 0 = no second disk; data volumes go on the OS disk.
VM_LV_SIZES="root=6 var=6 vartmp=2 varlog=3 audit=2 home=2 swap=2"   # GB, OS-disk volumes (§5.1)
WPCONTENT_SIZE_GB="10"              # wp-content volume (plugins, themes, uploads)
DATA_SIZE_GB="auto"                 # Docker + MySQL (+ Redis queue) volume; auto = rest minus 10% headroom
VM_SUBNET="10.66.0.0/24"            # Must not overlap the LAN or another service's subnet.
VM_HOST_IP="10.66.0.1"              # Host end of the bridge (VM gateway).
VM_IP="10.66.0.10"
VM_DNS="1.1.1.1 9.9.9.9"
VM_ADMIN_USER="fsadmin"
VM_ADMIN_SSH_PUBKEY="~/.ssh/fswp_admin.pub"   # Public key: not a secret.
CIS_PROFILE="level1-server"         # level1-server | level2-server
JOURNAL_MAX_USE="1G"                # journald size cap in the VM (§5.5)

# ─────────────────────────────────────────────────────────────
#  Container resource limits   [advanced]
# ─────────────────────────────────────────────────────────────
LIMIT_WORDPRESS="1.0cpu 768m 256pids"
LIMIT_CRON="0.5cpu 384m 128pids"
LIMIT_NGINX="0.5cpu 128m 128pids"
LIMIT_WAF="0.5cpu 256m 128pids"
LIMIT_MYSQL="1.0cpu 1024m 256pids"
LIMIT_REDIS="0.25cpu 320m 64pids"   # Ignored when REDIS_ENABLED=no
LIMIT_CLOUDFLARED="0.25cpu 128m 64pids"

# ─────────────────────────────────────────────────────────────
#  Backups, updates, alerts   (restic password: credentials file)   [common]
# ─────────────────────────────────────────────────────────────
BACKUP_TIME="02:30"                 # Host-side systemd timer, local time.
BACKUP_RETENTION="7d 4w 6m"         # daily weekly monthly
BACKUP_REPO="/srv/${SERVICE_NAME}/backups"    # On the host.
BACKUP_OFFSITE_REPO="s3:https://s3.eu-central-003.backblazeb2.com/example-fswp"
                                    # REQUIRED for production. restic repository URL (s3:, b2:, sftp:),
                                    # or "none" (warning). Storage keys and password: credentials file.
MAINTENANCE_WINDOW="Sun 03:00-05:00"
ALERT_EMAIL="ops@example.com"       # Role mailbox for backup/integrity/health/vulnerability alerts.
HEALTH_INTERVAL="5m"                # How often the host runs `fswpctl health`
DISK_ALERT_PERCENT="85"             # Warning threshold for every monitored disk
SNAPSHOT_KEEP="2"                   # VM snapshots kept on the host (§9 Snapshots)

# ─────────────────────────────────────────────────────────────
#  Paths (normally left at defaults)   [advanced]
# ─────────────────────────────────────────────────────────────
BASE_DIR="/srv/${SERVICE_NAME}"     # Same path on the host (VM images, backups) and in the VM (data).
```

### 10.4 Credentials file: `services/example.secrets.env`
Shown **decrypted**, with placeholder values only. In the repository every value is encrypted. Edit it with `sops services/<name>.secrets.env`, which decrypts in your editor and re-encrypts on save.

```ini
# Empty value = filled by `fswp.sh --service <name> config init-secrets` on the admin's machine
# (before the first push). The host never generates or writes credentials.

# ── WordPress users (created at first install) ──
WP_ADMIN_USER="siteadmin"           # REQUIRED. Not "admin"/"administrator"/the domain name.
WP_ADMIN_PASSWORD=""
WP_EXTRA_USERS=""                   # Optional: "login:role:email login:role:email". Passwords generated,
                                    # users get a reset link by email.

# ── Database (user name: settings file) ──
DB_ROOT_PASSWORD=""
DB_PASSWORD=""

# ── WordPress keys and salts (all generated; changing them logs everyone out) ──
WP_AUTH_KEY=""
WP_SECURE_AUTH_KEY=""
WP_LOGGED_IN_KEY=""
WP_NONCE_KEY=""
WP_AUTH_SALT=""
WP_SECURE_AUTH_SALT=""
WP_LOGGED_IN_SALT=""
WP_NONCE_SALT=""

# ── Redis (used only when REDIS_ENABLED=yes; user name: settings file) ──
REDIS_PASSWORD=""

# ── Email (required) ──
SMTP_USER="<from your provider>"
SMTP_PASSWORD="<from your provider>"

# ── Cloudflare ──
CF_TUNNEL_TOKEN="<from Zero Trust > Tunnels>"    # REQUIRED
TURNSTILE_SECRET_KEY="<from Cloudflare > Turnstile>"   # Required when TURNSTILE_ENABLED=yes

# ── Backups ──
BACKUP_PASSWORD=""                  # restic repository password. Lose it and the backups are unreadable.
BACKUP_OFFSITE_PASSWORD=""          # Separate restic password for the off-site copy.
BACKUP_OFFSITE_ACCESS_KEY_ID="<from your storage provider>"       # S3/B2 key, scoped to this bucket only
BACKUP_OFFSITE_SECRET_ACCESS_KEY="<from your storage provider>"

# ── VM ──
VM_ADMIN_PASSWORD=""                # sudo password for VM_ADMIN_USER (CIS: sudo re-authenticates).
                                    # Stored hashed (yescrypt) in the VM. SSH stays key-only.

# ── Optional services ──
VULN_SCAN_API_TOKEN="<from wpscan.com profile>"   # Required when VULN_SCAN_PROVIDER=wpscan
CROWDSEC_ENROLL_KEY=""              # When CROWDSEC_ENABLED=yes
HEALTH_WEBHOOK=""                   # Optional: Slack/Teams incoming-webhook URL for health alerts
```

### 10.5 Validation the script performs
| Check | Example error |
|---|---|
| Required keys present and non-empty | `SITE_DOMAIN is required` |
| `SERVICE_NAME` is a valid slug, matches the file name, and is not used by another VM on this host | `SERVICE_NAME "fswp" already used by VM fswp` |
| Each key is in the right file (credentials only in `.secrets.env`; user names such as `DB_USER` and `REDIS_USER` only in `.conf`) | `DB_PASSWORD must not be in fswp.conf` |
| `.secrets.env` is SOPS-encrypted and decrypts with an available age key | `fswp.secrets.env is not encrypted` |
| On the host: no required credential is empty (the host never generates them, §10.2) | `DB_PASSWORD is empty: run 'config init-secrets' on your machine, commit, push` |
| `hosts/<hostname>.conf` exists for this host; every other interface that forwards traffic is listed in `HOST_FORWARD_ALLOW_IFACES` or confirmed | `docker0 forwards traffic but is not in HOST_FORWARD_ALLOW_IFACES` |
| Domains are valid hostnames (including every entry in `EGRESS_ALLOW_EXTRA`, no wildcards broader than one label); `SITE_ALIASES` doesn't repeat `SITE_DOMAIN`; `SITE_DOMAIN` is inside `CF_ZONE` | |
| `WP_ADMIN_USER` is not `admin`, `administrator`, or the domain name | |
| Emails look like addresses | |
| `VM_SUBNET` does not overlap the host's LAN, other services' subnets or Docker's default ranges; `VM_HOST_IP` and `VM_IP` are inside it | `VM_SUBNET 192.168.1.0/24 overlaps LAN on enp3s0` |
| Sizes: `VM_VCPUS` ≤ host CPUs; `VM_RAM_MB` leaves ≥ 2 GB for the host; volumes fit their disks; container `LIMIT_*` totals (only enabled services) fit in `VM_RAM_MB` | `VM_LV_SIZES total 33 GB > VM_OS_DISK_GB 30` |
| Email: `SMTP_PROVIDER` known; `SMTP_HOST` set when `custom`; `SMTP_FROM`, `SMTP_USER`, `SMTP_PASSWORD` present | `SMTP_PASSWORD is required (email is mandatory)` |
| Google Analytics: valid `GA_MEASUREMENT_ID` when enabled; `GA_METHOD=gtag` with `GA_CONSENT_MODE=v2` needs `CONSENT_PLUGIN` | `GA_ENABLED=yes needs CONSENT_PLUGIN (EU consent)` |
| Redis: `REDIS_ROLE` / `REDIS_IMAGE` valid; `REDIS_MAXMEMORY` below `LIMIT_REDIS` memory | |
| Cloudflare: `super-bot-fight` needs `CF_PLAN` pro or higher; `TURNSTILE_ENABLED=yes` needs both the site key and the secret key | `TURNSTILE_SITE_KEY is empty: create the widget (checklist step 4)` |
| `VULN_SCAN_PROVIDER=wpscan` needs `VULN_SCAN_API_TOKEN`; `VULN_SCAN_TIME` is after `BACKUP_TIME` | `VULN_SCAN_API_TOKEN is required for wpscan` |
| Production needs `BACKUP_OFFSITE_REPO` (or explicit `none`, which is a warning); a real repository needs its password and storage keys | `BACKUP_OFFSITE_REPO is required for production` |
| Enums and numbers in range; `SITE_PLUGINS`/`CONSENT_PLUGIN` entries are `slug@version` | |
| `SERVICE_ENVIRONMENT=production` with `WAF_MODE=detect` | **Warning only**, reminds you to switch to `block` after tuning |

### 10.6 Which settings take effect when
WordPress keeps some settings in its own database after installation, so not every change can simply be re-applied.

| Group | Applied | Re-running the script after a change |
|---|---|---|
| Service identity, network, CIS | At VM creation | Subnet/IP changes need `fswp.sh … vm --recreate` (the data disk with the database and wp-content is kept and re-attached). |
| VM sizes (`VM_VCPUS`, `VM_RAM_MB`) | On every `vm` run | Applied at the next VM restart (`vm --apply-size` restarts it inside the maintenance window). |
| Disk and volume sizes | On every `vm` run | **Grow only**, online (`qemu-img resize`, `pvresize`, `lvextend -r`). Shrinking is refused; it needs a rebuild and restore. A VM snapshot is taken first. |
| WordPress/PHP version, PHP limits and `PHP_FPM_MAX_CHILDREN`, WAF and rate limits, resource limits, email settings, GA, `EGRESS_ALLOW_EXTRA`, `WP_PLUGIN_MODE`, `WP_UNLOCK_MINUTES`, `WP_CRON_MODE` | On every `stack` run | Applied: image rebuilt or containers recreated. A `WP_VERSION` change also runs `wp core update-db` (§9 Updates). |
| `REDIS_ENABLED` / `REDIS_ROLE` | On every `stack` run | Image rebuilt (object-cache drop-in), Redis started or stopped, plugin enabled or disabled. Switching off flushes the cache; switching `queue` → `cache` is refused while jobs are queued. |
| Cloudflare edge (`CF_*`) | **By hand** (D19) | The script regenerates the checklist and marks what changed; you apply it in the dashboard; `verify` checks it. Turnstile keys are applied to WordPress on every `stack` run. |
| `SITE_DOMAIN`, `SITE_ALIASES` | On every `stack` run | Applied. A domain change also runs `wp search-replace` (backup first) and needs the Cloudflare hostname and Access application updated by hand (listed in the regenerated checklist). |
| `SITE_TITLE`, `SITE_TAGLINE`, `SITE_LANGUAGE`, `SITE_TIMEZONE`, `SITE_PERMALINKS`, `SITE_SEARCH_INDEXING`, `SITE_REGISTRATION`, `SITE_COMMENTS`, `SITE_THEME`, `SITE_PLUGINS`, `CONSENT_PLUGIN` | **First install only** | Ignored afterwards, because editors may have changed them in wp-admin. `fswpctl site-sync` re-applies them, after showing what will change. |
| `WP_ADMIN_PASSWORD`, `WP_EXTRA_USERS` | **First install only** | Users can change their passwords in WordPress. To reset the admin password from the repository: `fswp.sh --service <name> secrets rotate wp-admin` on your machine (new value in the encrypted file), commit, push; the next `stack` run on the host sets it in WordPress. |
| `DB_PASSWORD`, `DB_ROOT_PASSWORD`, `REDIS_PASSWORD` | On every `stack` run | **Rotation is two steps.** (1) On your machine: `fswp.sh --service <name> secrets rotate db` (or `redis`) writes a new value into the encrypted file; commit, push. (2) On the host, the next `stack` run sees the value differs from what is deployed, changes it in MySQL/Redis using the old value still held in the VM, then restarts the clients. If step 2 fails halfway, the old value stays valid and the run stops. |
| SMTP login, Cloudflare tokens, Turnstile secret | On every `stack` run | Applied: new secret file, container restarted. |
| `VULN_SCAN_*`, `VULN_SCAN_API_TOKEN` | On every `host` run | Applied (host timer and its token file rewritten). |
| WordPress salts | On every `stack` run | Applied; logs everyone out. |
| `BACKUP_PASSWORD` | At first backup | `secrets rotate backup` on your machine, commit, push; the next `host` run adds the new restic key and then removes the old one. |
| Backups (including off-site), alerts, `HEALTH_*`, `DISK_ALERT_PERCENT`, `SNAPSHOT_KEEP`, maintenance window | On every `host` run | Applied (systemd timers rewritten). |
| `JOURNAL_MAX_USE` | On every `harden` run | Applied to journald in the VM. |

### 10.7 Where the values end up
- **Host:** libvirt network and domain XML, preseed file, the service's entries in the shared host nftables table (§4.3), backup timer. The restic password goes into a 0400 root-only file used by the timer. The host's own age key decrypts the credentials file during the run (§11.2).
- **VM:** VM nftables, sshd allow-rule, CIS tool config, rootless Docker `daemon.json`, the hashed admin password.
- **Stack:** a generated `.env` with **non-secret** values only (read by `compose.yaml`, also sets `COMPOSE_PROFILES`). Credentials go over SSH into `/srv/<SERVICE_NAME>/secrets/` in the VM (0400, owned by the container's mapped uid) and are mounted as **Compose secrets**. Templates for nginx, WAF, PHP and Redis ACL are rendered from the settings.
- WordPress first-install commands (`wp core install`, `wp option update`, `wp user create`, `wp plugin install …`) run in the `wpcli` container.
- A copy of the settings file used (credentials excluded), its checksum and the **git commit** deployed are stored in the VM at `/srv/<SERVICE_NAME>/deployed.conf`. `fswpctl status` shows whether the running stack matches the repository.

## 11. Source control (git)

### 11.1 What goes in the repository
| In git | Not in git (`.gitignore`) |
|---|---|
| Scripts (`fswp.sh`, `fswpctl`, `lib/`), all templates, `compose.yaml`, Dockerfile, mu-plugins, nginx/WAF/Redis configs, the Cloudflare checklist template | VM disk images (`*.qcow2`), installer ISOs, rendered files (`build/`) |
| `services/<name>.conf` for every service | Decrypted secrets (`*.dec`, anything under `secrets/`), generated `.env` |
| `services/<name>.secrets.env` **encrypted** | age private keys, SSH private keys |
| `PLAN.md`, `README.md`, `CHANGELOG.md`, `cis-exceptions.md` | Backups, database dumps, WordPress content (uploads, installed plugins) |
| Pinned versions: image digests, WordPress, wp-cli, plugin versions | Logs, CIS/lynis reports (kept on the host, under `BASE_DIR`) |

Content created in WordPress (posts, uploads, plugins installed from the dashboard) lives in the VM and in backups, not in git. The nightly backup also saves `wp plugin list` and `wp theme list` as JSON, so there is a record of what was installed.

### 11.2 Encryption of credentials
- **SOPS + age.** `.sops.yaml` at the repository root says that every `services/*.secrets.env` is encrypted to a list of **age public keys**. Today there are three (D16):

  | Key | Private part lives | Used for |
  |---|---|---|
  | Admin key | Your machine, `~/.config/sops/age/keys.txt` | Editing credentials, `config init-secrets`, `secrets rotate` |
  | **Host key** | The host, `/root/.config/sops/age/keys.txt`, mode 0400, root only | Decrypting during `fswp.sh` deploys. The host never encrypts or writes credentials (§10.2). |
  | Recovery key | Only in your password vault | Decrypting if both other keys are lost |

- **The host is therefore a trusted machine.** Anyone with root on the host can read every service's credentials. That is why the host needs **full-disk encryption** (LUKS, unlocked at boot) and the hardening in §4.6. Giving the host its own key, rather than a copy of yours, means it can be revoked on its own: remove it from `.sops.yaml`, `sops updatekeys`, and rotate the credentials.
- Private keys never go into the repository.
- Test the recovery key once after setup: decrypt a secrets file on a clean machine using only the key from the vault.
- Adding or removing an admin later: update `.sops.yaml`, run `sops updatekeys` on every secrets file, commit. Removing someone should also mean rotating the credentials they could read.

### 11.3 Guard rails (pre-commit hooks locally, the same checks in GitHub Actions)
- **gitleaks**: blocks commits containing anything that looks like a password, token or key.
- A check that every `*.secrets.env` is SOPS-encrypted.
- `fswp.sh --service <name> config check` on every changed service file.
- `shellcheck` + `shfmt` (scripts), `hadolint` (Dockerfile), `yamllint` and `docker compose config -q` (compose), Trivy config scan (Dockerfile/compose misconfigurations).

### 11.4 Workflow
- `main` is protected and always deployable. Changes go through a short-lived branch and a pull request. With one admin there is no second reviewer, so the protection is: CI must pass, no force-push, no deleting `main`.
- Script releases are tagged `vX.Y.Z` and noted in `CHANGELOG.md`.
- **Deploys come from committed code:** the script refuses to deploy with uncommitted changes (`--allow-dirty` only for test VMs) and records the commit hash in the VM (§10.7).
- **Renovate** (GitHub app) opens pull requests when pinned **image digests, wp-cli or GitHub Actions** have updates. Nothing merges automatically.
- **WordPress core and plugin versions** are not tracked by Renovate (it has no built-in source for wordpress.org). Instead `fswpctl update --check` asks the wordpress.org API for newer versions of `WP_VERSION`, the installed plugins and themes, and lists them; core changes go through a normal pull request that bumps `WP_VERSION`, plugin updates through `fswpctl plugins update` (§8). Pinned versions in `SITE_PLUGINS` only matter at first install.

### 11.5 GitHub setup (D15)
- **Private** repository. Branch ruleset on `main`: require pull request, require the CI workflow to pass, block force-pushes and deletion.
- **GitHub Actions** workflow on every pull request and push to `main`: gitleaks on the full history, "secrets files are encrypted" check, `config check` for every service (with credential checks skipped, since CI has no age key), shellcheck, shfmt, hadolint, yamllint, `docker compose config`, Trivy config scan.
  - The workflow has `permissions: contents: read` only. Third-party actions are pinned to a commit SHA, not a tag.
  - **CI never decrypts credentials and never deploys.** It has no age key, no SSH key and no Cloudflare token. GitHub can't reach the host or VM anyway.
- **Deploying:** on the host, `git pull` from GitHub using a **read-only deploy key** for this repository only, then run `fswp.sh`. The host only fetches from GitHub; it never pushes.
- Enable Dependabot security alerts. GitHub's secret scanning with push protection is a **paid add-on for private repositories**, so **gitleaks (pre-commit and CI) is the real control**; turn GitHub's scanning on only as an extra net if the plan includes it.
- Turn on two-factor authentication for the GitHub account that owns the repository.

## 12. Script structure (for when we write it)

```
fswp/                         # git repository root
  README.md  CHANGELOG.md  PLAN.md
  .gitignore  .sops.yaml  .pre-commit-config.yaml  renovate.json
  .github/workflows/ci.yml    # checks only; never decrypts or deploys (§11.5)
  fswp.sh                     # fswp.sh --service <name> preflight | config check|show|init-secrets | secrets rotate <what> | cloudflare-checklist | host | vm | harden | docker | stack | verify | all
                              # (init-secrets and secrets rotate run on the admin's machine only, §10.2)
  fswpctl                     # day-2 operations on the host (same list as §9 "Ops")
  services/
    minimal.conf              # only the keys without safe defaults (§10.3)
    example.conf              # documented template with every key (§10.3)
    example.secrets.env       # encrypted template with placeholder values (§10.4)
    fswp.conf                 # one pair per real service
    fswp.secrets.env          # encrypted
  hosts/
    <hostname>.conf           # host-level settings: HOST_WAN_IF, HOST_FORWARD_ALLOW_IFACES (§10.1)
  lib/                        # config parser/validator, sops helpers, log, run-on-vm (ssh), idempotency helpers
  host/
    libvirt-net.xml.tmpl  nftables.nft.tmpl  host-fw.nft.tmpl  preseed.cfg.tmpl
    backup.sh  vulnscan.sh  health.sh   # host-side timers: backup pull + off-site copy, WPScan, health (§9)
    build-images.sh           # podman build/pull + trivy scan + save to the VM (§7.1)
  vm/
    nftables.nft.tmpl  sshd_config.d/  delegate.conf
    fswp-export  fswp-export-ssh   # restricted backup/inventory export for the fsops user (§5.2)
    cis/                      # debian-cis config + cis-exceptions.md
  stack/
    compose.yaml              # optional services behind profiles: redis, crowdsec, tools
    wordpress/                # multi-stage Dockerfile → fswp/wordpress + fswp/nginx (§7.3), wp-config.php, php.ini, fpm-pool.conf
      mu-plugins/             # fswp-smtp.php, fswp-analytics.php, fswp-hardening.php, fswp-turnstile.php
      imagemagick-policy.xml  # disables risky coders (§7.3)
    nginx/default.conf.tmpl   # copied into the fswp/nginx image
    waf/                      # CRS overrides, WordPress plugin, real-IP, rate limits
    redis/                    # redis.conf.tmpl, users.acl.tmpl
    egress-proxy/             # Dockerfile (Squid), squid.conf.tmpl with the domain allow-list (§7.12)
    smtp-forward/             # nginx stream config for the SMTP pass-through (§7.9)
    trivy-ignore.yaml         # accepted scan findings, each with a reason and expiry date
    cloudflare/               # checklist.md.tmpl: hand-applied edge setup (tunnel, Access, Turnstile, WAF rules)
    smtp-presets.conf         # host/port/encryption per SMTP_PROVIDER
  tests/                      # the verify-phase checks (§13)
```

Principles: **idempotent** (re-running a phase converges, it does not duplicate), `--dry-run` for every phase, `set -euo pipefail`, every download checksum/signature-verified, credentials generated with `openssl rand` and stored only in the encrypted file, never echoed, never committed in plain text. All work on the VM is done from the host over SSH, which matches the allowed traffic direction.

## 13. Verification (definition of done)

| # | Check | Expected |
|---|---|---|
| V1 | From VM: `nc -zw3 10.66.0.1 22`, `ping 10.66.0.1`, connect to a LAN IP | All fail; host nftables counter for `fswp-vm2host` increases |
| V2 | From VM: `curl -sI https://deb.debian.org` | 200 |
| V3 | From host: `ssh fsadmin@10.66.0.10` | Works |
| V4 | From any other LAN machine: SSH to the VM | Fails |
| V5 | In VM: `ss -tlnup` | Only sshd on 10.66.0.10:22 |
| V6 | `docker info` (as wpsvc) | `rootless`, `seccomp`, cgroup v2; root `docker.service` inactive |
| V7 | `docker inspect` every container | `ReadonlyRootfs=true`, `CapDrop=[ALL]`, non-root `User`, no published ports |
| V8 | `docker exec <c> touch /probe` in each container | "Read-only file system" |
| V9 | Install a plugin from wp-admin (unlocked) | Succeeds; files appear in the VM at `/srv/fswp/wp-content/plugins/`, owned by 100032 |
| V10 | Same while locked | Fails cleanly |
| V11 | `curl "https://<site>/?id=1'%20OR%201=1--"` (blocking mode) | 403; WAF log shows the **real client IP** |
| V12 | `https://<site>/wp-admin` from a fresh browser | Cloudflare Access login appears first |
| V13 | CIS audit (debian-cis) + `lynis` | All Level 1 Server items pass except the documented exceptions in §5.4 |
| V14 | Backup + restore into a scratch project | Site loads with the same content |
| V15 | Reboot host | VM autostarts; stack comes up healthy with nobody logged in |
| V16 | `config check` with a typo'd key, an overlapping subnet, a password in the `.conf` file and an unencrypted secrets file | Four clear errors; nothing is changed on the host |
| V17 | Deploy a second service from a second settings/credentials pair | Both sites run; the two VMs cannot reach each other |
| V18 | Site title, language, timezone, admin user and email in wp-admin | Match the configuration after first install |
| V19 | WordPress "lost password" email to the admin address | Arrives through the configured provider; SPF/DKIM/DMARC for `SMTP_FROM` reported |
| V20 | Change `VM_RAM_MB` and `WPCONTENT_SIZE_GB`, run `vm --apply-size` | New RAM after restart; larger wp-content volume; site data unchanged |
| V21 | `REDIS_ENABLED=yes`: `wp redis status` | Connected. With `no`: no redis container, site works |
| V22 | Redis ACL: connect as `default`; run `CONFIG GET *` as the WordPress user | Both refused |
| V23 | Schedule a test WP-Cron event with no site traffic | Runs within `WP_CRON_INTERVAL` via the `cron` worker; `DISABLE_WP_CRON` is true |
| V24 | `GA_ENABLED=yes`: load a page in a headless browser, before and after accepting cookies; then as logged-in admin | No GA request before consent; GA request with the right ID after; none for the admin. With `no`: no tag at all |
| V25 | 30 rapid requests to `/?s=test` from a test container on the edge network | `429` after the configured limit |
| V26 | Anonymous `/?author=1` and `/wp-json/wp/v2/users` | Blocked (403/404), no user names leaked |
| V27 | `verify` edge checks after applying the checklist by hand: `/wp-admin` → Access, `xmlrpc.php` blocked at the edge, Turnstile on the login page, HSTS header, edge rate limit on repeated logins | All pass; anything not checkable from outside is listed for a manual tick |
| V28 | `gitleaks detect` on the full history; every `*.secrets.env` encrypted; `deployed.conf` commit = `git rev-parse HEAD` | Clean; encrypted; match |
| V29 | Install an old plugin version with a known vulnerability on a test service; run `fswpctl vulnscan` | Report lists it with the fixed-in version; alert email arrives; the WPScan token is not anywhere in the VM |
| V30 | Open a pull request containing a fake token and an unencrypted secrets file | GitHub Actions fails, and the branch ruleset blocks the merge |
| V31 | Decrypt a secrets file on a clean machine using only the recovery key from the password vault | Works |
| V32 | Anonymous POST to `/wp-admin/admin-ajax.php` (e.g. a theme's public AJAX action) through Cloudflare; then anonymous GET `/wp-admin/` | AJAX answers normally (no Access login page); `/wp-admin/` still goes to the Access login |
| V33 | Leave `DB_PASSWORD` empty in the encrypted file, push, run `stack` on the host; then `config init-secrets` on the admin machine, push, run again | First run stops with the "run init-secrets" error and changes nothing; second run deploys |
| V34 | Nightly backup timer runs with nobody logged in; then `ssh fsops@<vm> id` and `ssh fsops@<vm> bash` from the host, and the same key from another machine | Backup succeeds without any password prompt; the other commands are refused and logged; the key is rejected from anywhere but the host |
| V35 | Change `WP_VERSION`, rebuild, deploy; fetch `/wp-includes/js/jquery/jquery.min.js?ver=…` and compare with the PHP-reported version | `fswp/wordpress` and `fswp/nginx` carry the same tag; nginx serves the new core's files |
| V36 | Submit the comment form with a valid Turnstile token, then with a forged token; then block `challenges.cloudflare.com` and try again | Valid token accepted; forged rejected; blocked verification rejects the form (fail closed) and logs it |
| V37 | Upload an image in wp-admin and open it on the public site | Served by nginx (200); file in the VM is 0640, owner/group 100032; nothing world-readable under `wp-content` |
| V38 | Stop `cloudflared` for longer than the monitor interval | External monitor alert arrives at `ALERT_EMAIL` |
| V39 | On the host: add a dummy bridge not in `HOST_FORWARD_ALLOW_IFACES` and route through it; check an interface that is listed; check VM internet access | Unlisted traffic dropped and logged as `fswp-fwd-drop`; listed interface works; VM still reaches the internet (V2) |
| V40 | From the `wordpress` container: `curl https://api.wordpress.org/`, `curl https://example.org/`, `curl --noproxy '*' https://api.wordpress.org/`, and a TCP connection to port 25 anywhere | First works via the proxy; second gets `403` from the proxy and is logged; the direct ones fail (no route) |
| V41 | `fswpctl plugins unlock --minutes 2`; wait 3 minutes | Plugins are read-only again; relock and the checksum run are in the journal |
| V42 | `fswpctl plugins update <slug>` on a plugin with an older version installed | Backup taken, plugin updated, checksums verified, relocked, health OK |
| V43 | Bump `WP_VERSION` on a test service, deploy | `wp core update-db` ran; `fswpctl update` printed the restore command first; site works |
| V44 | Restore last night's backup **from the off-site copy** into a scratch project on a different machine | Site loads with the same content |
| V45 | Fill a test volume above `DISK_ALERT_PERCENT`; stop a container; let it recover | One warning email (and webhook if set) per state change; recovery email; no repeats while the state is unchanged |
| V46 | `fswpctl snapshot`, change a file in the VM, `fswpctl snapshot restore <date>` | VM boots (Secure Boot still on) with the file as it was |
| V47 | Log in to wp-admin through Access with `WP_2FA_REQUIRED=auto`; switch `CF_ACCESS_ADMIN=no` | No WordPress 2FA prompt with Access on; administrators must enrol in 2FA with Access off |
| V48 | Upload a PDF renamed to `.jpg` and a crafted `.svg`; check a fresh site's Settings > Discussion and General | Upload rejected or not processed by ImageMagick; comments and registration are off |
| V49 | Run preflight on a host with an unencrypted `/srv`, password SSH enabled, or no inbound firewall | Preflight stops and names each failed requirement (§4.6) |

## 14. Risks and open points

1. **File ownership in rootless mode** (§6.4): the scheme is now defined (owner 33, group 33, nginx via `group_add`, `umask 0027`), but it depends on rootless uid/gid mapping behaving exactly as expected. Prototype it before building the rest (V9, V37).
2. **ModSecurity image in read-only mode**: the OWASP image renders config templates at startup. It needs the tmpfs mounts listed in §7.2. Check this on the exact pinned version.
3. **CIS benchmark for Debian 13**: if it isn't published yet, use the Debian 12 benchmark and note the differences.
4. **Writable plugins** remain the main attack surface. §8 reduces the risk but cannot remove it, because the requirement itself is "PHP may install code".
5. **Host firewall managers** (firewalld/ufw/Docker on the host) can conflict with the shared `fswp` nftables table, and its forward chain now defaults to drop (§4.3). Preflight detects other forwarding users and stops until they are listed in `HOST_FORWARD_ALLOW_IFACES`.
6. **Losing the age keys** makes every credentials file unreadable. The offline recovery key (§11.2) is mandatory, not optional.
7. **Google Analytics and GDPR**: the consent banner must actually hold GA back until the visitor accepts. V24 tests this, but the cookie-policy text and consent records are the site owner's responsibility.
8. **Cloudflare plan limits**: the Free plan has few custom and rate-limit rules. Layer 4 (nginx) covers what the edge can't on Free.
9. **Redis in `queue` role** holds jobs that are not in the database backup. Jobs lost in a VM failure need to be re-triggered by the plugin that created them.
10. **WPScan free quota** may not cover every plugin every day on a site with many plugins. §7.11 spreads the checks out, but a large site may need a paid plan.
11. **Single admin:** with one person holding the key and approving changes, the recovery key in the password vault is the only fallback. Keep the vault itself protected with 2FA.
12. **Hand-configured Cloudflare can drift** from the checklist: settings changed in the dashboard are not in git. Re-run `verify` after any dashboard change, and update the template when a change should apply to every service.
13. **Host compromise exposes every credential.** The host holds an age key that decrypts all services' credentials (§11.2). Full-disk encryption and host hardening (§4.6) are required, not optional.
14. **The egress allow-list will break some plugins at first.** A plugin that calls its own API (licence checks, payment gateways, social feeds) fails until its domain is added to `EGRESS_ALLOW_EXTRA`. The proxy log and the health check show exactly which domain was refused, so the fix is quick, but expect it after each new plugin.

## 15. Build order

All questions answered on 2026-12-08 (see D1–D19 in §2), and the review findings in [REVIEW.md](REVIEW.md) are folded in. The plan is ready for writing the script.

Suggested build order, so the riskiest parts are proven first:
1. Repository skeleton on GitHub: `.gitignore`, `.sops.yaml`, pre-commit and CI checks, `services/example.*`, settings parser and `config check`.
2. Host phase: host hardening checks (§4.6), bridge, nftables, VM creation with the preseed install; prove V1–V5, V39, V49.
3. CIS hardening and rootless Docker; prove V6, V13.
4. Image builds on the host (§7.1), then the stack without Redis: prove the `wp-content` ownership scheme (risk 1), read-only containers, the egress proxy and SMTP forwarder (V40), plugin lock/unlock and updates, email.
5. WAF layers, Cloudflare checklist, Redis, cron worker, Google Analytics, backups with off-site copy, health checks, snapshots, WPScan; the remaining checks.
6. Rehearse the incident runbook (§16) once on a test service.

## 16. Incident runbook: "the site may be compromised"
Signs: a WPScan alert for a plugin that is being exploited, unexpected files in the integrity or change-log reports, egress-proxy denials to strange domains, defaced pages, or a report from outside. Follow the steps in order; each one is safe to run even if the alarm turns out to be false.

1. **Take the site offline:** `fswpctl incident isolate`. This stops `cloudflared` (visitors see a Cloudflare error page) and the `cron` worker. Nothing else changes, so the evidence stays intact.
2. **Preserve evidence:** `fswpctl snapshot` (cold copy of the VM, §9) and `fswpctl incident collect`, which saves to the host: container logs, WAF audit log, egress-proxy log, auditd log, AIDE and checksum reports, the plugin/theme inventory, and a list of files in `wp-content` changed in the last 14 days.
3. **Find the last clean backup:** compare backup inventories with the change log; the first backup *before* the first suspicious change is the restore point. Look at the off-site copy if the host itself is in doubt.
4. **Rotate every credential** on your machine: `fswp.sh --service <name> secrets rotate all` (database, Redis, WordPress admin and salts, which logs everyone out), plus by hand: SMTP password, Turnstile secret, tunnel token (Cloudflare dashboard), WPScan token. Commit, push.
5. **Rebuild, don't clean:** `fswp.sh --service <name> vm --recreate` builds a fresh VM from scratch, then `fswpctl restore <backup>` restores the database and `wp-content` from the clean backup. Remove or update the plugin that let the attacker in before going live.
6. **Check before going live:** `fswp.sh --service <name> verify`, `fswpctl vulnscan`, and a look at the Cloudflare Access logs for logins you don't recognise.
7. **Go live:** `fswpctl incident restore` starts `cloudflared` again.
8. **Afterwards:** write down what happened, when, and what was changed. If personal data may have been accessed (for example user accounts or form submissions), the GDPR 72-hour notification clock started when you found out: tell the person responsible for data protection straight away.

## 17. Glossary
| Term | Meaning here |
|---|---|
| **age** | A small file-encryption tool. Each person or machine has a key pair; files are encrypted to the public keys and opened with a private key. |
| **AIDE** | File-integrity checker in the VM: records file fingerprints and reports changes. |
| **Cloudflare Access** | Cloudflare's login gate in front of chosen paths (here the WordPress admin). Visitors must prove who they are (email code or SSO) before the request reaches the site. |
| **Cloudflare Tunnel (cloudflared)** | A program in the VM that opens an *outbound* connection to Cloudflare; visitor traffic comes back down that connection, so no inbound port is opened. |
| **CIS benchmark** | A published checklist of security settings for an operating system. "Level 1 Server" is the baseline profile. |
| **Compose profile** | A label on an optional service in `compose.yaml`; the service starts only when its profile is enabled. |
| **CRS (OWASP Core Rule Set)** | The standard set of attack-detection rules that ModSecurity uses. |
| **Egress proxy** | A container that makes outbound web requests on behalf of WordPress and refuses any domain not on the allow-list. |
| **Mapped uid** | In rootless Docker, user 33 inside a container is a different, unprivileged user (here 100032) on the VM. |
| **ModSecurity** | A web application firewall module for nginx that inspects requests against the CRS rules. |
| **mu-plugin** | "Must-use" WordPress plugin: always active, cannot be switched off from the dashboard. Ours are baked into the image. |
| **nftables** | Linux's firewall. Used on the host (VM isolation) and in the VM (allow-lists). |
| **NTS** | Network Time Security: time synchronisation that can't be spoofed. |
| **Preseed** | An answer file that lets the Debian installer run unattended. |
| **restic** | Backup tool that encrypts and deduplicates; used for the local and the off-site backup copies. |
| **Rootless Docker** | Docker running as an ordinary user (`wpsvc`) instead of root, so an escape from a container lands in an unprivileged account. |
| **SOPS** | Tool that encrypts the values in a settings file (with age keys) while leaving the key names readable. |
| **Trivy** | Scanner that checks container images for known vulnerabilities. |
| **Turnstile** | Cloudflare's CAPTCHA replacement, used on login, comment and registration forms. |
| **WAF** | Web application firewall: filters malicious web requests. |
| **WP-Cron** | WordPress's scheduler for background tasks; here run by a dedicated worker instead of visitors' page loads. |
