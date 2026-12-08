# shellcheck shell=bash
# preflight: is this host fit to hold the VM and the credentials? (PLAN.md §4.3, §4.6)
# Required items stop the run; warnings are printed and the run continues.

_pf_fail=() _pf_warn=()
pf_fail() { _pf_fail+=("$*"); }
pf_warn() { _pf_warn+=("$*"); }

# Is PATH on a dm-crypt (LUKS) device?
is_on_encrypted() {
  local src; src="$(findmnt -nvo SOURCE -T "$1" 2>/dev/null | head -1)"
  [[ -n "$src" && -b "$src" ]] || return 1
  lsblk -sno TYPE "$src" 2>/dev/null | grep -qx crypt
}

host_wan_if() {
  if [[ "${CFG[HOST_WAN_IF]}" != auto ]]; then echo "${CFG[HOST_WAN_IF]}"; return; fi
  ip -4 route show default | awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}'
}

phase_preflight() {
  log "preflight: checking the host"
  _pf_fail=() _pf_warn=()

  need_cmd virsh virt-install qemu-img nft ssh ssh-keygen tar sops openssl curl gpg xorriso cpio findmnt lsblk jq
  local c
  for c in podman trivy restic msmtp; do command -v "$c" >/dev/null || pf_fail "missing $c (apt install $c)"; done
  [[ -n "${CFG[_HOST_FILE]:-}" ]] || pf_fail "no host settings file hosts/$(hostname -s).conf (copy hosts/example-host.conf)"
  [[ -e /dev/kvm ]] || pf_fail "/dev/kvm missing: enable VT-x/AMD-V in the firmware (PLAN.md A5)"
  grep -qi '^ID=debian' /etc/os-release || pf_warn "host is not Debian; the plan assumes Debian 13"

  # Disk encryption and the age key (required, §4.6)
  local key="${SOPS_AGE_KEY_FILE:-/root/.config/sops/age/keys.txt}"
  if [[ -f "$key" ]]; then
    [[ "$(stat -c '%U %a' "$key")" =~ ^root\ (400|600)$ ]] || pf_fail "$key must be owned by root, mode 0400"
    is_on_encrypted "$key" || pf_fail "$key is not on an encrypted (LUKS) filesystem"
  else
    pf_fail "host age key $key not found (README.md: 'Host age key')"
  fi
  mkdir -p /srv
  is_on_encrypted /srv || pf_fail "/srv is not on an encrypted (LUKS) filesystem"

  # SSH (required)
  if command -v sshd >/dev/null; then
    local sshcfg; sshcfg="$(sshd -T 2>/dev/null || true)"
    grep -qx 'passwordauthentication no' <<<"$sshcfg" || pf_fail "host sshd allows password login (set PasswordAuthentication no)"
    grep -qx 'permitrootlogin no' <<<"$sshcfg" || pf_fail "host sshd allows root login (set PermitRootLogin no)"
  fi

  # Updates (required)
  dpkg -s unattended-upgrades >/dev/null 2>&1 \
    && apt-config dump 2>/dev/null | grep -q 'APT::Periodic::Unattended-Upgrade "1"' \
    || pf_fail "unattended-upgrades is not installed/enabled (dpkg-reconfigure -plow unattended-upgrades)"

  # Inbound firewall (required): some input chain must default to drop
  if [[ "${CFG[HOST_MANAGE_FIREWALL]}" == yes ]]; then
    [[ -n "${CFG[HOST_ADMIN_NET]}" ]] || pf_fail "HOST_MANAGE_FIREWALL=yes needs HOST_ADMIN_NET (who may SSH to the host)"
  elif ! nft -j list chains 2>/dev/null | jq -e '[.nftables[].chain? | select(.hook=="input" and .policy=="drop")] | length > 0' >/dev/null; then
    pf_fail "the host has no inbound firewall that defaults to drop; set HOST_MANAGE_FIREWALL=yes and HOST_ADMIN_NET in hosts/$(hostname -s).conf, or configure your own"
  fi

  # Other users of IP forwarding (§4.3): each must be listed or confirmed
  local wan ifc
  wan="$(host_wan_if)"; [[ -n "$wan" ]] || pf_fail "no default route; set HOST_WAN_IF"
  while read -r ifc; do
    [[ "$ifc" == lo || "$ifc" == "$wan" || "$ifc" == br-* ]] && continue
    [[ " ${CFG[HOST_FORWARD_ALLOW_IFACES]} ${CFG[HOST_FORWARD_IGNORE_IFACES]} " == *" $ifc "* ]] && continue
    case "$ifc" in
      docker*|virbr*|br*|wg*|tun*|tap*|veth*|podman*|cni*|vnet*|tailscale*|zt*)
        [[ "$ifc" == veth* || "$ifc" == vnet* ]] && continue  # members of a bridge, covered by the bridge
        pf_fail "interface $ifc may forward traffic through this host; list it in HOST_FORWARD_ALLOW_IFACES (keep working) or HOST_FORWARD_IGNORE_IFACES (confirmed not needed)" ;;
    esac
  done < <(ip -o link show | awk -F': ' '{print $2}' | cut -d@ -f1)
  systemctl is-active --quiet firewalld 2>/dev/null && pf_warn "firewalld is active: check it does not block forwarding for ${CFG[D_BRIDGE]}"
  systemctl is-active --quiet ufw 2>/dev/null && pf_warn "ufw is active: check it does not block forwarding for ${CFG[D_BRIDGE]}"
  systemctl is-active --quiet docker 2>/dev/null && pf_warn "Docker runs on the host; it sets the iptables FORWARD policy to DROP. Images are built with podman instead (§7.1)."

  # VM subnet vs host routes
  local route
  while read -r route; do
    [[ "$route" =~ ^([0-9.]+/[0-9]+) ]] || continue
    [[ "$route" == *"dev ${CFG[D_BRIDGE]}"* ]] && continue
    cidr_overlap "${BASH_REMATCH[1]}" "${CFG[VM_SUBNET]}" && pf_fail "VM_SUBNET ${CFG[VM_SUBNET]} overlaps host route ${BASH_REMATCH[1]}"
  done < <(ip -4 route show | grep -v '^default')

  # Size
  ((CFG[VM_VCPUS] <= $(nproc))) || pf_fail "VM_VCPUS ${CFG[VM_VCPUS]} > host CPUs $(nproc)"
  local memmb; memmb=$(( $(awk '/MemTotal/ {print $2}' /proc/meminfo) / 1024 ))
  ((CFG[VM_RAM_MB] + 2048 <= memmb)) || pf_fail "VM_RAM_MB ${CFG[VM_RAM_MB]} leaves less than 2 GB for the host (${memmb} MB total)"

  # Warnings (§4.6)
  local libvirt_members; libvirt_members="$(getent group libvirt | cut -d: -f4)"
  [[ -z "$libvirt_members" ]] || pf_warn "users in the libvirt group can control VMs: $libvirt_members"
  systemctl is-active --quiet auditd 2>/dev/null || pf_warn "auditd is not running on the host"
  local listening
  listening="$(ss -Htlnp 2>/dev/null | awk '{print $4}' | grep -vE '^(127\.|\[::1\]|::1)' | sort -u | tr '\n' ' ')"
  [[ -z "$listening" ]] || info "listening on the host: $listening(expected: SSH only)"
  if command -v lynis >/dev/null; then
    run mkdir -p "${CFG[BASE_DIR]}/reports"
    lynis audit system --quiet --no-colors >"${CFG[BASE_DIR]}/reports/host-lynis.txt" 2>&1 || true
    info "host lynis report: ${CFG[BASE_DIR]}/reports/host-lynis.txt"
  else
    pf_warn "lynis not installed: no host baseline report"
  fi

  local m
  for m in "${_pf_warn[@]}"; do warn "$m"; done
  for m in "${_pf_fail[@]}"; do err "$m"; done
  ((${#_pf_fail[@]} == 0)) || die "preflight failed: ${#_pf_fail[@]} requirement(s) not met (PLAN.md §4.6)"
  log "preflight passed"
}
