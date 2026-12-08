# FSWordPress

One hardened Debian VM per WordPress site, behind Cloudflare. The full design is in
[PLAN.md](PLAN.md); the review that shaped it is in [REVIEW.md](REVIEW.md).

- **`fswp.sh`** builds and deploys a service (a site): host network and firewall, the VM, CIS hardening,
  rootless Docker, the container stack, and the checks.
- **`fswpctl`** is for day-to-day work on a running service: health, backups, plugin updates, restores, incidents.
- Each service is two files in `services/`: `<name>.conf` (settings, plain text) and
  `<name>.secrets.env` (credentials, encrypted with SOPS + age). Nothing site-specific lives in the scripts.

## What runs where

| Where | What | Needs |
|---|---|---|
| **Your machine** | edit settings, `config init-secrets`, `secrets rotate`, `cloudflare-checklist`, `images pin`, commit + push | git, sops, age, jq, podman or docker (for `images pin`) |
| **Host** (physical Debian 13 server, root) | `fswp.sh` phases, `fswpctl`, the backup/health/WPScan timers | see PLAN.md §4.1: qemu/libvirt, nftables, sops, podman, trivy, restic, msmtp, xorriso, cpio, jq |
| **VM** | the containers; scripts in `vm/` are pushed and run by the host | nothing to install by hand |
| **GitHub Actions** | checks only (`.github/workflows/ci.yml`); never decrypts or deploys | nothing |

## One-time setup

### 1. Keys (PLAN.md §11.2)
Three age keys can decrypt the credentials:

```bash
age-keygen -o ~/.config/sops/age/keys.txt
```
That is your **admin key**. Do the same on the host as root (`/root/.config/sops/age/keys.txt`, mode 0400): the **host key**.
Make a third one for **recovery** and keep only its private part in your password vault. Put the three
**public** keys (the `age1...` lines) into `.sops.yaml` in place of the placeholders, and commit.

Test the recovery key once: on a clean machine, `SOPS_AGE_KEY_FILE=recovery.txt sops --decrypt services/<name>.secrets.env`.

### 2. The host
- Debian 13 with full-disk encryption (LUKS), SSH keys only, unattended security updates (PLAN.md §4.6).
- Clone this repository with a **read-only deploy key**, for example to `/opt/fswp`.
- Copy `hosts/example-host.conf` to `hosts/$(hostname -s).conf` and fill it in (commit it).

### 3. Pin versions
On your machine: `./fswp.sh --service <name> images pin`. This resolves image digests and download
checksums into `stack/images.lock`. Review the diff and commit it. Repeat when you want newer versions.

## A new site

On **your machine**:
```bash
cp services/minimal.conf services/shop.conf          # edit it; SERVICE_NAME="shop"
./fswp.sh --service shop config init-secrets           # creates + encrypts services/shop.secrets.env
./fswp.sh --service shop cloudflare-checklist          # build/shop/cloudflare-checklist.md: do steps 1-7 by hand
sops services/shop.secrets.env                         # paste tunnel token, SMTP login, Turnstile secret, WPScan token
./fswp.sh --service shop config check                  # settings + credentials
git add services/shop.* && git commit -m "Add shop" && git push
```

On the **host** (as root):
```bash
cd /opt/fswp && git pull
./fswp.sh --service shop preflight     # host requirements (§4.6); fix anything it reports
./fswp.sh --service shop all           # host, vm, harden, docker, stack, verify (30-60 minutes)
```
`all` runs the phases in order; each can also be run alone (`./fswp.sh --help`). `--dry-run` prints what
would change. Deploys refuse uncommitted changes (`--allow-dirty` only for test VMs).

## Day to day

```bash
./fswpctl --service shop status
./fswpctl --service shop health
./fswpctl --service shop plugins unlock --minutes 30    # then install the plugin in wp-admin; relocks by itself
./fswpctl --service shop plugins update akismet          # backup, update, checksum check, relock
./fswpctl --service shop update --check                  # newer WordPress / plugins?
./fswpctl --service shop backup
./fswpctl --service shop restore                          # latest backup; or a snapshot id
./fswpctl --service shop incident isolate                 # PLAN.md §16
./fswpctl --help
```
Changing a setting: edit `services/shop.conf`, commit, push, then on the host `./fswp.sh --service shop stack`
(or the phase listed in PLAN.md §10.6). Changing a password: `./fswp.sh --service shop secrets rotate db` on your
machine, commit, push, `stack` on the host.

## Layout

```
fswp.sh  fswpctl            entry points
lib/                        settings schema, parser/validator, rendering, SSH helpers
host/                       fswp.sh phases + host templates (libvirt, nftables, preseed, systemd)
vm/                         scripts and templates that run inside the VM
stack/                      compose.yaml, image Dockerfiles, nginx/WAF/proxy/Redis configs,
                            Cloudflare checklist template, versions.conf, images.lock
services/  hosts/           settings per service / per host
tests/                      config-tests.sh, compose-check.sh (run in CI)
```

## Tests and what has been verified

| Check | Status |
|---|---|
| `tests/config-tests.sh`: parser, validation rules, derived values, credentials workflow (with a sops stand-in), all templates render | runs locally and in CI |
| `tests/compose-check.sh`: compose file valid with a generated `.env`; plugin lock follows the setting | runs locally and in CI |
| Host and VM nftables rulesets | syntax-checked with `nft -c` |
| shellcheck (all scripts), `php -l` (wp-config.php, mu-plugins), hadolint (all Dockerfiles) | clean |
| Everything that needs a real host and VM (install, hardening, containers, Cloudflare) | **not yet run**: do it on a test host with a throwaway service first (`fswp.sh ... all`, then `verify`). Expect fixes in the first run, especially in the areas listed in PLAN.md §14 risks 1-3. |

## Implementation notes (differences from PLAN.md)
- `SERVICE_NAME` is at most **12** characters (it becomes the bridge name `br-<name>`, and Linux interface names are limited to 15).
- `VM_ADMIN_SSH_PUBKEY` holds the public key **text**, not a path, so it works on your machine and the host alike.
- WordPress settings reach the containers as a JSON file (`wp-settings.json`, built with `jq`) instead of
  environment variables, so titles with quotes, apostrophes or `$` are safe.
- The credentials template is `services/example.secrets.env.template` (plain placeholders, never real values);
  real `*.secrets.env` files must be encrypted.
- Host settings gained `HOST_FORWARD_IGNORE_IFACES`, `HOST_ADMIN_NET` and `HOST_MANAGE_FIREWALL` (preflight / §4.6).
- PHP-FPM uses `pm = ondemand` (simpler limits than `dynamic`, same `max_children` rule).
- `vm/cis/exceptions.list` ships empty: debian-cis check names must be confirmed on a test VM (see `vm/cis/cis-exceptions.md`).
- Tool versions in `.pre-commit-config.yaml` and the CI workflow were current when written; Renovate keeps them updated.
