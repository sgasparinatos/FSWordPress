# shellcheck shell=bash
# host: bridge, shared firewall table, directories, SSH keys, credential files
# for the timers, restic repositories, systemd units (PLAN.md §4).

NFT_DIR=/etc/fswp
NFT_FILE=/etc/fswp/fswp.nft

phase_host() {
  log "host: preparing ${CFG[BASE_DIR]} for service ${CFG[SERVICE_NAME]}"
  local b="${CFG[BASE_DIR]}" d
  for d in "$b" "$b/vm" "$b/secrets" "$b/ssh" "$b/reports" "$b/state" "$b/staging" "$b/cache"; do
    run install -d -m 0700 -o root -g root "$d"
  done
  run install -d -m 0700 "${CFG[BACKUP_REPO]}"

  host_ssh_keys
  host_sysctl
  host_libvirt_network
  host_nftables
  [[ "${CFG[HOST_MANAGE_FIREWALL]}" == yes ]] && host_inbound_firewall
  host_secret_files
  host_restic_init
  host_systemd_units
  log "host phase done"
}

host_ssh_keys() {
  local k d; d="$(host_ssh_dir)"
  for k in fsadmin_ed25519 fsops_ed25519; do
    [[ -f "$d/$k" ]] && continue
    run ssh-keygen -q -t ed25519 -N '' -C "$k@$(hostname -s)/${CFG[SERVICE_NAME]}" -f "$d/$k"
  done
}

host_sysctl() {
  local f=/etc/sysctl.d/90-fswp.conf
  if [[ ! -f "$f" ]]; then
    run sh -c "printf 'net.ipv4.ip_forward = 1\n' > $f"
    run sysctl -q -p "$f"
  fi
}

host_libvirt_network() {
  local net="${CFG[D_LIBVIRT_NET]}" xml
  if ! virsh net-info "$net" >/dev/null 2>&1; then
    xml="${CFG[BASE_DIR]}/staging/libvirt-net.xml"
    render "$FSWP_ROOT/host/libvirt-net.xml.tmpl" "$xml"
    run virsh net-define "$xml"
  fi
  run virsh net-autostart "$net" >/dev/null
  virsh net-info "$net" 2>/dev/null | grep -q '^Active: *yes' || run virsh net-start "$net"
}

