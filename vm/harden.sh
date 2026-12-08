#!/usr/bin/env bash
# Runs in the VM as root (pushed by `fswp.sh harden`). PLAN.md §5.
#   harden.sh full          everything below
#   harden.sh storage-only  only create/grow the logical volumes (used by vm --apply-size)
# shellcheck source=vm/lib-vm.sh
. "$(dirname "$0")/lib-vm.sh"
MODE="${1:-full}"
R="$BUNDLE_DIR/rendered"

# ---------------------------------------------------------------- storage ---
# Disk 2 (vdb) as LVM "vgdata": LV data -> BASE (Docker, MySQL), LV wpcontent -> BASE/wp-content.
# With VM_DATA_DISK_GB=0 the same LVs are created in vg0 on the OS disk.
storage() {
  apt_install lvm2 cloud-guest-utils
  local vg pv=""
  if ((VM_DATA_DISK_GB > 0)); then
    vg=vgdata pv=/dev/vdb
    [[ -b "$pv" ]] || die "data disk /dev/vdb not found"
    pvs "$pv" >/dev/null 2>&1 || { pvcreate -q "$pv"; vgcreate -q "$vg" "$pv"; }
    pvresize -q "$pv"
  else
    vg=vg0
  fi
  # grow the OS disk's LVM partition after `vm --apply-size`
  local ospart; ospart="$(pvs --noheadings -o pv_name -S vg_name=vg0 | tr -d ' ' | head -1)"
  if [[ "$ospart" =~ ^/dev/vda([0-9]+)$ ]]; then
    growpart /dev/vda "${BASH_REMATCH[1]}" >/dev/null 2>&1 || true
    pvresize -q "$ospart"
  fi
  ensure_lv "$vg" data "$D_DATA_SIZE_GB" "$BASE" nodev,nosuid
  ensure_lv "$vg" wpcontent "$WPCONTENT_SIZE_GB" "$BASE/wp-content" nodev,nosuid,noexec
  # OS volumes from VM_LV_SIZES (grow only)
  local tok name gb
  for tok in $VM_LV_SIZES; do
    name="${tok%%=*}" gb="${tok#*=}"
    [[ "$name" == swap ]] && continue
    grow_lv vg0 "$name" "$gb"
  done
}

ensure_lv() {  # ensure_lv VG NAME SIZE_GB MOUNTPOINT OPTIONS
  local vg="$1" lv="$2" gb="$3" mnt="$4" opts="$5" dev="/dev/$1/$2"
  if ! lvs "$vg/$lv" >/dev/null 2>&1; then
    log "creating $vg/$lv (${gb} GB) for $mnt"
    lvcreate -q -y -L "${gb}G" -n "$lv" "$vg" >/dev/null
    mkfs.ext4 -q -L "fswp-$lv" "$dev"
  fi
  grow_lv "$vg" "$lv" "$gb"
  local uuid; uuid="$(blkid -s UUID -o value "$dev")"
  mkdir -p "$mnt"
  if ! grep -q "UUID=$uuid" /etc/fstab; then
    printf 'UUID=%s %s ext4 defaults,%s 0 2\n' "$uuid" "$mnt" "$opts" >>/etc/fstab
  fi
  findmnt -n "$mnt" >/dev/null || mount "$mnt"
}

grow_lv() {  # grow_lv VG NAME SIZE_GB (never shrinks)
  local cur
  cur="$(lvs --noheadings --units g --nosuffix -o lv_size "$1/$2" 2>/dev/null | tr -d ' ' | cut -d. -f1)" || return 0
  [[ -n "$cur" ]] || return 0
  if (( $3 > cur )); then
    log "growing $1/$2 from ${cur} GB to $3 GB"
    lvextend -q -r -L "$3G" "$1/$2" >/dev/null
  fi
}

[[ "$MODE" == storage-only ]] && { storage; log "storage done"; exit 0; }

# ---------------------------------------------------------------- packages --
log "packages"
apt-get update -q >/dev/null
apt_install nftables chrony systemd-resolved auditd audispd-plugins aide aide-common \
  apparmor apparmor-utils unattended-upgrades apt-listchanges jq inotify-tools sudo \
  uidmap dbus-user-session passt curl ca-certificates libpam-pwquality lynis netcat-openbsd \
  lvm2 cloud-guest-utils

storage

