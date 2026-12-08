#!/usr/bin/env bash
# Validates stack/compose.yaml with a .env rendered from services/example.conf (no Docker daemon needed).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FSWP_ROOT="$ROOT" FSWP_HOST=nohost T="$T" bash -c '
  . "$FSWP_ROOT/lib/common.sh"; . "$FSWP_ROOT/lib/config.sh"
  cfg_load example; cfg_validate; cfg_report 2>/dev/null || exit 1; cfg_derive
  CFG[BASE_DIR]="$T/base"
  for k in D_IMG_WORDPRESS D_IMG_NGINX D_IMG_WAF D_IMG_EGRESS_PROXY D_IMG_MYSQL D_IMG_CLOUDFLARED D_IMG_REDIS; do CFG[$k]="fswp/test:1"; done
  CFG[D_COMPOSE_PROFILES]="worker,redis"
  render "$FSWP_ROOT/stack/env.tmpl" "$T/.env"'
echo "PLUGINS_RO=true" >"$T/plugins.env"
for p in true false; do
  echo "PLUGINS_RO=$p" >"$T/plugins.env"
  docker compose -f "$ROOT/stack/compose.yaml" --project-directory "$T" --env-file "$T/.env" --env-file "$T/plugins.env" config -q
  ro="$(docker compose -f "$ROOT/stack/compose.yaml" --project-directory "$T" --env-file "$T/.env" --env-file "$T/plugins.env" config --format json \
        | jq -r '.services.wordpress.volumes[] | select(.target == "/var/www/html/wp-content/plugins") | (.read_only // false)')"
  [[ "$ro" == "$p" ]] || { echo "PLUGINS_RO=$p but the plugins mount has read_only=$ro" >&2; exit 1; }
done
echo "compose.yaml valid; plugins mount follows PLUGINS_RO"
