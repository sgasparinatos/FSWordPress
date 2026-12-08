# shellcheck shell=bash
# vm: unattended Debian install with the CIS partition layout (PLAN.md §4.5, §5.1),
#     or resize / rebuild an existing VM (§10.6).
#
# The netinst ISO is repacked with the preseed file inside its initrd and a
# one-entry GRUB menu. Booting the repacked ISO keeps the signed shim -> GRUB ->
# kernel chain, so the install works with UEFI Secure Boot switched on.

DEBIAN_CD_URL="https://cdimage.debian.org/debian-cd/current/amd64/iso-cd"
# "Debian CD signing key" fingerprint, published at https://www.debian.org/CD/verify
DEBIAN_CD_KEY_FPR="DF9B9C49EAA9298432589D76DA87E80D6294BE9B"

vm_exists() { virsh dominfo "${CFG[D_VM_NAME]}" >/dev/null 2>&1; }

phase_vm() {
  case "${1:-}" in
    --apply-size) vm_apply_size; return ;;
    --recreate)   vm_recreate; return ;;
    "") ;;
    *) die "vm: unknown option $1 (--apply-size, --recreate)" ;;
  esac
  if vm_exists; then
    log "VM ${CFG[D_VM_NAME]} already exists; use 'vm --apply-size' or 'vm --recreate'"
    return 0
  fi
  vm_create
}

vm_fetch_iso() {
  local dir="${CFG[BASE_DIR]}/cache/iso" gnupg iso
  run install -d -m 0700 "$dir"
  [[ "$DRY_RUN" == 1 ]] && { VM_ISO="$dir/debian-netinst.iso"; return 0; }
  curl -fsSL -o "$dir/SHA512SUMS" "$DEBIAN_CD_URL/SHA512SUMS"
  curl -fsSL -o "$dir/SHA512SUMS.sign" "$DEBIAN_CD_URL/SHA512SUMS.sign"
  gnupg="$dir/gnupg"; install -d -m 0700 "$gnupg"
  if ! gpg --homedir "$gnupg" --list-keys "$DEBIAN_CD_KEY_FPR" >/dev/null 2>&1; then
    gpg --homedir "$gnupg" --keyserver hkps://keyring.debian.org --recv-keys "$DEBIAN_CD_KEY_FPR" \
      || die "could not fetch the Debian CD signing key $DEBIAN_CD_KEY_FPR"
  fi
  gpg --homedir "$gnupg" --status-fd 1 --verify "$dir/SHA512SUMS.sign" "$dir/SHA512SUMS" 2>/dev/null \
    | grep -q "VALIDSIG $DEBIAN_CD_KEY_FPR" || die "SHA512SUMS signature is not valid"
  iso="$(awk '/debian-[0-9.]+-amd64-netinst\.iso$/ {print $2; exit}' "$dir/SHA512SUMS")"
  [[ -n "$iso" ]] || die "no netinst ISO listed in SHA512SUMS"
  [[ "$iso" == "debian-${CFG[DEBIAN_RELEASE]}."* ]] || die "current Debian release is $iso, but DEBIAN_RELEASE=${CFG[DEBIAN_RELEASE]}"
  if [[ ! -f "$dir/$iso" ]] || ! (cd "$dir" && grep " $iso\$" SHA512SUMS | sha512sum -c --status); then
    log "downloading $iso"
    curl -fL --progress-bar -o "$dir/$iso" "$DEBIAN_CD_URL/$iso"
    (cd "$dir" && grep " $iso\$" SHA512SUMS | sha512sum -c --status) || die "$iso checksum mismatch"
  fi
  VM_ISO="$dir/$iso"
}

# Partman expert recipe from VM_LV_SIZES (PLAN.md §5.1)
vm_partman_recipe() {
  local -A gb=()
  local tok
  for tok in ${CFG[VM_LV_SIZES]}; do gb[${tok%%=*}]="${tok#*=}"; done
  lv() {  # lv NAME SIZE_GB MOUNT OPTIONS...
    local name="$1" mb=$(( $2 * 1024 )) mnt="$3" o opts=""; shift 3
    for o in "$@"; do opts+=" options/$o{ $o }"; done
    printf '%s %s %s ext4 $lvmok{ } lv_name{ %s } method{ format } format{ } use_filesystem{ } filesystem{ ext4 } mountpoint{ %s }%s . ' \
      "$mb" "$mb" "$mb" "$name" "$mnt" "$opts"
  }
  printf 'fswp :: '
  printf '538 538 538 free $iflabel{ gpt } $reusemethod{ } method{ efi } format{ } . '
  printf '1024 1024 1024 ext4 $primary{ } $bootable{ } method{ format } format{ } use_filesystem{ } filesystem{ ext4 } mountpoint{ /boot } options/nodev{ nodev } options/nosuid{ nosuid } options/noexec{ noexec } . '
  lv root "${gb[root]}" /
  lv var "${gb[var]}" /var nodev nosuid
  lv vartmp "${gb[vartmp]}" /var/tmp nodev nosuid noexec
  lv varlog "${gb[varlog]}" /var/log nodev nosuid noexec
  lv audit "${gb[audit]}" /var/log/audit nodev nosuid noexec
  lv home "${gb[home]}" /home nodev nosuid
  printf '%s %s %s linux-swap $lvmok{ } lv_name{ swap } method{ swap } format{ } .' \
    "$(( gb[swap] * 1024 ))" "$(( gb[swap] * 1024 ))" "$(( gb[swap] * 1024 ))"
}

