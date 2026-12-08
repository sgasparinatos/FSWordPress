#!/usr/bin/env bash
# Tests for the settings parser and validator (PLAN.md §10.5, check V16). No root, no network.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
pass=0 fail=0
ok()  { printf 'ok   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf 'FAIL %s\n%s\n' "$1" "${2:-}" | sed '2,$s/^/     /'; fail=$((fail+1)); }

# sandbox: copy of the repository parts the parser needs
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
cp -a "$ROOT/lib" "$SB/"; mkdir -p "$SB/stack" "$SB/services" "$SB/hosts"
cp "$ROOT/stack/smtp-presets.conf" "$SB/stack/"

# check NAME CONF_CONTENT EXPECTED_REGEX|"VALID"
check() {
  local name="$1" content="$2" expect="$3" out
  printf '%s\n' "$content" >"$SB/services/tt.conf"
  out="$(FSWP_ROOT="$SB" FSWP_HOST=nohost bash -c 'set -eo pipefail; 
      . "$FSWP_ROOT/lib/common.sh"; . "$FSWP_ROOT/lib/config.sh"
      cfg_load tt; cfg_validate; cfg_report || exit 3; cfg_derive' 2>&1)"
  local rc=$?
  if [[ "$expect" == VALID ]]; then
    ((rc == 0)) && ok "$name" || bad "$name" "$out"
  else
    ((rc != 0)) && grep -qE "$expect" <<<"$out" && ok "$name" || bad "$name (expected /$expect/)" "$out"
  fi
}

base="$(sed 's/^SERVICE_NAME=.*/SERVICE_NAME="tt"/' "$ROOT/services/minimal.conf")"

check "minimal.conf is valid" "$base" VALID
check "example.conf is valid" "$(sed 's/^SERVICE_NAME=.*/SERVICE_NAME="tt"/' "$ROOT/services/example.conf")" VALID
check "typo in a key" "$base"$'\nSITE_DOMIAN="x.example.com"' "unknown key SITE_DOMIAN"
check "password in the settings file" "$base"$'\nDB_PASSWORD="hunter2"' "DB_PASSWORD must not be in this file"
check "host key in the settings file" "$base"$'\nHOST_WAN_IF="eth0"' "belongs in hosts/"
check "unquoted value with spaces" "$base"$'\nSITE_TAGLINE=two words' "must be in double quotes"
check "command substitution" "$base"$'\nSITE_TAGLINE="$(id)"' "command substitution"
check "other variables" "$base"$'\nSITE_TAGLINE="${HOME}"' "only variable allowed"
check "key set twice" "$base"$'\nSITE_TITLE="Again"' "set twice"
check "SERVICE_NAME vs file name" "$(sed 's/^SERVICE_NAME=.*/SERVICE_NAME="other"/' "$ROOT/services/minimal.conf")" "must match"
check "SERVICE_NAME too long" "$(sed 's/^SERVICE_NAME=.*/SERVICE_NAME="averyveryverylongname"/' "$ROOT/services/minimal.conf")" "SERVICE_NAME"
check "domain outside the zone" "$(sed 's/^SITE_DOMAIN=.*/SITE_DOMAIN="www.other.org"/' <<<"$base")" "not inside CF_ZONE"
check "VM_IP outside the subnet" "$(sed 's/^VM_IP=.*/VM_IP="10.67.0.10"/' <<<"$base")" "VM_IP is not inside VM_SUBNET"
check "network address with host bits" "$(sed 's|^VM_SUBNET=.*|VM_SUBNET="10.66.0.5/24"|' <<<"$base")" "not a network address"
check "disk too small" "$base"$'\nVM_OS_DISK_GB="20"' "VM_OS_DISK_GB"
check "memory limits exceed RAM" "$base"$'\nVM_RAM_MB="2048"' "exceed VM_RAM_MB"
check "GA without consent plugin" "$base"$'\nGA_ENABLED="yes"\nGA_MEASUREMENT_ID="G-ABCDEF1234"' "CONSENT_PLUGIN"
check "GA with consent plugin" "$base"$'\nGA_ENABLED="yes"\nGA_MEASUREMENT_ID="G-ABCDEF1234"\nCONSENT_PLUGIN="complianz-gdpr@7.0.0"' VALID
check "bad GA id" "$base"$'\nGA_ENABLED="yes"\nGA_MEASUREMENT_ID="UA-123"\nCONSENT_PLUGIN="x@1"' "GA_MEASUREMENT_ID must look like"
check "custom SMTP needs host" "$(sed 's/^SMTP_PROVIDER=.*/SMTP_PROVIDER="custom"/' <<<"$base")" "SMTP_HOST is required"
check "production needs off-site repo" "$(sed '/^BACKUP_OFFSITE_REPO=/d' <<<"$base")" "BACKUP_OFFSITE_REPO is required"
check "super bot fight on free" "$base"$'\nCF_BOT_MODE="super-bot-fight"' "needs CF_PLAN pro"
check "vulnscan before backup" "$base"$'\nVULN_SCAN_TIME="01:00"' "must be after BACKUP_TIME"
check "bad LV list" "$base"$'\nVM_LV_SIZES="root=6 var=6"' "must list all of"
check "crowdsec not yet" "$base"$'\nCROWDSEC_ENABLED="yes"' "CROWDSEC_ENABLED must be one of"
check "redis enabled" "$base"$'\nREDIS_ENABLED="yes"' VALID
check "redis maxmemory too big" "$base"$'\nREDIS_ENABLED="yes"\nREDIS_MAXMEMORY="1g"' "REDIS_MAXMEMORY must be below"
check "bad pubkey" "$base"$'\nVM_ADMIN_SSH_PUBKEY="not-a-key"' "SSH public key"

# overlapping subnets between two services
printf '%s\n' "$(sed 's/^SERVICE_NAME=.*/SERVICE_NAME="o"/' <<<"$base")" >"$SB/services/o.conf"
check "overlapping VM_SUBNET" "$base" "overlaps o.conf"
rm -f "$SB/services/o.conf"

# derived values
printf '%s\n' "$base"$'\nREDIS_ENABLED="yes"\nEGRESS_ALLOW_EXTRA="api.stripe.com *.example.net"' >"$SB/services/tt.conf"
out="$(FSWP_ROOT="$SB" FSWP_HOST=nohost bash -c 'set -eo pipefail; . "$FSWP_ROOT/lib/common.sh"; . "$FSWP_ROOT/lib/config.sh"
  cfg_load tt; cfg_validate; cfg_report; cfg_derive
  printf "%s\n" "${CFG[D_COMPOSE_PROFILES]}" "${CFG[D_FPM_CHILDREN]}" "${CFG[D_2FA_ROLES]:-none}" "${CFG[SMTP_HOST]}" "${CFG[D_SQUID_ALLOW]//$'"'"'\n'"'"'/,}" "${CFG[DB_TABLE_PREFIX]}" "${CFG[D_FIRST_INSTALL_PLUGINS]}"' 2>/dev/null)"
mapfile -t d <<<"$out"
[[ "${d[0]}" == worker,redis ]] && ok "compose profiles" || bad "compose profiles: ${d[0]}"
[[ "${d[1]}" == 2 ]] && ok "PHP-FPM children auto = 2" || bad "PHP-FPM children: ${d[1]}"
[[ "${d[2]}" == none ]] && ok "2FA auto = none while Access is on" || bad "2FA roles: ${d[2]}"
[[ "${d[3]}" == smtp-relay.brevo.com ]] && ok "SMTP preset applied" || bad "SMTP host: ${d[3]}"
[[ "${d[4]}" == *".example.net"* && "${d[4]}" == *challenges.cloudflare.com* ]] && ok "egress allow-list" || bad "allow-list: ${d[4]}"
[[ "${d[5]}" =~ ^wp_[0-9a-f]{4}_$ ]] && ok "table prefix derived" || bad "table prefix: ${d[5]}"
[[ "${d[6]}" == *redis-cache* ]] && ok "redis-cache added to first-install plugins" || bad "plugins: ${d[6]}"

# every template renders without unknown placeholders
out="$(FSWP_ROOT="$ROOT" FSWP_HOST=nohost bash -c 'set -eo pipefail; 
  . "$FSWP_ROOT/lib/common.sh"; . "$FSWP_ROOT/lib/config.sh"
  cfg_load example; cfg_validate; cfg_report || exit 1; cfg_derive
  for k in D_IMG_WORDPRESS D_IMG_NGINX D_IMG_WAF D_IMG_EGRESS_PROXY D_IMG_MYSQL D_IMG_CLOUDFLARED D_IMG_REDIS; do CFG[$k]=fswp/x:test; done
  CFG[D_PARTMAN_RECIPE]=r CFG[D_AUTHORIZED_KEYS_B64]=k CFG[D_VM_DNS_NFT]="1.1.1.1, 9.9.9.9" CFG[D_REBOOT_TIME]=03:00
  CFG[D_HOST_FSOPS_PUB]=k CFG[D_WAN_IF]=eth0 CFG[D_NFT_BRIDGES]="elements = { \"br-x\" }" CFG[D_NFT_SUBNETS]="elements = { 10.66.0.0/24 }"
  CFG[D_NFT_FWD_ALLOW]="" CFG[D_HOST_ADMIN_NET]=192.168.1.0/24 CFG[D_FSWP_ROOT]=/opt/fswp
  . "$FSWP_ROOT/host/phase-checklist.sh"; CFG[D_ALL_HOSTS]=x
  out="$(mktemp -d)"
  for t in $(find "$FSWP_ROOT" -name "*.tmpl" -not -path "*/build/*"); do
    [[ "$t" == *checklist.md.tmpl ]] && continue
    render "$t" "$out/$(basename "$t")" || exit 1
  done
  phase_cloudflare_checklist >/dev/null 2>&1 || exit 1
  ! grep -rl "{{" "$out"' 2>&1)"
[[ $? == 0 ]] && ok "all templates render" || bad "template rendering" "$out"
rm -rf "$ROOT/build/example"

# ── credentials workflow with a stand-in for sops (no real encryption) ──
mkdir -p "$SB/fakebin"
cat >"$SB/fakebin/sops" <<'SOPS'
#!/usr/bin/env bash
# Test double: "encrypted" = has a sops_mac line. Mimics sops' edit/encrypt/decrypt calls used by fswp.
case "$1" in
  --decrypt) grep -v '^sops_' "$2" ;;
  --encrypt) [[ "$2" == --in-place ]] && echo "sops_mac=FAKE" >>"$3" ;;
  *) f="$1"; t="$(mktemp)"; grep -v '^sops_' "$f" >"$t"; before="$(sha256sum <"$t")"
     $EDITOR "$t"; [[ "$(sha256sum <"$t")" == "$before" ]] && { rm -f "$t"; exit 200; }
     { cat "$t"; echo "sops_mac=FAKE"; } >"$f"; rm -f "$t" ;;
