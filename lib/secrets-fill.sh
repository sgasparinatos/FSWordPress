#!/usr/bin/env bash
# Used as $EDITOR by `sops` (and once directly on a new file) to fill or rotate
# generated credentials. sops passes the path of its temporary decrypted copy.
#   FSWP_FILL_SPEC  "KEY:pw KEY:salt ..."   which keys, and what kind of value
#   FSWP_FILL_MODE  empty  = only fill keys that are empty
#                   rotate = replace the value even if one exists
set -euo pipefail
file="${1:?file}"
: "${FSWP_FILL_SPEC:?}" "${FSWP_FILL_MODE:?}"

gen() {
  local n=32
  [[ "$1" == salt ]] && n=64
  # process substitution: tr dying of SIGPIPE when head stops must not fail under pipefail
  head -c "$n" < <(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom)
}

tmp="$(mktemp "$(dirname "$file")/.fill.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
cp "$file" "$tmp"
changed=()
for item in $FSWP_FILL_SPEC; do
  key="${item%%:*}" kind="${item#*:}"
  if grep -q "^${key}=" "$tmp"; then
    current="$(sed -n "s/^${key}=//p" "$tmp" | head -1)"
    current="${current#\"}"; current="${current%\"}"
    [[ "$FSWP_FILL_MODE" == empty && -n "$current" ]] && continue
    value="$(gen "$kind")"
    awk -v k="$key" -v v="$value" 'index($0, k"=")==1 { print k"="v; next } { print }' "$tmp" >"$tmp.n" && mv "$tmp.n" "$tmp"
  else
    printf '%s=%s\n' "$key" "$(gen "$kind")" >>"$tmp"
  fi
  changed+=("$key")
done
cat "$tmp" >"$file"   # keep the original file's permissions
printf 'secrets-fill: %s value(s) set: %s\n' "${#changed[@]}" "${changed[*]:-none}" >&2