vm_build_install_iso() {
  local work="$1" out="$2" pwhash pub
  pwhash="$(printf '%s' "${SEC[VM_ADMIN_PASSWORD]}" | openssl passwd -6 -stdin)"
  pub="$(cat "$(host_ssh_dir)/fsadmin_ed25519.pub")"
  [[ -n "${CFG[VM_ADMIN_SSH_PUBKEY]}" ]] && pub+=$'\n'"${CFG[VM_ADMIN_SSH_PUBKEY]}"
  CFG[D_PARTMAN_RECIPE]="$(vm_partman_recipe)"
  CFG[D_AUTHORIZED_KEYS_B64]="$(printf '%s\n' "$pub" | base64 -w0)"
  render "$FSWP_ROOT/host/preseed.cfg.tmpl" "$work/preseed.cfg"
  # The password hash is the only credential-derived value; it never goes through CFG.
  local content; content="$(<"$work/preseed.cfg")"
  printf '%s\n' "${content//__ADMIN_PASSWORD_HASH__/$pwhash}" >"$work/preseed.cfg"
  unset 'CFG[D_PARTMAN_RECIPE]' 'CFG[D_AUTHORIZED_KEYS_B64]'

  xorriso -osirrox on -indev "$VM_ISO" -extract /install.amd/initrd.gz "$work/initrd.gz" >/dev/null 2>&1 \
    || die "could not extract the installer initrd from $VM_ISO"
  chmod u+w "$work/initrd.gz"; gunzip "$work/initrd.gz"
  (cd "$work" && echo preseed.cfg | cpio -H newc -o -A -F initrd 2>/dev/null)
  gzip -9 "$work/initrd"
  cp "$FSWP_ROOT/host/grub-install.cfg" "$work/grub.cfg"
  xorriso -indev "$VM_ISO" -outdev "$out" -boot_image any replay \
    -map "$work/initrd.gz" /install.amd/initrd.gz \
    -map "$work/grub.cfg" /boot/grub/grub.cfg >/dev/null 2>&1 \
    || die "could not repack the installer ISO"
  chmod 0600 "$out"
}

vm_osinfo() {
  local id
  for id in "debian${CFG[DEBIAN_RELEASE]}" debian12 debiantesting; do
    osinfo-query os "short-id=$id" 2>/dev/null | grep -q "$id" && { echo "$id"; return; }
  done
  echo "detect=on,require=off"
}

