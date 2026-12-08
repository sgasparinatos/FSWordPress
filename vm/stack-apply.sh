#!/usr/bin/env bash
# Runs in the VM as root (pushed by `fswp.sh stack`). Deploys the compose stack (PLAN.md §7).
# shellcheck source=vm/lib-vm.sh
. "$(dirname "$0")/lib-vm.sh"

IN_STACK="$BUNDLE_DIR/stack"
IN_SEC="$BUNDLE_DIR/secrets"
U33="$(map_uid 33)" U999="$(map_uid 999)" U65532="$(map_uid 65532)"
STATE="$BASE/state"

# ---------------------------------------------------------------- directories
log "directories and ownership"
install -d -m 0755 -o root -g "$WPSVC" "$BASE/stack"
install -d -m 0770 -o "$WPSVC" -g "$WPSVC" "$STATE" "$BASE/tmp"
for d in plugins themes uploads languages upgrade; do
  [[ -d "$BASE/wp-content/$d" ]] || install -d -m 0750 -o "$U33" -g "$U33" "$BASE/wp-content/$d"
  chown "$U33:$U33" "$BASE/wp-content/$d"; chmod 0750 "$BASE/wp-content/$d"
done
chmod 0755 "$BASE/wp-content"
[[ -d "$BASE/mysql" ]] || install -d -m 0700 -o "$U999" -g "$U999" "$BASE/mysql"
[[ -d "$BASE/redis" ]] || install -d -m 0700 -o "$U999" -g "$U999" "$BASE/redis"
install -d -m 0711 -o root -g root "$BASE/secrets"
# Plugin lock state (WP_PLUGIN_MODE); a deploy always returns to the configured mode
echo "PLUGINS_RO=$D_PLUGINS_RO" >"$STATE/plugins.env"
chown "$WPSVC:$WPSVC" "$STATE/plugins.env"; chmod 0640 "$STATE/plugins.env"

# ---------------------------------------------------------------- DB password rotation
# The running MySQL still accepts the OLD passwords (still in BASE/secrets/mysql).
rotate_mysql() {
  local cur="$BASE/secrets/mysql" sql=""
  [[ -f "$cur/db_password" ]] || return 0
  grep -qx mysql <<<"$(compose ps --status running --services 2>/dev/null)" || return 0
  q() { printf "%s" "${1//\'/\'\'}"; }
  if ! cmp -s "$cur/db_password" "$IN_SEC/mysql/db_password"; then
    sql+="ALTER USER IF EXISTS '$(q "$DB_USER")'@'%' IDENTIFIED BY '$(q "$(cat "$IN_SEC/mysql/db_password")")';"
  fi
  if ! cmp -s "$cur/root_password" "$IN_SEC/mysql/root_password"; then
    local p; p="$(q "$(cat "$IN_SEC/mysql/root_password")")"
    sql+="ALTER USER IF EXISTS 'root'@'%' IDENTIFIED BY '$p'; ALTER USER IF EXISTS 'root'@'localhost' IDENTIFIED BY '$p';"
  fi
  [[ -n "$sql" ]] || return 0
  log "rotating MySQL passwords"
  printf '%s FLUSH PRIVILEGES;\n' "$sql" | compose exec -T mysql sh -c 'MYSQL_PWD="$(cat /run/secrets/db_root_password)" exec mysql -uroot' \
    || die "MySQL password rotation failed; the old passwords are still valid, nothing else changed"
}
rotate_mysql

