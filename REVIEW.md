# FSWordPress: review of PLAN.md

Reviewed 2026-12-08 against the plan as it stood after decisions D1–D19.
Each item has a number so it can be referred to; the "Status" column tracks whether it has been folded into PLAN.md, and where.

Priority: **A** = would break as written, fix before building · **B** = security gap · **C** = operations gap · **D** = settings file · **E** = document quality.

## A. Things that would break as written

| # | Issue | Where | Recommendation | Status |
|---|---|---|---|---|
| A1 | **Cloudflare Access on `/wp-admin*` blocks `admin-ajax.php` for visitors.** Themes and plugins (contact forms, search, "load more") call `/wp-admin/admin-ajax.php` from the public site. Anonymous calls would get an Access login page and the feature breaks silently. | §7.5 step 3, §13 | Add a **bypass policy** for `/wp-admin/admin-ajax.php` (and `/wp-admin/admin-post.php` if used) to the checklist. Add a verify check that an anonymous AJAX call still works. | **done** (§7.5 step 3, `CF_ACCESS_BYPASS_PATHS`, V32) |
| A2 | **The host can't push generated credentials back.** §10.2 says empty credentials are generated and written back into the encrypted file; §11.5 says the host only fetches from GitHub with a read-only key. Both can't be true. | §10.2, §11.5 | Generate credentials on the admin's machine with `fswp.sh --service <name> config init-secrets` **before** the first push. The host refuses to deploy if a required credential is empty. Host stays read-only. | **done** (§10.2, §10.4, §10.6, §12, V33) |
| A3 | **Who holds the age key?** §11.2 puts the private key on "each admin's own machine", but `fswp.sh` runs on the host and must decrypt. | §11.2, §11.5 | State plainly: the host holds an age private key (root-only, 0400) and is therefore a trusted machine with **full-disk encryption**. Alternative (running `fswp.sh` from the laptop over SSH) complicates everything. | **done** (§2 D16, §4.6, §10.7, §11.2, risk 13) |
| A4 | **Automated backups vs. CIS sudo.** The backup timer runs `ssh fsadmin@vm sudo -u wpsvc docker exec …`, but CIS requires sudo to ask for a password, and a timer can't type one. | §5.2, §5.4, §9 | Separate `fsops` account on the VM: SSH **forced-command** key, one `NOPASSWD` sudoers line for a single script (`fswp-backup-export`) that runs as `wpsvc`. Record as a CIS exception. | **done** (§5.2, §5.4, §5.5, §7.11, §9, §12, V34) |
| A5 | **nginx has no WordPress core to serve.** §7.4 says nginx serves static files from "a read-only copy of core", but `nginx:alpine` doesn't contain WordPress. A named volume won't work: Docker fills it once, so a core upgrade never reaches nginx. | §7.2, §7.4 | Second custom image `fswp/nginx`, built in the same multi-stage Dockerfile with `COPY --from=` the WordPress core. Both images update together. | **done** (§7.2, §7.3, §7.4, §12, V35) |
| A6 | **Turnstile needs an outbound call that is blocked.** Verifying a Turnstile token means PHP calling `https://challenges.cloudflare.com/turnstile/v0/siteverify`. Also nothing in the plan says what implements Turnstile in WordPress. | §5.5, §7.3, §7.5 | Add `challenges.cloudflare.com` to `WP_ACCESSIBLE_HOSTS` and the VM egress rules. Name the implementation: the `fswp-hardening.php` mu-plugin, or a named plugin in `SITE_PLUGINS`. | **done** (§5.5, §7.3, §7.4, §10.3, V36) |
| A7 | **nginx can't read `wp-content` as planned.** Files are `100032:100032` mode 0750; nginx runs as 100100 and is not in that group. | §6.4 | `group_add: ["33"]` on the nginx (and waf, if it ever serves files) container: container gid 33 maps to 100032 in the VM. | **done** (§6.4, §7.2, risk 1, V37) |
| A8 | **Cloudflare Health Checks are not on the Free plan.** §9 relies on them. | §9 | Make an external monitor or Uptime Kuma on the host the default; Cloudflare health checks only if the plan is upgraded. | **done** (§7.5 step 6, §9, V38) |
| A9 | **Host forward chain is too open.** `policy accept` and only `br-fswp` is filtered; with `ip_forward=1` global, any other forwarding through the host is waved through by this table. | §4.3 | `policy drop` with explicit accepts for the `br-fswp` flows. Preflight detects existing forwarding users (e.g. host Docker) and adds accepts for them before applying. | **done** (§4.3, §10.1 (`hosts/<hostname>.conf`), §10.5, §12, risk 5, V39) |

## B. Security gaps