vm_create() {
  local name="${CFG[D_VM_NAME]}" vmdir="${CFG[BASE_DIR]}/vm" work iso
  log "creating VM $name (${CFG[VM_VCPUS]} vCPU, ${CFG[VM_RAM_MB]} MB, disks ${CFG[VM_OS_DISK_GB]}+${CFG[VM_DATA_DISK_GB]} GB)"
  vm_fetch_iso
  work="$(secure_tmpdir)"; trap 'secure_rmdir "$work"; trap - RETURN' RETURN
  iso="$vmdir/install-$name.iso"
  if [[ "$DRY_RUN" != 1 ]]; then vm_build_install_iso "$work" "$iso"; fi

  [[ -f "$vmdir/$name-os.qcow2" ]] || run qemu-img create -q -f qcow2 "$vmdir/$name-os.qcow2" "${CFG[VM_OS_DISK_GB]}G"
  local disks=(--disk "path=$vmdir/$name-os.qcow2,format=qcow2,bus=virtio,cache=none,discard=unmap")
  if ((CFG[VM_DATA_DISK_GB] > 0)); then
    [[ -f "$vmdir/$name-data.qcow2" ]] || run qemu-img create -q -f qcow2 "$vmdir/$name-data.qcow2" "${CFG[VM_DATA_DISK_GB]}G"
    disks+=(--disk "path=$vmdir/$name-data.qcow2,format=qcow2,bus=virtio,cache=none,discard=unmap")
  fi

  log "unattended Debian install (10-20 minutes; the VM powers off when done)"
  run virt-install --name "$name" \
    --memory "${CFG[VM_RAM_MB]}" --vcpus "${CFG[VM_VCPUS]}" --cpu host-passthrough --machine q35 \
    --boot uefi,firmware.feature0.name=secure-boot,firmware.feature0.enabled=yes,firmware.feature1.name=enrolled-keys,firmware.feature1.enabled=yes \
    "${disks[@]}" \
    --cdrom "$iso" \
    --network "network=${CFG[D_LIBVIRT_NET]},model=virtio" \
    --osinfo "$(vm_osinfo)" \
    --graphics none --console pty,target_type=serial --sound none \
    --memballoon none --controller usb,model=none \
    --noautoconsole --noreboot --wait -1 \
    --metadata description="FSWordPress ${CFG[SERVICE_NAME]}: ${CFG[SERVICE_DESCRIPTION]}"
  if [[ "$DRY_RUN" != 1 ]]; then
    shred -u "$iso"   # it contains the admin password hash
    virsh change-media "$name" sda --eject --config >/dev/null 2>&1 || true
    virt-xml "$name" --remove-device --disk device=cdrom >/dev/null 2>&1 || true
  fi
  run virsh autostart "$name"
  run virsh start "$name"
  [[ "$DRY_RUN" == 1 ]] && return 0
  vm_wait_ssh 600
  vm_store_admin_password "${SEC[VM_ADMIN_PASSWORD]}"
  log "VM $name is installed and reachable over SSH"
}

# vm --apply-size: CPU/RAM at the next restart, disks grown online (grow only).
vm_apply_size() {
  local name="${CFG[D_VM_NAME]}" vmdir="${CFG[BASE_DIR]}/vm" cur
  vm_exists || die "VM $name does not exist"
  run virsh setvcpus "$name" "${CFG[VM_VCPUS]}" --maximum --config
  run virsh setvcpus "$name" "${CFG[VM_VCPUS]}" --config
  run virsh setmaxmem "$name" "${CFG[VM_RAM_MB]}M" --config
  run virsh setmem "$name" "${CFG[VM_RAM_MB]}M" --config
  local dev file gb
  for dev in vda vdb; do
    case "$dev" in vda) file="$vmdir/$name-os.qcow2" gb="${CFG[VM_OS_DISK_GB]}";; vdb) file="$vmdir/$name-data.qcow2" gb="${CFG[VM_DATA_DISK_GB]}";; esac
    [[ -f "$file" ]] || continue
    cur=$(( $(qemu-img info --output=json -U "$file" | jq '."virtual-size"') / 1024 / 1024 / 1024 ))
    if ((gb < cur)); then die "$dev: shrinking from ${cur} GB to ${gb} GB is not supported (rebuild and restore instead)"; fi
    if ((gb > cur)); then
      log "growing $dev from ${cur} GB to ${gb} GB (online)"
      run virsh blockresize "$name" "$dev" "${gb}G"
    fi
  done
  log "growing filesystems inside the VM"
  phase_harden storage-only
  if confirm "CPU/RAM changes need a VM restart (a short outage). Restart now?"; then
    run virsh shutdown "$name"; vm_wait_off "$name" || die "VM did not shut down within 2 minutes"
    run virsh start "$name"; vm_wait_ssh 300
  else
    info "restart the VM later inside the maintenance window (${CFG[MAINTENANCE_WINDOW]}): fswpctl --service ${CFG[SERVICE_NAME]} restart-vm"
  fi
}

vm_wait_off() {
  for _ in $(seq 1 60); do
    [[ "$(virsh domstate "$1" 2>/dev/null)" == "shut off" ]] && return 0
    sleep 2
  done
  return 1
}

# vm --recreate: new OS disk, data disk (database, wp-content) kept (PLAN.md §10.6, §16)
vm_recreate() {
  local name="${CFG[D_VM_NAME]}" vmdir="${CFG[BASE_DIR]}/vm"
  vm_exists || { vm_create; return; }
  confirm "Rebuild VM $name from scratch? The OS disk is deleted; the data disk (database, wp-content) is kept." || die "cancelled"
  run virsh shutdown "$name" || true
  if [[ "$DRY_RUN" != 1 ]] && ! vm_wait_off "$name"; then run virsh destroy "$name"; fi
  run virsh undefine "$name" --nvram
  run rm -f "$vmdir/$name-os.qcow2"
  [[ "$DRY_RUN" == 1 ]] || ssh-keygen -q -R "${CFG[VM_IP]}" -f "$(host_ssh_dir)/known_hosts" 2>/dev/null || true
  rm -f "$(host_secret_dir)/vm-admin-password"
  vm_create
}