# ---------------------------------------------------------------- credentials
log "credentials for the containers"
place_secrets() {  # place_secrets CONSUMER UID
  local src="$IN_SEC/$1" dst="$BASE/secrets/$1" f
  install -d -m 0500 -o "$2" -g "$2" "$dst"
  for f in "$src"/*; do
    install -m 0400 -o "$2" -g "$2" "$f" "$dst/$(basename "$f")"
  done
}
place_secrets wp "$U33"
place_secrets mysql "$U999"
place_secrets cloudflared "$U65532"
# Redis ACL: the password is stored only as its SHA-256 (PLAN.md §7.7)
install -d -m 0500 -o "$U999" -g "$U999" "$BASE/secrets/redis"
pwsha="$(tr -d '\n' <"$IN_SEC/redis/redis_password" | sha256sum | cut -d' ' -f1)"
umask 077
cat >"$BASE/secrets/redis/users.acl" <<EOF
user default off
user $REDIS_USER on #$pwsha ~$SVC:* &* +@all -@admin -@dangerous +info +flushdb +select +ping
EOF
umask 022
install -m 0400 -o "$U999" -g "$U999" "$IN_SEC/redis/redis_password" "$BASE/secrets/redis/redis_password"
chown "$U999:$U999" "$BASE/secrets/redis/users.acl"; chmod 0400 "$BASE/secrets/redis/users.acl"

# ---------------------------------------------------------------- configs
log "stack configuration"
cancel_relock() { as_wpsvc systemctl --user stop fswp-relock.timer 2>/dev/null || true; }
cancel_relock
rm -rf "$BASE/stack/conf.new"; install -d -m 0755 "$BASE/stack/conf.new"
cp -a "$IN_STACK"/{nginx,waf,egress-proxy,smtp-forward,redis,wordpress} "$BASE/stack/conf.new/"
chmod -R a+rX,go-w "$BASE/stack/conf.new"
rm -rf "$BASE/stack/conf"; mv "$BASE/stack/conf.new" "$BASE/stack/conf"
install -m 0644 -o root -g "$WPSVC" "$IN_STACK/compose.yaml" "$BASE/stack/compose.yaml"
install -m 0644 -o root -g "$WPSVC" "$IN_STACK/.env" "$BASE/stack/.env"
install -m 0644 "$BUNDLE_DIR/fswp.env" /etc/fswp/fswp.env
for t in fswp-vmctl fswp-export fswp-export-ssh; do install -m 0755 "$BUNDLE_DIR/$t" "/usr/local/sbin/$t"; done

# ---------------------------------------------------------------- images
log "loading images"
install -m 0640 -o "$WPSVC" -g "$WPSVC" "$BUNDLE_DIR/images.tar" "$BASE/tmp/images.tar"
as_wpsvc docker load -q -i "$BASE/tmp/images.tar" >/dev/null
rm -f "$BASE/tmp/images.tar"

# ---------------------------------------------------------------- up
log "starting containers"
compose config -q || die "compose.yaml is invalid with this .env"
compose up -d --force-recreate --remove-orphans --wait --wait-timeout 300 \
  || { compose ps; die "containers did not become healthy"; }

wpcli() { compose run --rm -T wpcli "$@"; }
admin_user="$(cat "$IN_SEC/wpcli/admin_user")"

# ---------------------------------------------------------------- first install
if ! wpcli core is-installed >/dev/null 2>&1; then
  log "first install of WordPress"
  wpcli core install --url="https://$SITE_DOMAIN" --title="$SITE_TITLE" --admin_user="$admin_user" \
    --admin_email="$SITE_ADMIN_EMAIL" --skip-email --prompt=admin_password <"$IN_SEC/wpcli/admin_password" >/dev/null
  [[ "$SITE_LANGUAGE" != en_US ]] && wpcli language core install "$SITE_LANGUAGE" --activate >/dev/null
  wpcli option update blogdescription "$SITE_TAGLINE" >/dev/null
  wpcli option update timezone_string "$SITE_TIMEZONE" >/dev/null
  wpcli rewrite structure "$SITE_PERMALINKS" >/dev/null
  wpcli option update blog_public "$D_SEARCH_PUBLIC" >/dev/null
  wpcli option update users_can_register "$([[ $SITE_REGISTRATION == on ]] && echo 1 || echo 0)" >/dev/null
  wpcli option update default_comment_status "$([[ $SITE_COMMENTS == on ]] && echo open || echo closed)" >/dev/null
  wpcli option update default_ping_status closed >/dev/null
  if [[ "$SITE_THEME" != twentytwentyfive ]] || ! wpcli theme is-installed twentytwentyfive; then
    wpcli theme install "$SITE_THEME" --activate >/dev/null
  fi
  for p in $D_FIRST_INSTALL_PLUGINS; do
    if [[ "$p" == *@* ]]; then wpcli plugin install "${p%@*}" --version="${p#*@}" --activate >/dev/null
    else wpcli plugin install "$p" --activate >/dev/null; fi
  done
  for u in $(cat "$IN_SEC/wpcli/extra_users"); do
    IFS=: read -r login role email <<<"$u"
    wpcli user create "$login" "$email" --role="$role" --send-email >/dev/null
  done
  sha256sum <"$IN_SEC/wpcli/admin_password" | cut -d' ' -f1 >"$STATE/wp-admin-password.sha256"
  echo "$WP_VERSION" >"$STATE/wp-version"
  log "WordPress installed: https://$SITE_DOMAIN (admin user: $admin_user)"
fi

# ---------------------------------------------------------------- upgrades and rotations
if [[ "$(cat "$STATE/wp-version" 2>/dev/null)" != "$WP_VERSION" ]]; then
  log "WP_VERSION changed to $WP_VERSION: wp core update-db (one-way; restore the pre-update backup to go back)"
  wpcli core update-db
  echo "$WP_VERSION" >"$STATE/wp-version"
fi
newsha="$(sha256sum <"$IN_SEC/wpcli/admin_password" | cut -d' ' -f1)"
if [[ "$(cat "$STATE/wp-admin-password.sha256" 2>/dev/null)" != "$newsha" ]]; then
  log "admin password changed in the credentials file: updating WordPress"
  wpcli user update "$admin_user" --prompt=user_pass <"$IN_SEC/wpcli/admin_password" >/dev/null
  echo "$newsha" >"$STATE/wp-admin-password.sha256"
fi
if [[ -n "$D_2FA_ROLES" ]] && ! wpcli plugin is-active two-factor >/dev/null 2>&1; then
  wpcli plugin install two-factor --activate >/dev/null
fi
if [[ "$REDIS_ENABLED" == yes ]] && ! wpcli plugin is-active redis-cache >/dev/null 2>&1; then
  wpcli plugin install redis-cache --activate >/dev/null
fi
chown -R "$WPSVC:$WPSVC" "$STATE"

# ---------------------------------------------------------------- VM timers
log "VM timers: integrity check, change log"
cat >/etc/systemd/system/fswp-integrity.service <<EOF
[Unit]
Description=FSWordPress daily checksum check of WordPress core and plugins (PLAN.md §8)
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fswp-vmctl integrity
EOF
cat >/etc/systemd/system/fswp-integrity.timer <<EOF
[Unit]
Description=Daily integrity check
[Timer]
OnCalendar=*-*-* 04:45:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
cat >/etc/systemd/system/fswp-watch.service <<EOF
[Unit]
Description=FSWordPress change log for plugins and themes (PLAN.md §8)
After=local-fs.target
[Service]
ExecStart=/usr/bin/inotifywait -m -r -q -e create,modify,delete,move --format '%%T %%e %%w%%f' --timefmt '%%FT%%T' $BASE/wp-content/plugins $BASE/wp-content/themes
SyslogIdentifier=fswp-watch
Restart=always
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now --quiet fswp-integrity.timer
systemctl enable --quiet fswp-watch.service && systemctl restart fswp-watch.service

# ---------------------------------------------------------------- record
{ cat "$BUNDLE_DIR/fswp.env"; echo "DEPLOYED_AT=$(date -u +%FT%TZ)"; } >"$BASE/deployed.conf"
chmod 0644 "$BASE/deployed.conf"
compose ps --format 'table {{.Service}}\t{{.Status}}'
log "stack is up (commit $D_GIT_COMMIT)"