esac
SOPS
chmod +x "$SB/fakebin/sops"
cp "$ROOT/services/example.secrets.env.template" "$SB/services/"
printf 'creation_rules:\n  - path_regex: x\n    age: age1test\n' >"$SB/.sops.yaml"
cp "$ROOT/lib/secrets-fill.sh" "$SB/lib/"
printf '%s\n' "$base" >"$SB/services/tt.conf"
sec() { PATH="$SB/fakebin:$PATH" FSWP_ROOT="$SB" FSWP_HOST=nohost bash -c "set -eo pipefail; . \"\$FSWP_ROOT/lib/common.sh\"; . \"\$FSWP_ROOT/lib/config.sh\"; $1" 2>&1; }
out="$(sec 'cfg_load tt; secrets_init tt')"
f="$SB/services/tt.secrets.env"
if grep -q '^sops_mac=' "$f" && [[ "$(grep -c '^DB_PASSWORD=[A-Za-z0-9]\{32\}$' "$f")" == 1 ]] && [[ "$(grep -c '^WP_AUTH_KEY=[A-Za-z0-9]\{64\}$' "$f")" == 1 ]] \
   && grep -q '^SMTP_USER=<from your provider>$' "$f"; then ok "init-secrets: generated values filled, placeholders kept, file encrypted"
