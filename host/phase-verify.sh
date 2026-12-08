# shellcheck shell=bash
# verify: the automated part of PLAN.md §13. Each check prints PASS, FAIL or HAND
# (needs a person). Report: BASE_DIR/reports/verify-<date>.md. Exit 1 if anything FAILs.

# shellcheck disable=SC2154  # colour variables come from lib/common.sh
declare -ga VERIFY_ROWS=()
VERIFY_FAILS=0

vrow() {  # vrow ID RESULT TEXT
  VERIFY_ROWS+=("| $1 | $2 | $3 |")
  case "$2" in
    PASS) printf '  %sPASS%s %-4s %s\n' "$_c_grn" "$_c_off" "$1" "$3" >&2 ;;
    FAIL) printf '  %sFAIL%s %-4s %s\n' "$_c_red" "$_c_off" "$1" "$3" >&2; ((VERIFY_FAILS++)) || true ;;
    *)    printf '  %sHAND%s %-4s %s\n' "$_c_yel" "$_c_off" "$1" "$3" >&2 ;;
  esac
}
vcheck() {  # vcheck ID TEXT CMD... : PASS if CMD succeeds
  local id="$1" text="$2"; shift 2
  if "$@" >/dev/null 2>&1; then vrow "$id" PASS "$text"; else vrow "$id" FAIL "$text"; fi
}
vnot() {    # vnot ID TEXT CMD... : PASS if CMD fails
  local id="$1" text="$2"; shift 2
  if "$@" >/dev/null 2>&1; then vrow "$id" FAIL "$text"; else vrow "$id" PASS "$text"; fi
}
vmctl() { vm_sudo /usr/local/sbin/fswp-vmctl "$@"; }
in_waf() { vmctl compose exec -T waf sh -c "$1"; }

