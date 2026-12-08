#!/usr/bin/env bash
# fswp.sh: build and deploy one hardened WordPress VM per service (PLAN.md).
#
#   fswp.sh --service NAME PHASE [options]
#
# On your own machine (needs sops + your age key; see PLAN.md §10.2):
#   config check [--no-secrets]   validate settings (and credentials) and stop
#   config show                   print every setting with its final value (credentials masked)
#   config init-secrets           create/fill the encrypted credentials file
#   secrets rotate WHAT           new random value(s): db redis wp-admin salts backup vm-admin all
#   cloudflare-checklist          write the hand-applied Cloudflare steps to build/<name>/
#   images pin                    resolve image digests and download checksums into stack/images.lock
#
# On the host, as root (reads the repository only):
#   preflight                     check the host (§4.6) and the settings
#   host                          bridge, firewall, directories, SSH keys, timers
#   vm [--apply-size|--recreate]  create the VM (unattended Debian install) or resize it
#   harden                        CIS hardening, users, VM firewall
#   docker                        rootless Docker for the wpsvc user
#   stack                         build + scan images, deploy the containers, first install
#   verify                        run the automated checks of PLAN.md §13
#   all                           preflight host vm harden docker stack verify
#
# Options: --dry-run (print what would change), --allow-dirty (test VMs only), --yes
set -euo pipefail

FSWP_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
export FSWP_ROOT
# shellcheck source=lib/common.sh
. "$FSWP_ROOT/lib/common.sh"
# shellcheck source=lib/config.sh
. "$FSWP_ROOT/lib/config.sh"
# shellcheck source=lib/remote.sh
. "$FSWP_ROOT/lib/remote.sh"
for f in "$FSWP_ROOT"/host/phase-*.sh; do
  # shellcheck source=/dev/null
  . "$f"
done

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit "${1:-0}"; }

SERVICE="" ARGS=()
while (($#)); do
  case "$1" in
    --service) SERVICE="${2:?--service needs a name}"; shift 2 ;;
    --service=*) SERVICE="${1#*=}"; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --allow-dirty) ALLOW_DIRTY=1; shift ;;
    --yes) FSWP_YES=1; shift ;;
    -h|--help) usage 0 ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
export DRY_RUN ALLOW_DIRTY FSWP_YES
((${#ARGS[@]})) || usage 1
[[ -n "$SERVICE" ]] || die "--service NAME is required"
PHASE="${ARGS[0]}"; ARGS=("${ARGS[@]:1}")

# load_config [secrets]: settings (+ credentials), validate, derive. Exits on errors.
load_config() {
  cfg_load "$SERVICE"
  [[ "${1:-}" == secrets ]] && cfg_load_secrets "$SERVICE"
  cfg_validate
  cfg_report || die "fix the settings above, then run again (nothing was changed)"
  cfg_derive
}

host_deploy_guard() {
  need_root
  git_require_clean
}

case "$PHASE" in
  config)
    sub="${ARGS[0]:-check}"
    case "$sub" in
      check)
        if [[ " ${ARGS[*]} " == *" --no-secrets "* ]]; then load_config; else load_config secrets; fi
        if ((SECRETS_LOADED)); then log "services/$SERVICE.conf and its credentials are valid"
        else log "services/$SERVICE.conf is valid (credentials not checked)"; fi ;;
      show) cfg_load "$SERVICE"; cfg_load_secrets "$SERVICE"; cfg_validate; cfg_report || true; cfg_derive; cfg_show ;;
      init-secrets) cfg_load "$SERVICE"; secrets_init "$SERVICE" ;;
      *) die "config: unknown '$sub' (check, show, init-secrets)" ;;
    esac ;;
  secrets)
    [[ "${ARGS[0]:-}" == rotate ]] || die "usage: secrets rotate WHAT"
    cfg_load "$SERVICE"; secrets_rotate "$SERVICE" "${ARGS[1]:?what to rotate}" ;;
  cloudflare-checklist) load_config; phase_cloudflare_checklist ;;
  images)
    [[ "${ARGS[0]:-}" == pin ]] || die "usage: images pin"
    load_config; images_pin ;;
  preflight) load_config secrets; need_root; phase_preflight ;;
  host)      load_config secrets; host_deploy_guard; phase_host ;;
  vm)        load_config secrets; host_deploy_guard; phase_vm "${ARGS[@]}" ;;
  harden)    load_config secrets; host_deploy_guard; phase_harden ;;
  docker)    load_config secrets; host_deploy_guard; phase_docker ;;
  stack)     load_config secrets; host_deploy_guard; phase_stack ;;
  verify)    load_config secrets; need_root; phase_verify "${ARGS[@]}" ;;
  all)
    load_config secrets; host_deploy_guard
    phase_preflight; phase_host; phase_vm; phase_harden; phase_docker; phase_stack; phase_verify ;;
  *) die "unknown phase '$PHASE' (fswp.sh --help)" ;;
esac
