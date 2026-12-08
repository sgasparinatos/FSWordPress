# shellcheck shell=bash
# harden, docker, stack: build a bundle on the host, push it to the VM, run the
# matching vm/*.sh as root (PLAN.md §5, §6, §7). The bundle is removed afterwards.

DOCKER_GPG_FPR="9DC858229FC7DD38854AE2D88D81803C0EBFCD88"   # Docker's apt signing key

# bundle_new: fresh private directory with the VM scripts and the settings
bundle_new() {
  BUNDLE="$(secure_tmpdir)"
  cp -a "$FSWP_ROOT/vm/." "$BUNDLE/"
  cfg_env_file >"$BUNDLE/fswp.env"
  install -d -m 0700 "$BUNDLE/rendered" "$BUNDLE/secrets"
}

bundle_push_and_run() {
  local script="$1"; shift
  vm_push_dir "$BUNDLE"
  local rc=0
  vm_run_script "$script" "$@" || rc=$?
  vm_cleanup_run_dir
  secure_rmdir "$BUNDLE"
  ((rc == 0)) || die "$script failed in the VM (exit $rc); see the output above"
}

render_vm_templates() {
  local t
  CFG[D_VM_DNS_NFT]="${CFG[VM_DNS]// /, }"
  CFG[D_REBOOT_TIME]="$(sed -E 's/^[A-Za-z]+ ([0-9:]+)-.*/\1/' <<<"${CFG[MAINTENANCE_WINDOW]}")"
  CFG[D_HOST_FSOPS_PUB]="$(cat "$(host_ssh_dir)/fsops_ed25519.pub")"
  for t in "$FSWP_ROOT"/vm/templates/*.tmpl; do
    render "$t" "$BUNDLE/rendered/$(basename "$t" .tmpl)"
  done
}

# fetch_pinned NAME DEST: a download listed in stack/images.lock, checksum-verified
fetch_pinned() {
  local name="$1" dest="$2" line url sha
  line="$(awk -v n="$name" '$1=="file" && $2==n {print; exit}' "$FSWP_ROOT/stack/images.lock" 2>/dev/null)"
  [[ -n "$line" ]] || die "stack/images.lock has no entry for $name; run 'fswp.sh --service ${CFG[SERVICE_NAME]} images pin' on your machine and commit"
  read -r _ _ _ url sha <<<"$line"
  local cache; cache="${CFG[BASE_DIR]}/cache/$(basename "$url")"
  if [[ ! -f "$cache" ]] || ! echo "$sha  $cache" | sha256sum -c --status; then
    curl -fsSL -o "$cache" "$url" || die "download failed: $url"
  fi
  echo "$sha  $cache" | sha256sum -c --status || die "checksum mismatch for $name ($url)"
  cp "$cache" "$dest"
}

phase_harden() {
  local mode="${1:-full}"
  log "harden: ${mode} (CIS ${CFG[CIS_PROFILE]}, users, SSH, firewall)"
  bundle_new
  render_vm_templates
  if [[ "$mode" == full ]]; then
    fetch_pinned debian-cis "$BUNDLE/debian-cis.tar.gz"
    # VM admin password rotation (secrets rotate vm-admin): the VM gets the new hash
    if [[ "$(vm_current_admin_password)" != "${SEC[VM_ADMIN_PASSWORD]}" ]]; then
      printf '%s' "${SEC[VM_ADMIN_PASSWORD]}" | openssl passwd -6 -stdin >"$BUNDLE/secrets/vm-admin-hash"
    fi
  fi
  bundle_push_and_run harden.sh "$mode"
  [[ "$mode" == full ]] && vm_store_admin_password "${SEC[VM_ADMIN_PASSWORD]}"
  if [[ "$mode" == full && "$DRY_RUN" != 1 ]]; then
    vm_ssh 'cat /var/log/fswp/cis-audit-summary.txt 2>/dev/null' >"${CFG[BASE_DIR]}/reports/cis-audit-summary.txt" || true
    info "CIS audit summary: ${CFG[BASE_DIR]}/reports/cis-audit-summary.txt"
  fi
  log "harden done"
}

phase_docker() {
  log "docker: rootless Docker for wpsvc"
  bundle_new
  render_vm_templates
  local gpg; gpg="$(secure_tmpdir)"
  curl -fsSL -o "$gpg/docker.asc" https://download.docker.com/linux/debian/gpg || die "could not download Docker's apt key"
  gpg --show-keys --with-colons "$gpg/docker.asc" | grep -q "^fpr:::::::::$DOCKER_GPG_FPR:" \
    || { secure_rmdir "$gpg"; die "Docker apt key fingerprint does not match $DOCKER_GPG_FPR"; }
  cp "$gpg/docker.asc" "$BUNDLE/docker.asc"; secure_rmdir "$gpg"
  bundle_push_and_run docker.sh
  log "docker done"
}

# Credentials for the containers, one directory per consumer (PLAN.md §10.7).
# The VM script chowns each directory to that container's mapped uid.
stack_secrets() {
  local s="$BUNDLE/secrets"
  install -d -m 0700 "$s/wp" "$s/wpcli" "$s/mysql" "$s/redis" "$s/cloudflared"
  w() { (umask 077 && printf '%s' "$2" >"$s/$1"); }
  w wp/db_password "${SEC[DB_PASSWORD]}"
  w wp/smtp_password "${SEC[SMTP_PASSWORD]}"
  w wp/smtp_user "${SEC[SMTP_USER]}"
  w wp/turnstile_secret "${SEC[TURNSTILE_SECRET_KEY]}"
  w wp/redis_password "${SEC[REDIS_PASSWORD]}"
  w wp/wp_salts "AUTH_KEY=${SEC[WP_AUTH_KEY]}
SECURE_AUTH_KEY=${SEC[WP_SECURE_AUTH_KEY]}
LOGGED_IN_KEY=${SEC[WP_LOGGED_IN_KEY]}
NONCE_KEY=${SEC[WP_NONCE_KEY]}
AUTH_SALT=${SEC[WP_AUTH_SALT]}
SECURE_AUTH_SALT=${SEC[WP_SECURE_AUTH_SALT]}
LOGGED_IN_SALT=${SEC[WP_LOGGED_IN_SALT]}
NONCE_SALT=${SEC[WP_NONCE_SALT]}"
  w wpcli/admin_user "${SEC[WP_ADMIN_USER]}"
  w wpcli/admin_password "${SEC[WP_ADMIN_PASSWORD]}"
  w wpcli/extra_users "${SEC[WP_EXTRA_USERS]}"
  w mysql/root_password "${SEC[DB_ROOT_PASSWORD]}"
  w mysql/db_password "${SEC[DB_PASSWORD]}"
  w redis/redis_password "${SEC[REDIS_PASSWORD]}"
  w cloudflared/tunnel_token "${SEC[CF_TUNNEL_TOKEN]}"
}

render_stack() {
  local out="$BUNDLE/stack" f
  install -d "$out"
  cp "$FSWP_ROOT/stack/compose.yaml" "$out/compose.yaml"
  render "$FSWP_ROOT/stack/env.tmpl" "$out/.env"
  for f in nginx/nginx.conf nginx/php.conf waf/nginx.conf waf/default.conf waf/proxy.conf waf/setup.conf \
           waf/fswp-crs.conf waf/modsec-override.conf egress-proxy/squid.conf egress-proxy/allowed-domains \
           smtp-forward/nginx.conf redis/redis.conf; do
    if [[ -f "$FSWP_ROOT/stack/$f.tmpl" ]]; then render "$FSWP_ROOT/stack/$f.tmpl" "$out/$f"
    else install -D -m 0644 "$FSWP_ROOT/stack/$f" "$out/$f"; fi
  done
  install -d "$out/wordpress"
  wp_settings_json >"$out/wordpress/wp-settings.json"
  install -d "$out/waf"
  if [[ -n "${CFG[WAF_EXCLUSIONS_FILE]}" ]]; then
    cp "$FSWP_ROOT/${CFG[WAF_EXCLUSIONS_FILE]}" "$out/waf/exclusions.conf"
  else
    printf '# No extra exclusions (WAF_EXCLUSIONS_FILE is empty)\n' >"$out/waf/exclusions.conf"
  fi
}

# Settings WordPress reads at runtime (wp-config.php, mu-plugins). Built with jq so
# titles or names with quotes, apostrophes or $ are escaped correctly. No credentials.
wp_settings_json() {
  jq -n \
    --arg service "${CFG[SERVICE_NAME]}" --arg environment "${CFG[D_WP_ENVIRONMENT_TYPE]}" \
    --arg site_domain "${CFG[SITE_DOMAIN]}" --arg db_name "${CFG[DB_NAME]}" --arg db_user "${CFG[DB_USER]}" \
    --arg table_prefix "${CFG[DB_TABLE_PREFIX]}" --arg cron_mode "${CFG[WP_CRON_MODE]}" \
    --arg accessible_hosts "${CFG[D_WP_ACCESSIBLE_HOSTS]}" \
    --argjson redis_enabled "$([[ ${CFG[REDIS_ENABLED]} == yes ]] && echo true || echo false)" \
    --arg redis_user "${CFG[REDIS_USER]}" \
    --arg smtp_host "${CFG[SMTP_HOST]}" --argjson smtp_port "${CFG[SMTP_PORT]}" --arg smtp_encryption "${CFG[SMTP_ENCRYPTION]}" \
    --arg smtp_from "${CFG[SMTP_FROM]}" --arg smtp_from_name "${CFG[SMTP_FROM_NAME]}" \
    --argjson ga_enabled "$([[ ${CFG[GA_ENABLED]} == yes && ${CFG[GA_METHOD]} == gtag ]] && echo true || echo false)" \
    --arg ga_id "${CFG[GA_MEASUREMENT_ID]}" --arg ga_consent "${CFG[GA_CONSENT_MODE]}" \
    --argjson ga_exclude_logged_in "$([[ ${CFG[GA_EXCLUDE_LOGGED_IN]} == yes ]] && echo true || echo false)" \
    --argjson turnstile_enabled "$([[ ${CFG[TURNSTILE_ENABLED]} == yes ]] && echo true || echo false)" \
    --arg turnstile_site_key "${CFG[TURNSTILE_SITE_KEY]}" \
    --arg twofa_roles "${CFG[D_2FA_ROLES]}" \
    --argjson xmlrpc "$([[ ${CFG[WP_XMLRPC]} == on ]] && echo true || echo false)" \
    --argjson app_passwords "$([[ ${CFG[WP_APP_PASSWORDS]} == on ]] && echo true || echo false)" \
    '{service:$service, environment:$environment, site_domain:$site_domain,
      db_name:$db_name, db_user:$db_user, table_prefix:$table_prefix, cron_mode:$cron_mode,
      accessible_hosts:$accessible_hosts, redis_enabled:$redis_enabled, redis_user:$redis_user,
      smtp:{host:$smtp_host, port:$smtp_port, encryption:$smtp_encryption, from:$smtp_from, from_name:$smtp_from_name},
      ga:{enabled:$ga_enabled, id:$ga_id, consent_mode:$ga_consent, exclude_logged_in:$ga_exclude_logged_in},
      turnstile:{enabled:$turnstile_enabled, site_key:$turnstile_site_key},
      twofa_roles:($twofa_roles | split(" ") | map(select(. != ""))),
      xmlrpc:$xmlrpc, app_passwords:$app_passwords}'
}

phase_stack() {
  log "stack: build images, deploy containers for ${CFG[SITE_DOMAIN]}"
  build_images                       # sets CFG[D_IMG_*] and leaves the archive in staging/
  bundle_new
  render_stack
  stack_secrets
  vm_push_dir "$BUNDLE"
  if [[ "$DRY_RUN" != 1 ]]; then
    log "copying images into the VM ($(du -h "$IMAGES_TAR" | cut -f1))"
    vm_ssh 'cat > ~/.fswp-run/images.tar' <"$IMAGES_TAR"
  fi
  local rc=0
  vm_run_script stack-apply.sh || rc=$?
  vm_cleanup_run_dir
  secure_rmdir "$BUNDLE"
  ((rc == 0)) || die "stack-apply.sh failed in the VM (exit $rc)"
  host_enable_timers
  log "stack deployed. Next: fswp.sh --service ${CFG[SERVICE_NAME]} verify"
}