phase_verify() {
  [[ "$DRY_RUN" == 1 ]] && { info "[dry-run] verify skipped"; return 0; }
  log "verify: ${CFG[SERVICE_NAME]} (PLAN.md §13)"
  VERIFY_ROWS=() VERIFY_FAILS=0
  local s="${CFG[SITE_DOMAIN]}" host_ip lan_ip out

  # ── network direction (V1-V5, V39) ──
  host_ip="${CFG[VM_HOST_IP]}"
  lan_ip="$(ip -4 -o addr show dev "$(host_wan_if)" | awk '{print $4}' | cut -d/ -f1 | head -1)"
  vcheck V3 "host -> VM SSH works" vm_ssh true
  vnot V1 "VM cannot open TCP to the host ($host_ip:22)" vm_ssh "nc -zw3 $host_ip 22"
  [[ -n "$lan_ip" ]] && vnot V1 "VM cannot reach the host's LAN address ($lan_ip:22)" vm_ssh "nc -zw3 $lan_ip 22"
  vnot V1 "VM cannot ping the host" vm_ssh "ping -c1 -W2 $host_ip"
  vcheck V2 "VM package downloads work (_apt user, deb.debian.org)" \
    vm_sudo runuser -u _apt -- curl -fsSI --max-time 15 http://deb.debian.org/debian/
  vnot V2 "root in the VM has no direct internet access" vm_sudo curl -fsS --max-time 8 https://example.org/
  out="$(vm_sudo ss -Htlnu 2>/dev/null | awk '{print $5}' | grep -vE '^(127\.0\.0\.5[34]|127\.0\.0\.1|\[::1\]):' | sort -u | tr '\n' ' ')"
  if [[ "$out" == "${CFG[VM_IP]}:22 " ]]; then vrow V5 PASS "VM listens only on ${CFG[VM_IP]}:22"
  else vrow V5 FAIL "VM listening sockets: $out(expected only ${CFG[VM_IP]}:22)"; fi
  vcheck V39 "host forward chain defaults to drop" bash -c "nft list chain inet fswp forward | grep -q 'policy drop'"

  # ── containers (V6-V8, V10) ──
  out="$(vmctl dockerinfo 2>/dev/null)"
  [[ "$out" == *rootless* && "$out" == *seccomp* ]] && vrow V6 PASS "Docker is rootless with seccomp ($out)" || vrow V6 FAIL "Docker info: $out"
  vnot V6 "root Docker daemon is not running" vm_sudo systemctl is-active --quiet docker.service
  out="$(vmctl inspect 2>/dev/null)"
  if [[ -n "$out" ]] && ! jq -e 'select(.ro != true or (.capdrop|index("ALL")) == null or .user == "" or .user == "0" or .user == "root" or (.ports|length) > 0 or .nnp != true)' <<<"$out" >/dev/null; then
    vrow V7 PASS "all containers: read-only, CapDrop ALL, non-root, no-new-privileges, no published ports"
  else
    vrow V7 FAIL "container settings: $(jq -c 'select(.ro != true or .user == "" or (.ports|length) > 0)' <<<"$out" | tr '\n' ' ')"
  fi
  out="$(vmctl rotest 2>/dev/null)"
  grep -q 'root-writable' <<<"$out" && vrow V8 FAIL "writable root filesystem: $(grep root-writable <<<"$out" | tr '\n' ' ')" || vrow V8 PASS "no container can write to its root filesystem"
  if grep -q '^plugins ' <<<"$out"; then
    grep -q 'plugins read-only' <<<"$out" && vrow V10 PASS "plugins are read-only while locked" || vrow V10 FAIL "plugins are writable while locked"
  else
    vrow V10 HAND "plugins are unlocked right now: lock them and re-run"
  fi

  # ── WAF and request controls (V11, V25, V26) ──
  local q="'"
  out="$(in_waf "wget -q -S -O /dev/null --header 'Host: $s' 'http://127.0.0.1:8080/?id=1${q}%20OR%201=1--' 2>&1 | grep -m1 'HTTP/' || true")"
  if [[ "${CFG[WAF_MODE]}" == block ]]; then
    [[ "$out" == *403* ]] && vrow V11 PASS "SQL injection probe blocked (403)" || vrow V11 FAIL "SQL injection probe answered: $out"
  else
    vrow V11 HAND "WAF_MODE=detect: probe was not blocked ($out); check the audit log entry, switch to block after tuning"
  fi
  out="$(in_waf "for i in \$(seq 1 40); do wget -q -S -O /dev/null --header 'Host: $s' 'http://127.0.0.1:8080/?s=test' 2>&1 | grep -m1 'HTTP/'; done | grep -c 429 || true")"
  ((out > 0)) && vrow V25 PASS "search rate limit returns 429 ($out of 40)" || vrow V25 FAIL "no 429 after 40 rapid searches"
  out="$(in_waf "wget -q -S -O /dev/null --header 'Host: $s' 'http://127.0.0.1:8080/?author=1' 2>&1 | grep -m1 'HTTP/'; wget -q -S -O /dev/null --header 'Host: $s' 'http://127.0.0.1:8080/wp-json/wp/v2/users' 2>&1 | grep -m1 'HTTP/'" )"
  [[ "$(grep -c 404 <<<"$out")" == 2 ]] && vrow V26 PASS "anonymous user enumeration blocked" || vrow V26 FAIL "user enumeration: $(tr '\n' ' ' <<<"$out")"

  # ── egress (V40) ──
  vcheck V40 "WordPress reaches api.wordpress.org through the proxy" \
    vmctl compose exec -T wordpress curl -fsS -o /dev/null --max-time 15 -x http://egress-proxy:3128 https://api.wordpress.org/core/version-check/1.7/
  vnot V40 "proxy refuses a domain that is not allow-listed (example.org)" \
    vmctl compose exec -T wordpress curl -fsS -o /dev/null --max-time 10 -x http://egress-proxy:3128 https://example.org/
  vnot V40 "WordPress has no direct internet access" \
    vmctl compose exec -T wordpress curl -fsS -o /dev/null --max-time 8 --noproxy '*' https://api.wordpress.org/

  # ── WordPress (V18, V19, V21-V23) ──
  out="$(vmctl wp option get blogname 2>/dev/null | tr -d '\r')"
  [[ "$out" == "${CFG[SITE_TITLE]}" ]] && vrow V18 PASS "site title matches the settings" || vrow V18 FAIL "site title is '$out'"
  out="$(vmctl wp option get timezone_string 2>/dev/null | tr -d '\r')"
  [[ "$out" == "${CFG[SITE_TIMEZONE]}" ]] && vrow V18 PASS "time zone matches" || vrow V18 FAIL "time zone is '$out'"
  if vmctl wp eval "exit( wp_mail( '${CFG[SITE_ADMIN_EMAIL]}', 'FSWordPress verify', 'Test mail from fswp.sh verify.' ) ? 0 : 1 );" >/dev/null 2>&1; then
    vrow V19 PASS "test email accepted by the provider (check the inbox of ${CFG[SITE_ADMIN_EMAIL]})"
  else vrow V19 FAIL "WordPress could not send a test email"; fi
  if [[ "${CFG[REDIS_ENABLED]}" == yes ]]; then
    if vmctl wp redis status 2>/dev/null | grep -q 'Status: Connected'; then vrow V21 PASS "Redis object cache connected"
    else vrow V21 FAIL "Redis object cache not connected"; fi
    vnot V22 "Redis refuses the default user" vmctl compose exec -T redis redis-cli ping
  fi
  if [[ "${CFG[WP_CRON_MODE]}" == worker ]]; then
    out="$(vmctl wp eval 'echo (int) DISABLE_WP_CRON;' 2>/dev/null | tr -d '\r')"
    [[ "$out" == 1 ]] && vrow V23 PASS "DISABLE_WP_CRON is on; the cron worker runs events" || vrow V23 FAIL "DISABLE_WP_CRON is '$out'"
  fi

  # ── access and files (V34, V37) ──
  if vm_ops health 2>/dev/null | jq -e .containers >/dev/null 2>&1; then vrow V34 PASS "fsops health report works"
  else vrow V34 FAIL "fsops health report failed"; fi
  vnot V34 "fsops cannot open a shell" vm_ops bash
  out="$(vm_sudo find "${CFG[BASE_DIR]}/wp-content" -perm -o=r -type f 2>/dev/null | head -3)"
  [[ -z "$out" ]] && vrow V37 PASS "nothing under wp-content is world-readable" || vrow V37 FAIL "world-readable: $out"

  # ── edge, through Cloudflare (V12, V27, V32) ──
  local h code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://$s/")"
  [[ "$code" =~ ^(200|301|302)$ ]] && vrow V27 PASS "https://$s/ answers ($code)" || vrow V27 FAIL "https://$s/ answers $code"
  if [[ "${CFG[CF_ACCESS_ADMIN]}" == yes ]]; then
    h="$(curl -s -o /dev/null -w '%{redirect_url}' --max-time 15 "https://$s/wp-admin/")"
    [[ "$h" == *cloudflareaccess.com* ]] && vrow V12 PASS "/wp-admin goes to the Cloudflare Access login" || vrow V12 FAIL "/wp-admin redirect: '$h'"
    h="$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 15 -X POST -d action=fswp_verify "https://$s/wp-admin/admin-ajax.php")"
    [[ "$h" != *cloudflareaccess.com* && "$h" == 400* ]] && vrow V32 PASS "admin-ajax.php is public (bypass works)" || vrow V32 FAIL "admin-ajax.php: $h"
  fi
  if [[ "${CFG[WP_XMLRPC]}" == off ]]; then
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST "https://$s/xmlrpc.php")"
    [[ "$code" == 403 ]] && vrow V27 PASS "xmlrpc.php blocked" || vrow V27 FAIL "xmlrpc.php answers $code"
  fi
  curl -sI --max-time 15 "https://$s/" | grep -qi '^strict-transport-security:' \
    && vrow V27 PASS "HSTS header present" || vrow V27 FAIL "no HSTS header (Cloudflare checklist step 6)"

  # ── traceability (V13, V28) ──
  out="$(vm_ssh 'cat /var/log/fswp/cis-audit-summary.txt' 2>/dev/null | tail -3 | tr '\n' ' ')"
  vrow V13 HAND "CIS/lynis summary: ${out:-missing}. Compare failures with vm/cis/cis-exceptions.md"
  out="$(vm_ssh "grep '^D_GIT_COMMIT=' ${CFG[BASE_DIR]}/deployed.conf" 2>/dev/null | cut -d= -f2)"
  [[ "$out" == "$(git_head)" ]] && vrow V28 PASS "deployed commit = repository HEAD" || vrow V28 FAIL "deployed '$out', repository $(git_head)"

  # ── needs a person ──
  vrow V9  HAND "install a plugin from wp-admin after 'fswpctl plugins unlock'"
  vrow V14 HAND "'fswpctl restore-test' (monthly timer does this from the off-site copy)"
  vrow V15 HAND "reboot the host; the VM and stack come back with nobody logged in"
  vrow V24 HAND "Google Analytics: no request before consent (browser dev tools)"
  vrow V29 HAND "'fswpctl vulnscan' on a test service with an old plugin"
  vrow V30 HAND "pull request with a fake token is blocked by CI"
  vrow V31 HAND "decrypt a secrets file with only the recovery key"
  vrow V36 HAND "Turnstile on the comment / lost-password form"
  vrow V38 HAND "stop cloudflared; the external monitor alerts"

  local report; report="${CFG[BASE_DIR]}/reports/verify-$(date +%F-%H%M).md"
  { echo "# verify ${CFG[SERVICE_NAME]} $(date -u +%FT%TZ), commit $(git_head)"; echo
    echo "| Check | Result | Detail |"; echo "|---|---|---|"; printf '%s\n' "${VERIFY_ROWS[@]}"; } >"$report"
  info "report: $report"
  ((VERIFY_FAILS == 0)) || die "verify: $VERIFY_FAILS check(s) failed"
  log "verify: all automated checks passed"
}