| # | Issue | Where | Recommendation | Status |
|---|---|---|---|---|
| B10 | **"443 to anywhere" is not an allow-list.** HTTPS is allowed to any host for apt, Docker Hub, WordPress.org, Cloudflare; container egress inherits that. IPs of those services change, so nftables can't narrow it. | §5.5 | **Egress proxy container** (tinyproxy/squid) with a *domain* allow-list as the only member of the `egress` network. WordPress and cron use `WP_PROXY_HOST` and become fully internal. SMTP stays a direct nft rule to `SMTP_HOST` (PHPMailer can't use an HTTP proxy). Biggest remaining security gain. | **done** (§3, §7.2, §7.3, §7.9, new §7.12, §9, V40, risk 14) |
| B11 | **Three login factors.** Access email code + WordPress password + WordPress 2FA. | §7.5 layer 5, §10.3 | `WP_2FA_REQUIRED` defaults to empty when `CF_ACCESS_ADMIN=yes` and to `administrator editor` when Access is off; explicit value overrides. | **done** (§7.5, §7.3, §10.3 `WP_2FA_REQUIRED="auto"`, V47) |
| B12 | **Registration and comments defaults.** WordPress allows comments by default; comment spam is the usual way a quiet site gets noisy. | §10.3 | First-install settings `SITE_REGISTRATION="off"`, `SITE_COMMENTS="off"`. | **done** (§10.3, §10.6, V48) |
| B13 | **No auto-relock.** A forgotten `unlock` stays open indefinitely. | §8 | `fswpctl plugins unlock --minutes N` (default `WP_UNLOCK_MINUTES=60`) with a systemd timer that relocks. Note the few seconds of downtime per lock/unlock (container recreate). | **done** (§8 item 1, `WP_UNLOCK_MINUTES`, V41) |
| B14 | **Plugin updates have no path.** Locked plugins can't update themselves; a vulnerable plugin stays vulnerable until someone acts by hand. | §8, §7.11 | `fswpctl plugins update [slug|--all]`: VM snapshot → unlock → `wp plugin update` → `verify-checksums` → relock. Link it from the WPScan alert email. | **done** (§8 item 2, §7.11 alert email, V42) |
| B15 | **Core version bump needs `wp core update-db`.** A new `WP_VERSION` rebuilds the image but the database schema update doesn't run by itself. | §7.3, §9 Updates | Add to `fswpctl update`: backup first, then `wp core update-db`. Note that DB upgrades are not reversible even though the image rollback is. | **done** (§7.3, §9 Updates, §10.6, V43) |
| B16 | **ImageMagick policy.** The WordPress image ships ImageMagick with default coders enabled. | §7.3 | Bake a `policy.xml` that disables PS, PDF, MSL, EPS, XPS coders. | **done** (§7.3, §12, V48) |
| B17 | **Containers can use VM swap on top of their limit.** | §7.1 | `memswap_limit` = `mem_limit` for every service. | **done** (§7.1) |
| B18 | **Log flood.** nftables output drops in the VM are logged; a chatty plugin can fill `/var/log` (3 GB). Container logs go to journald too. | §5.5, §6.2 | Rate-limit the log rules (`limit rate 10/minute`); cap journald with `SystemMaxUse`; add `JOURNAL_MAX_USE` setting. | **done** (§5.5, §6.2, `JOURNAL_MAX_USE`) |
| B19 | **Time and DNS are unauthenticated.** | §5.3, §5.5 | chrony with **NTS** (tcp 4460) to time.cloudflare.com; DNS over TLS (853) from the VM instead of plain 53. | **done** (§5.3, §5.5) |

## C. Operations gaps