# One shared table for every service on this host (§4.3). Each service registers
# its bridge and subnet in /etc/fswp/services/<name>.net; the table is rebuilt from all of them.
host_nftables() {
  local reg="$NFT_DIR/services" f bridges=() subnets=() line wan
  run install -d -m 0755 "$NFT_DIR" "$reg"
  run sh -c "printf '%s %s\n' '${CFG[D_BRIDGE]}' '${CFG[VM_SUBNET]}' > '$reg/${CFG[SERVICE_NAME]}.net'"
  if [[ "$DRY_RUN" == 1 ]]; then bridges=("${CFG[D_BRIDGE]}"); subnets=("${CFG[VM_SUBNET]}"); fi
  for f in "$reg"/*.net; do
    [[ -f "$f" ]] || continue
    read -r line <"$f"; bridges+=("${line%% *}"); subnets+=("${line#* }")
  done
  wan="$(host_wan_if)"
  CFG[D_WAN_IF]="$wan"
  CFG[D_NFT_BRIDGES]="elements = { $(printf '"%s", ' "${bridges[@]}" | sed 's/, $//') }"
  CFG[D_NFT_SUBNETS]="elements = { $(printf '%s, ' "${subnets[@]}" | sed 's/, $//') }"
  if [[ -n "${CFG[HOST_FORWARD_ALLOW_IFACES]}" ]]; then
    CFG[D_NFT_FWD_ALLOW]="elements = { $(printf '"%s", ' ${CFG[HOST_FORWARD_ALLOW_IFACES]} | sed 's/, $//') }"
  else
    CFG[D_NFT_FWD_ALLOW]=""
  fi
  local new="${CFG[BASE_DIR]}/staging/fswp.nft"
  render "$FSWP_ROOT/host/nftables.nft.tmpl" "$new"
  [[ "$DRY_RUN" == 1 ]] && { info "[dry-run] would load $new"; return 0; }
  nft -c -f "$new" || die "generated nftables ruleset failed the syntax check: $new"

  local backup="${CFG[BASE_DIR]}/state/nft-before.nft"
  nft list ruleset >"$backup"
  install -m 0644 "$new" "$NFT_FILE"
  nft -f "$NFT_FILE"
  grep -q "include \"$NFT_FILE\"" /etc/nftables.conf 2>/dev/null \
    || printf '\ninclude "%s"\n' "$NFT_FILE" >>/etc/nftables.conf
  systemctl enable --quiet nftables.service

  # Safety net: if the host lost its own connectivity, roll back automatically.
  ( sleep 90; [[ -f "${CFG[BASE_DIR]}/state/nft-confirmed" ]] || { nft flush ruleset; nft -f "$backup"; } ) &
  local revert_pid=$!
  rm -f "${CFG[BASE_DIR]}/state/nft-confirmed"
  if ip route get 1.1.1.1 >/dev/null 2>&1 && confirm "Firewall applied. Is this host still reachable (your SSH session still works)? Rolling back in 90 s otherwise."; then
    touch "${CFG[BASE_DIR]}/state/nft-confirmed"; kill "$revert_pid" 2>/dev/null || true
    log "shared nftables table 'fswp' loaded (bridges: ${bridges[*]})"
  else
    wait "$revert_pid" || true
    die "firewall change rolled back"
  fi
}

host_inbound_firewall() {
  CFG[D_HOST_ADMIN_NET]="$(printf '%s, ' ${CFG[HOST_ADMIN_NET]} | sed 's/, $//')"
  local out="${CFG[BASE_DIR]}/staging/host-fw.nft"
  render "$FSWP_ROOT/host/host-fw.nft.tmpl" "$out"
  [[ "$DRY_RUN" == 1 ]] && { info "[dry-run] would load $out"; return 0; }
  nft -c -f "$out" || die "host firewall ruleset failed the syntax check"
  install -m 0644 "$out" "$NFT_DIR/host-fw.nft"
  nft -f "$NFT_DIR/host-fw.nft"
  grep -q "include \"$NFT_DIR/host-fw.nft\"" /etc/nftables.conf || printf 'include "%s"\n' "$NFT_DIR/host-fw.nft" >>/etc/nftables.conf
  log "host inbound firewall: SSH only from ${CFG[HOST_ADMIN_NET]}"
}

# write_secret NAME VALUE: a root-only file under BASE_DIR/secrets (for timers).
write_secret() {
  local f; f="$(host_secret_dir)/$1"
  [[ "$DRY_RUN" == 1 ]] && { info "[dry-run] write secret $f"; return 0; }
  (umask 077 && printf '%s' "$2" >"$f.new" && chmod 0400 "$f.new" && mv -f "$f.new" "$f")
}

host_secret_files() {
  local off="${CFG[BACKUP_OFFSITE_REPO]}"
  # restic password: on rotation, keep the old one until host_restic_init has added the new key
  if [[ -s "$(host_secret_dir)/restic-password" && "$(cat "$(host_secret_dir)/restic-password")" != "${SEC[BACKUP_PASSWORD]}" ]]; then
    write_secret restic-password.new "${SEC[BACKUP_PASSWORD]}"
  else
    write_secret restic-password "${SEC[BACKUP_PASSWORD]}"
  fi
  if [[ -n "$off" && "$off" != none ]]; then
    write_secret restic-offsite-password "${SEC[BACKUP_OFFSITE_PASSWORD]}"
    if [[ "$off" == b2:* ]]; then
      write_secret offsite.env "B2_ACCOUNT_ID=${SEC[BACKUP_OFFSITE_ACCESS_KEY_ID]}
B2_ACCOUNT_KEY=${SEC[BACKUP_OFFSITE_SECRET_ACCESS_KEY]}"
    else
      write_secret offsite.env "AWS_ACCESS_KEY_ID=${SEC[BACKUP_OFFSITE_ACCESS_KEY_ID]}
AWS_SECRET_ACCESS_KEY=${SEC[BACKUP_OFFSITE_SECRET_ACCESS_KEY]}"
    fi
  fi
  write_secret smtp-password "${SEC[SMTP_PASSWORD]}"
  write_secret wpscan-token "${SEC[VULN_SCAN_API_TOKEN]}"
  write_secret health-webhook "${SEC[HEALTH_WEBHOOK]}"
  local tls_starttls=on; [[ "${CFG[SMTP_ENCRYPTION]}" == tls ]] && tls_starttls=off
  write_secret msmtprc "defaults
auth on
tls on
tls_starttls $tls_starttls
tls_trust_file /etc/ssl/certs/ca-certificates.crt
syslog LOG_MAIL
account fswp
host ${CFG[SMTP_HOST]}
port ${CFG[SMTP_PORT]}
from ${CFG[SMTP_FROM]}
user ${SEC[SMTP_USER]}
passwordeval \"cat $(host_secret_dir)/smtp-password\"
account default : fswp
"
}

restic_local() { RESTIC_PASSWORD_FILE="$(host_secret_dir)/restic-password" restic -r "${CFG[BACKUP_REPO]}" "$@"; }
restic_offsite() {
  ( set -a; . "$(host_secret_dir)/offsite.env"; set +a
    RESTIC_PASSWORD_FILE="$(host_secret_dir)/restic-offsite-password" restic -r "${CFG[BACKUP_OFFSITE_REPO]}" "$@" )
}

host_restic_init() {
  [[ "$DRY_RUN" == 1 ]] && { info "[dry-run] restic init/rotate"; return 0; }
  local sd; sd="$(host_secret_dir)"
  if [[ ! -f "${CFG[BACKUP_REPO]}/config" ]]; then
    restic_local init >/dev/null && log "local restic repository created: ${CFG[BACKUP_REPO]}"
  fi
  if [[ -f "$sd/restic-password.new" ]]; then  # BACKUP_PASSWORD rotation (PLAN.md §10.6)
    local old_id
    old_id="$(restic_local key list --json | jq -r '.[] | select(.current) | .id')"
    restic_local key add --new-password-file "$sd/restic-password.new" >/dev/null
    mv -f "$sd/restic-password.new" "$sd/restic-password"
    restic_local key remove "$old_id" >/dev/null
    log "restic password rotated (old key $old_id removed)"
  fi
  local off="${CFG[BACKUP_OFFSITE_REPO]}"
  if [[ -n "$off" && "$off" != none ]] && ! restic_offsite cat config >/dev/null 2>&1; then
    restic_offsite init --copy-chunker-params --from-repo "${CFG[BACKUP_REPO]}" \
      --from-password-file "$sd/restic-password" >/dev/null && log "off-site restic repository created: $off"
  fi
}

host_systemd_units() {
  CFG[D_FSWP_ROOT]="$FSWP_ROOT"
  local t name
  for t in "$FSWP_ROOT"/host/systemd/*.tmpl; do
    name="$(basename "$t" .tmpl)"; name="${name/SVC/${CFG[SERVICE_NAME]}}"
    if [[ "$DRY_RUN" == 1 ]]; then info "[dry-run] unit /etc/systemd/system/$name"; continue; fi
    render "$t" "/etc/systemd/system/$name"
  done
  run systemctl daemon-reload
  info "timers are enabled at the end of the 'stack' phase"
}

host_enable_timers() {
  local s="${CFG[SERVICE_NAME]}" t
  for t in backup vulnscan health restore-test; do
    [[ "$t" == vulnscan && "${CFG[VULN_SCAN_PROVIDER]}" == none ]] && continue
    run systemctl enable --now --quiet "fswp-$s-$t.timer"
  done
}
