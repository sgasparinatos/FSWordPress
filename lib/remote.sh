# shellcheck shell=bash
# Host -> VM access over SSH (PLAN.md §5.2). Traffic only ever goes host -> VM.
#   fsadmin: interactive admin work, sudo WITH password (sent on stdin, never on a command line)
#   fsops:   unattended jobs, forced command, verbs only: backup-db backup-files inventory health

host_ssh_dir()  { printf '%s/ssh' "${CFG[BASE_DIR]}"; }
host_secret_dir() { printf '%s/secrets' "${CFG[BASE_DIR]}"; }

_ssh_opts() {  # _ssh_opts KEYNAME -> prints nothing, fills SSH_OPTS
  local d; d="$(host_ssh_dir)"
  SSH_OPTS=(-i "$d/$1" -o IdentitiesOnly=yes -o UserKnownHostsFile="$d/known_hosts"
            -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=10
            -o ServerAliveInterval=15 -o LogLevel=ERROR)
}

vm_ssh() {
  _ssh_opts fsadmin_ed25519
  ssh "${SSH_OPTS[@]}" "${CFG[VM_ADMIN_USER]}@${CFG[VM_IP]}" "$@"
}

vm_ops() {   # vm_ops VERB  (stdout = the verb's output stream)
  _ssh_opts fsops_ed25519
  ssh "${SSH_OPTS[@]}" "fsops@${CFG[VM_IP]}" "$1"
}

vm_wait_ssh() {
  local timeout="${1:-600}" start=$SECONDS
  log "waiting for SSH on ${CFG[VM_IP]} (up to ${timeout}s)"
  until vm_ssh true 2>/dev/null; do
    ((SECONDS - start < timeout)) || die "VM did not answer on SSH within ${timeout}s"
    sleep 5
  done
}

# The VM admin password the VM currently has. After a rotation (secrets rotate
# vm-admin) the repository holds the new one and this file still holds the old.
vm_current_admin_password() {
  local f; f="$(host_secret_dir)/vm-admin-password"
  if [[ -s "$f" ]]; then cat "$f"; else printf '%s' "${SEC[VM_ADMIN_PASSWORD]}"; fi
}

vm_store_admin_password() {
  local f; f="$(host_secret_dir)/vm-admin-password"
  (umask 077 && printf '%s' "$1" >"$f.new" && mv "$f.new" "$f")
}

# vm_sudo CMD ARGS...: run as root in the VM. The password is the first line of stdin.
vm_sudo() {
  local cmd; cmd="$(printf '%q ' "$@")"
  if [[ "$DRY_RUN" == 1 ]]; then info "[dry-run] vm: sudo $cmd"; return 0; fi
  printf '%s\n' "$(vm_current_admin_password)" | vm_ssh "sudo -S -p '' $cmd"
}

# vm_push_dir LOCALDIR: copy a directory to ~/.fswp-run in the VM (fresh, mode 700).
vm_push_dir() {
  local src="$1"
  if [[ "$DRY_RUN" == 1 ]]; then info "[dry-run] push $src -> vm:~/.fswp-run"; return 0; fi
  tar -C "$src" -cf - . | vm_ssh 'umask 077; rm -rf ~/.fswp-run && mkdir ~/.fswp-run && tar -xf - -C ~/.fswp-run'
}

vm_cleanup_run_dir() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  vm_ssh 'if [ -d ~/.fswp-run ]; then find ~/.fswp-run -type f -exec shred -u {} + 2>/dev/null; rm -rf ~/.fswp-run; fi' || true
}

# vm_run_script SCRIPT ARGS...: run a script from the pushed bundle as root.
vm_run_script() {
  local script="$1"; shift
  vm_sudo bash -c 'cd "$HOME/.fswp-run" 2>/dev/null || cd "/home/$SUDO_USER/.fswp-run"; exec bash "./$0" "$@"' "$script" "$@"
}
