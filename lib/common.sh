# shellcheck shell=bash
# Shared helpers for fswp.sh and fswpctl (host side and admin machine).
# Sourced, never executed.

FSWP_ROOT="${FSWP_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
DRY_RUN="${DRY_RUN:-0}"

if [[ -t 2 ]]; then
  _c_red=$'\e[31m' _c_yel=$'\e[33m' _c_grn=$'\e[32m' _c_dim=$'\e[2m' _c_off=$'\e[0m'
else
  _c_red='' _c_yel='' _c_grn='' _c_dim='' _c_off=''
fi

log()  { printf '%s==>%s %s\n' "$_c_grn" "$_c_off" "$*" >&2; }
info() { printf '%s    %s%s\n' "$_c_dim" "$*" "$_c_off" >&2; }
warn() { printf '%sWARN%s %s\n' "$_c_yel" "$_c_off" "$*" >&2; }
err()  { printf '%sERROR%s %s\n' "$_c_red" "$_c_off" "$*" >&2; }
die()  { err "$*"; exit 1; }

# run CMD...: execute, or only print it in --dry-run mode.
run() {
  if [[ "$DRY_RUN" == 1 ]]; then
    printf '%s[dry-run]%s %s\n' "$_c_yel" "$_c_off" "$(printf '%q ' "$@")" >&2
    return 0
  fi
  "$@"
}

need_cmd() {
  local c missing=()
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  ((${#missing[@]} == 0)) || die "missing commands: ${missing[*]} (see PLAN.md §4.1)"
}

need_root() { [[ $EUID -eq 0 ]] || die "this step must run as root on the host"; }

confirm() {
  local answer
  [[ "${FSWP_YES:-0}" == 1 ]] && return 0
  read -r -p "$1 [y/N] " answer
  [[ "$answer" == y || "$answer" == Y ]]
}

# Private temporary directory on tmpfs (decrypted values never touch a disk).
secure_tmpdir() {
  local base="${XDG_RUNTIME_DIR:-/dev/shm}"
  [[ -d "$base" && -w "$base" ]] || base=/dev/shm
  (umask 077 && mktemp -d "$base/fswp.XXXXXXXX")
}

# Remove a directory created by secure_tmpdir, overwriting files first.
secure_rmdir() {
  local d="$1"
  [[ -n "$d" && -d "$d" ]] || return 0
  find "$d" -type f -exec shred -u {} + 2>/dev/null || true
  rm -rf -- "$d"
}

# Random strings without characters that need quoting anywhere.
rand_alnum() { head -c "${1:-32}" < <(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom); }

git_head() { git -C "$FSWP_ROOT" rev-parse HEAD 2>/dev/null || echo "not-a-git-repo"; }

git_require_clean() {
  [[ "${ALLOW_DIRTY:-0}" == 1 ]] && { warn "deploying with --allow-dirty"; return 0; }
  git -C "$FSWP_ROOT" rev-parse --git-dir >/dev/null 2>&1 || die "$FSWP_ROOT is not a git checkout; deploys must come from committed code (PLAN.md §11.4)"
  [[ -z "$(git -C "$FSWP_ROOT" status --porcelain)" ]] \
    || die "uncommitted changes in $FSWP_ROOT; commit them or use --allow-dirty on a test VM (PLAN.md §11.4)"
}
