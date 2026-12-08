# shellcheck shell=bash
# Shared by the scripts that run INSIDE the VM as root (pushed by the host).
set -euo pipefail
umask 022

log()  { printf '==> %s\n' "$*" >&2; }
warn() { printf 'WARN %s\n' "$*" >&2; }
die()  { printf 'ERROR %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "must run as root"
BUNDLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$BUNDLE_DIR/fswp.env"     # settings only (shell-quoted by the host), never credentials

# shellcheck disable=SC2034  # used by the scripts that source this file
SVC="$SERVICE_NAME"
BASE="$BASE_DIR"
WPSVC=wpsvc

wpsvc_uid() { id -u "$WPSVC"; }

# Container uid N -> uid on the VM (rootless Docker, PLAN.md §6.4)
map_uid() {
  local start; start="$(awk -F: -v u="$WPSVC" '$1==u {print $2; exit}' /etc/subuid)"
  [[ -n "$start" ]] || die "no /etc/subuid entry for $WPSVC"
  echo $(( start + $1 - 1 ))
}

as_wpsvc() {
  local uid; uid="$(wpsvc_uid)"
  runuser -u "$WPSVC" -- env HOME="/home/$WPSVC" XDG_RUNTIME_DIR="/run/user/$uid" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
    DOCKER_HOST="unix:///run/user/$uid/docker.sock" PATH=/usr/local/bin:/usr/bin:/bin "$@"
}

# .env holds the deployed settings (root-owned); state/plugins.env holds the plugin lock,
# which the automatic relock (running as wpsvc) must be able to change.
compose() {
  as_wpsvc docker compose --project-directory "$BASE/stack" -f "$BASE/stack/compose.yaml" \
    --env-file "$BASE/stack/.env" --env-file "$BASE/state/plugins.env" "$@"
}

apt_install() {
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "$@" >/dev/null
}

# install_file SRC DEST MODE: copy only when different; return 0 if changed
install_file() {
  if [[ -f "$2" ]] && cmp -s "$1" "$2"; then return 1; fi
  install -D -m "$3" "$1" "$2"
}