else bad "init-secrets" "$out"; fi
old="$(grep '^DB_PASSWORD=' "$f")"; oldvm="$(grep '^VM_ADMIN_PASSWORD=' "$f")"
sec 'cfg_load tt; secrets_rotate tt db' >/dev/null
[[ "$(grep '^DB_PASSWORD=' "$f")" != "$old" && "$(grep '^VM_ADMIN_PASSWORD=' "$f")" == "$oldvm" ]] \
  && ok "secrets rotate db changes only the DB passwords" || bad "secrets rotate db"
out="$(sec 'cfg_load tt; cfg_load_secrets tt; cfg_validate; cfg_report')"
grep -q 'SMTP_USER still has its placeholder' <<<"$out" && grep -q 'CF_TUNNEL_TOKEN still has its placeholder' <<<"$out" \
  && ok "placeholders are reported after decryption" || bad "placeholder check" "$out"
sed -i 's/^SMTP_USER=.*/SMTP_USER=apikey/; s/^SMTP_PASSWORD=.*/SMTP_PASSWORD=p`w$(x)/; s/^CF_TUNNEL_TOKEN=.*/CF_TUNNEL_TOKEN=tok/; s/^TURNSTILE_SECRET_KEY=.*/TURNSTILE_SECRET_KEY=ts/; s/^VULN_SCAN_API_TOKEN=.*/VULN_SCAN_API_TOKEN=wps/' "$f"
out="$(sec 'cfg_load tt; cfg_load_secrets tt; cfg_validate; cfg_report && printf "%s" "${SEC[SMTP_PASSWORD]}"')"
[[ "$out" == *'p`w$(x)' ]] && ok "credentials load; special characters in a password are kept as data" || bad "credentials load" "$out"
grep -v '^sops_' "$f" >"$f.plain"; mv "$f.plain" "$f"
out="$(sec 'cfg_load tt; cfg_load_secrets tt; cfg_validate; cfg_report')"
grep -q 'is not encrypted' <<<"$out" && ok "unencrypted credentials file refused" || bad "unencrypted refused" "$out"
"$ROOT/tools/check-secrets-encrypted.sh" "$SB" >/dev/null 2>&1 && bad "check-secrets-encrypted should fail" || ok "pre-commit check catches the unencrypted file"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
((fail == 0))