# ---------------------------------------------------------------- users -----
log "users"
id "$WPSVC" >/dev/null 2>&1 || useradd -m -s /bin/bash -c "FSWordPress rootless Docker" "$WPSVC"
passwd -l "$WPSVC" >/dev/null
grep -q "^$WPSVC:" /etc/subuid || echo "$WPSVC:100000:65536" >>/etc/subuid
grep -q "^$WPSVC:" /etc/subgid || echo "$WPSVC:100000:65536" >>/etc/subgid

id fsops >/dev/null 2>&1 || useradd -m -s /bin/bash -c "FSWordPress unattended host jobs" fsops
passwd -l fsops >/dev/null
install -d -m 0700 -o fsops -g fsops /home/fsops/.ssh
printf 'restrict,from="%s",command="/usr/local/sbin/fswp-export-ssh" %s\n' "$VM_HOST_IP" "$D_HOST_FSOPS_PUB" \
  >/home/fsops/.ssh/authorized_keys
chown fsops:fsops /home/fsops/.ssh/authorized_keys; chmod 0600 /home/fsops/.ssh/authorized_keys

passwd -l root >/dev/null
if [[ -f "$BUNDLE_DIR/secrets/vm-admin-hash" ]]; then
  usermod -p "$(cat "$BUNDLE_DIR/secrets/vm-admin-hash")" "$VM_ADMIN_USER"
  log "admin password changed (secrets rotate vm-admin)"
fi

# Tools and the one passwordless sudo rule (CIS exception, PLAN.md §5.4)
for t in fswp-vmctl fswp-export fswp-export-ssh; do install -m 0755 "$BUNDLE_DIR/$t" "/usr/local/sbin/$t"; done
install -d -m 0755 /etc/fswp
install -m 0644 "$BUNDLE_DIR/fswp.env" /etc/fswp/fswp.env
cat >/etc/sudoers.d/50-fswp <<EOF
# FSWordPress (PLAN.md §5.2): fsops may run exactly one script, as wpsvc, without a password.
Defaults use_pty
Defaults logfile="/var/log/sudo.log"
Defaults timestamp_timeout=5
fsops ALL=($WPSVC) NOPASSWD: /usr/local/sbin/fswp-export
EOF
chmod 0440 /etc/sudoers.d/50-fswp
visudo -cq || die "sudoers syntax error"

# ---------------------------------------------------------------- SSH -------
log "ssh"
install -m 0644 "$R/sshd-fswp.conf" /etc/ssh/sshd_config.d/10-fswp.conf
rm -f /etc/ssh/sshd_config.d/00-fswp-install.conf
printf 'Authorized access only. Activity is logged.\n' >/etc/issue.net
cp /etc/issue.net /etc/issue
sshd -t || die "sshd configuration invalid"
systemctl reload ssh

# ---------------------------------------------------------------- time, DNS, logs
log "time (NTS), DNS over TLS, journald, sysctl"
install -m 0644 "$R/chrony.conf" /etc/chrony/chrony.conf && systemctl restart chrony
install -D -m 0644 "$R/resolved.conf" /etc/systemd/resolved.conf.d/fswp.conf
systemctl enable --now --quiet systemd-resolved
ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
systemctl restart systemd-resolved
install -D -m 0644 "$R/journald.conf" /etc/systemd/journald.conf.d/fswp.conf && systemctl restart systemd-journald
install -m 0644 "$BUNDLE_DIR/static/sysctl-fswp.conf" /etc/sysctl.d/90-fswp.conf && sysctl -q --system
install -m 0644 "$BUNDLE_DIR/static/modprobe-fswp.conf" /etc/modprobe.d/fswp.conf
install -m 0644 "$BUNDLE_DIR/static/coredump-fswp.conf" /etc/security/limits.d/fswp-coredump.conf
install -d /etc/systemd/coredump.conf.d
printf '[Coredump]\nStorage=none\nProcessSizeMax=0\n' >/etc/systemd/coredump.conf.d/fswp.conf
install -d -m 0755 /var/log/fswp /var/lib/fswp

# ---------------------------------------------------------------- updates ---
log "unattended security updates"
install -m 0644 "$R/unattended-upgrades.conf" /etc/apt/apt.conf.d/52fswp-unattended
printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' >/etc/apt/apt.conf.d/20auto-upgrades