| # | Issue | Where | Recommendation | Status |
|---|---|---|---|---|
| C20 | **Backups live on the same machine as the VM.** A host disk failure takes site and backups together; the restore test proves less than it seems. | §9 Backups | **Off-host copy**: restic to S3/B2/another machine. Settings `BACKUP_OFFSITE_REPO`, credentials in the secrets file. Restore test should use the off-site copy. | **done** (§9 Backups, §10.3, §10.4, §10.5, V44) |
| C21 | **Monitoring is one line.** | §9 Monitoring | `fswpctl health` with exit codes, run by a host timer every `HEALTH_INTERVAL` (5 min): container unhealthy, tunnel down, disk above `DISK_ALERT_PERCENT` on wp-content/data/backups, last backup older than 36 h, AIDE changes, WAF block spikes. Alerts via the host's `msmtp`. | **done** (§5.2 `health` verb, §9 Monitoring, §10.3, V45) |
| C22 | **No incident runbook.** | new §9 row or §16 | "If the site is compromised": stop `cloudflared` (site goes dark, nothing else needed) → `virsh snapshot` for evidence → restore last clean backup → `fswpctl rotate all` → WPScan and checksum reports → review Access logs. | **done** (new §16) |
| C23 | **VM snapshots with UEFI.** `virsh snapshot-create` internal snapshots don't work with UEFI NVRAM on most libvirt versions. | §9 Snapshots | External disk-only snapshots + `blockcommit`, or shutdown + `qemu-img` copy inside the maintenance window. | **done** (§9 Snapshots, `SNAPSHOT_KEEP`, V46) |
| C24 | **Trivy and image builds: where?** Both need internet. | §7.1, §9 Updates | Build and scan on the host, then `docker save \| ssh … docker load`. Matches the host→VM direction and keeps VM egress smaller. | **done** (§4.1, §5.5, §7.1, §12) |
| C25 | **Renovate can't see WordPress plugin versions** out of the box. | §11.4 | Custom regex manager hitting the wordpress.org API, or `fswpctl update --check` does it. Say which. | **done** (§11.4 (Renovate for images/wp-cli/Actions; `fswpctl update --check` for WordPress)) |
| C26 | **Host hardening section is missing.** The host is the trust root (age key, backups, firewall) but only the VM is hardened. | new §4.6 | Host updates (unattended security), SSH keys-only, full-disk or `/srv` encryption, no other services on the bridge, host firewall default-deny inbound, host CIS Level 1 if practical. | **done** (§4.6 rewritten, V49) |
| C27 | **PHP-FPM sizing.** Nothing sets `pm.max_children`; the default (5) is wrong for most memory limits. | §7.3, §10.3 | `PHP_FPM_MAX_CHILDREN="auto"` = `LIMIT_WORDPRESS` memory ÷ `PHP_MEMORY_LIMIT`, minus headroom. | **done** (§7.3, `PHP_FPM_MAX_CHILDREN`) |

## D. Settings file

| # | Issue | Recommendation | Status |
|---|---|---|---|
| D28 | ~100 keys is a lot for a new joiner. | Mark each key REQUIRED / common / advanced. Ship `services/minimal.conf` (~12 keys) that works with defaults, next to the full example. | **done** (§10.3 block labels + `services/minimal.conf`, §12) |
| D29 | Missing settings. | Add `SITE_REGISTRATION`, `SITE_COMMENTS`, `WP_UNLOCK_MINUTES`, `PHP_FPM_MAX_CHILDREN`, `BACKUP_OFFSITE_REPO`, `DISK_ALERT_PERCENT`, `JOURNAL_MAX_USE`, `EGRESS_ALLOW_EXTRA` (proxy allow-list), `WP_ENVIRONMENT_TYPE` (WordPress's own constant, derived from `SERVICE_ENVIRONMENT`), `HEALTH_INTERVAL`. | **done** (§10.3 (`WP_ENVIRONMENT_TYPE` is derived from `SERVICE_ENVIRONMENT`, not a separate key; `EGRESS_ALLOW_EXTRA` replaces `WP_ACCESSIBLE_HOSTS_EXTRA`)) |
| D30 | Missing credentials. | Add `BACKUP_OFFSITE_*` credentials; optional `HEALTH_WEBHOOK` for Slack/Teams alerts. | **done** (§10.4) |
| D31 | `DB_USER` and `REDIS_USER` are names, not secrets. | Could move to the settings file so diffs show them. Harmless either way. | **done** (§10.3, §10.4, §10.5) |

## E. Document quality

| # | Issue | Recommendation | Status |
|---|---|---|---|
| E32 | No quick overview. | One-page summary at the top: what you get, the five commands to run, the four things done by hand (tunnel, Access, Turnstile, firewall rules). | **done** ("At a glance" at the top) |
| E33 | Jargon for new joiners. | Glossary: rootless Docker, mapped uid, SOPS/age, Cloudflare Access, Turnstile, CRS, restic, preseed, nftables. | **done** (new §17) |
| E34 | Small inconsistencies. | §9 "Ops" lists fewer `fswpctl` commands than §12. §7.6 says hostname `example.com` while `SITE_DOMAIN` is `www.example.com`. §11.5: say plainly that secret-scanning push protection on private repos is a paid add-on, so gitleaks is the real control. | **done** (§7.6, §9 Ops, §11.5, §12) |
| E35 | Verification checks to add. | Anonymous `admin-ajax.php` works through Access (A1); Turnstile verification succeeds (A6); egress proxy blocks a non-allow-listed domain (B10); off-site backup restores (C20); unlock auto-relocks (B13); `fswpctl update` with a core bump runs `update-db` (B15); disk-full alert fires on a test volume (C21); backup timer works without a sudo password (A4). | **done** (V40–V49 (A-item checks were added as V32–V39)) |

## Recommended order

1. Fold in all of **A** (they are bugs in the plan).
2. **B10–B15**, **C20–C23**, **C26**, and the **D**/**E** items.
3. Decide **B16–B19**, **C24**, **C25**, **C27** during the build.

**Result (2026-12-08):** all 35 items are folded into PLAN.md, including the ones originally left for the build (B16–B19, C24, C25, C27).
