#!/usr/bin/env bash
# Runs in the VM as root (pushed by `fswp.sh docker`). Rootless Docker for wpsvc (PLAN.md §6).
# shellcheck source=vm/lib-vm.sh
. "$(dirname "$0")/lib-vm.sh"

log "Docker apt repository (key verified on the host)"
install -d -m 0755 /etc/apt/keyrings
install -m 0644 "$BUNDLE_DIR/docker.asc" /etc/apt/keyrings/docker.asc
. /etc/os-release
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $VERSION_CODENAME stable" \
  >/etc/apt/sources.list.d/docker.list
apt-get update -q >/dev/null
apt_install docker-ce docker-ce-cli containerd.io docker-ce-rootless-extras docker-compose-plugin \
  uidmap dbus-user-session passt slirp4netns

log "root Docker daemon off (rootless only)"
systemctl disable --now --quiet docker.service docker.socket containerd.service 2>/dev/null || true
systemctl mask --quiet docker.service docker.socket 2>/dev/null || true
rm -f /var/run/docker.sock

log "cgroup delegation (resource limits work in rootless mode)"
install -D -m 0644 "$BUNDLE_DIR/static/delegate.conf" /etc/systemd/system/user@.service.d/delegate.conf
systemctl daemon-reload

uid="$(wpsvc_uid)"
loginctl enable-linger "$WPSVC"
systemctl start "user@$uid.service"
for _ in $(seq 1 30); do [[ -S "/run/user/$uid/bus" ]] && break; sleep 1; done
[[ -S "/run/user/$uid/bus" ]] || die "user session for $WPSVC did not start"

install -d -m 0750 -o "$WPSVC" -g "$WPSVC" "$BASE/docker"
install -d -m 0700 -o "$WPSVC" -g "$WPSVC" "/home/$WPSVC/.config/docker" "/home/$WPSVC/.config/systemd/user/docker.service.d"
cat >"/home/$WPSVC/.config/docker/daemon.json" <<EOF
{
  "data-root": "$BASE/docker",
  "log-driver": "journald",
  "no-new-privileges": true,
  "live-restore": false
}
EOF
# pasta networking (faster than slirp4netns); no published ports anyway (PLAN.md §6.2)
cat >"/home/$WPSVC/.config/systemd/user/docker.service.d/fswp.conf" <<'EOF'
[Service]
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_NET=pasta
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=implicit
EOF
chown -R "$WPSVC:$WPSVC" "/home/$WPSVC/.config"

if ! as_wpsvc systemctl --user is-enabled --quiet docker.service 2>/dev/null; then
  log "dockerd-rootless-setuptool.sh install"
  as_wpsvc dockerd-rootless-setuptool.sh install --skip-iptables >/var/log/fswp/docker-rootless-setup.log 2>&1 \
    || { cat /var/log/fswp/docker-rootless-setup.log >&2; die "rootless Docker setup failed"; }
fi
as_wpsvc systemctl --user daemon-reload
as_wpsvc systemctl --user enable --now --quiet docker.service
as_wpsvc systemctl --user restart docker.service
for _ in $(seq 1 30); do as_wpsvc docker info >/dev/null 2>&1 && break; sleep 1; done

info="$(as_wpsvc docker info --format '{{json .SecurityOptions}} {{.CgroupVersion}} {{.DockerRootDir}}')"
[[ "$info" == *rootless* ]] || die "Docker is not running rootless: $info"
[[ "$info" == *seccomp* ]] || die "seccomp is not active: $info"
log "rootless Docker running: $info"