# ---------------------------------------------------------------- audit, AIDE, AppArmor
log "auditd, AIDE, AppArmor"
install -m 0640 "$BUNDLE_DIR/static/audit-fswp.rules" /etc/audit/rules.d/90-fswp.rules
augenrules --load >/dev/null 2>&1 || warn "audit rules are immutable until the next reboot"
systemctl enable --now --quiet auditd apparmor
install -m 0644 "$R/aide-fswp.conf" /etc/aide/aide.conf.d/99_fswp
if [[ ! -f /var/lib/aide/aide.db ]]; then
  log "initialising AIDE database (a few minutes)"
  aideinit -y -f >/dev/null 2>&1 || warn "aideinit failed"
fi
install -m 0755 "$BUNDLE_DIR/static/fswp-aide-check" /usr/local/sbin/fswp-aide-check
cat >/etc/systemd/system/fswp-aide.service <<'EOF'
[Unit]
Description=FSWordPress daily AIDE check (writes /var/lib/fswp/aide-status for the health check)
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fswp-aide-check
EOF
cat >/etc/systemd/system/fswp-aide.timer <<'EOF'
[Unit]
Description=Daily AIDE check
[Timer]
OnCalendar=*-*-* 04:15:00
RandomizedDelaySec=15min
Persistent=true
[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now --quiet fswp-aide.timer
systemctl disable --now --quiet dailyaidecheck.timer 2>/dev/null || true

# ---------------------------------------------------------------- CIS -------
# debian-cis (OVH) applies and audits the benchmark. Exceptions needed by rootless
# Docker are switched off by name (vm/cis/exceptions.list, explained in cis-exceptions.md).
log "CIS hardening with debian-cis (${CIS_PROFILE})"
CIS_DIR=/opt/debian-cis
rm -rf "$CIS_DIR"; mkdir -p "$CIS_DIR"
tar -xzf "$BUNDLE_DIR/debian-cis.tar.gz" -C "$CIS_DIR" --strip-components=1
printf 'CIS_LIB_DIR="%s/lib"\nCIS_CHECKS_DIR="%s/bin/hardening"\nCIS_CONF_DIR="%s/etc"\nCIS_TMP_DIR="%s/tmp"\n' \
  "$CIS_DIR" "$CIS_DIR" "$CIS_DIR" "$CIS_DIR" >/etc/default/cis-hardening
mkdir -p "$CIS_DIR/tmp"
level=3; [[ "$CIS_PROFILE" == level2-server ]] && level=4   # debian-cis levels: 3 ~ CIS L1 server, 4 ~ L2
cis() { "$CIS_DIR/bin/hardening.sh" --allow-unsupported-distribution "$@"; }
cis --create-config-files-only >/dev/null 2>&1 || true
cis --set-hardening-level "$level" >/dev/null
while read -r check _; do
  [[ -z "$check" || "$check" == \#* ]] && continue
  f="$CIS_DIR/etc/conf.d/$check.cfg"
  if [[ -f "$f" ]]; then sed -i 's/^status=.*/status=disabled/' "$f"
  else warn "CIS exception '$check' is not a check in this debian-cis version (update vm/cis/exceptions.list)"; fi
done <"$BUNDLE_DIR/cis/exceptions.list"
cis --apply >/var/log/fswp/cis-apply.log 2>&1 || warn "some CIS checks could not be applied (see /var/log/fswp/cis-apply.log)"

# Re-assert our own settings in case a CIS script touched them
install -m 0644 "$R/sshd-fswp.conf" /etc/ssh/sshd_config.d/10-fswp.conf
sshd -t && systemctl reload ssh
install -m 0644 "$BUNDLE_DIR/static/sysctl-fswp.conf" /etc/sysctl.d/90-fswp.conf && sysctl -q --system
cis --audit-all >/var/log/fswp/cis-audit.log 2>&1 || true
{ echo "CIS audit $(date -u +%FT%TZ), debian-cis level $level"; grep -E 'Check Passed|Global Score|Total' /var/log/fswp/cis-audit.log | tail -5; } \
  >/var/log/fswp/cis-audit-summary.txt
chmod 0644 /var/log/fswp/cis-audit-summary.txt
lynis audit system --quiet --no-colors >/var/log/fswp/lynis.log 2>&1 || true
grep -h 'Hardening index' /var/log/lynis.log 2>/dev/null | tail -1 >>/var/log/fswp/cis-audit-summary.txt || true

# ---------------------------------------------------------------- firewall (last)
log "VM firewall"
nft -c -f "$R/nftables.nft" || die "VM nftables ruleset failed the syntax check"
install -m 0644 "$R/nftables.nft" /etc/nftables.conf
nft -f /etc/nftables.conf
systemctl enable --quiet nftables.service

log "harden complete"
