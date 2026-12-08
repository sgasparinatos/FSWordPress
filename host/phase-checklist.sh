# shellcheck shell=bash
# cloudflare-checklist: the edge setup for one service, applied BY HAND in the
# Cloudflare dashboard (decision D19). Output: build/<service>/cloudflare-checklist.md

phase_cloudflare_checklist() {
  local hosts=("${CFG[SITE_DOMAIN]}") a
  for a in ${CFG[SITE_ALIASES]}; do hosts+=("$a"); done
  CFG[D_ALL_HOSTS]="${hosts[*]}"
  CFG[D_CF_HOSTS_SET]="{$(printf '"%s" ' "${hosts[@]}" | sed 's/ $//')}"

  local list="" p
  for p in ${CFG[CF_ACCESS_ALLOWED]}; do
    if [[ "$p" == @* ]]; then list+="   - Emails ending in: \`$p\`"$'\n'; else list+="   - Email: \`$p\`"$'\n'; fi
  done
  CFG[D_CF_ACCESS_LIST]="${list%$'\n'}"
  list=""
  for p in ${CFG[CF_ACCESS_BYPASS_PATHS]}; do list+="   - \`${CFG[SITE_DOMAIN]}$p\`"$'\n'; done
  CFG[D_CF_BYPASS_LIST]="${list%$'\n'}"

  if [[ "${CFG[WP_XMLRPC]}" == off ]]; then
    CFG[D_CF_XMLRPC_RULE]="   - **Block XML-RPC** - Action: Block - Expression: \`(http.host in ${CFG[D_CF_HOSTS_SET]} and http.request.uri.path eq \"/xmlrpc.php\")\`"
  else
    CFG[D_CF_XMLRPC_RULE]="   - (XML-RPC is on for this service: no block rule; the rate limit below covers it)"
  fi
  if [[ -n "${CFG[CF_GEO_ALLOW]}" ]]; then
    CFG[D_CF_GEO_RULE]="   - **Challenge admin/login from outside ${CFG[CF_GEO_ALLOW]}** - Action: Managed Challenge - Expression: \`(http.host in ${CFG[D_CF_HOSTS_SET]} and (starts_with(http.request.uri.path, \"/wp-admin\") or http.request.uri.path eq \"/wp-login.php\") and not http.request.uri.path in {$(printf '"%s" ' ${CFG[CF_ACCESS_BYPASS_PATHS]} | sed 's/ $//')} and not ip.src.country in {$(printf '"%s" ' ${CFG[CF_GEO_ALLOW]} | sed 's/ $//')})\`"
  else
    CFG[D_CF_GEO_RULE]="   - (no country rule: CF_GEO_ALLOW is empty)"
  fi
  local n="${CFG[CF_RATE_LIMIT_LOGIN]%%/*}" per="${CFG[CF_RATE_LIMIT_LOGIN]#*/}"
  CFG[D_CF_RATE]="$n requests per $per"
  case "${CFG[CF_BOT_MODE]}" in
    off) CFG[D_CF_BOT]="leave Bot Fight Mode **off**" ;;
    bot-fight) CFG[D_CF_BOT]="switch **Bot Fight Mode** on (Security > Bots)" ;;
    super-bot-fight) CFG[D_CF_BOT]="configure **Super Bot Fight Mode**: definitely automated = Block, likely automated = Managed Challenge, verified bots = Allow" ;;
  esac
  if [[ "${CFG[GA_ENABLED]}" == yes && "${CFG[GA_METHOD]}" == zaraz ]]; then
    CFG[D_CF_ZARAZ]="8. **Google Analytics through Zaraz** (GA_METHOD=zaraz): Zaraz > Tools > add *Google Analytics 4* with measurement ID \`${CFG[GA_MEASUREMENT_ID]}\`; Zaraz > Consent: enable the consent modal and assign GA to the *analytics* purpose, so nothing loads before the visitor accepts (PLAN.md §7.10).
   - [ ] done"
  else
    CFG[D_CF_ZARAZ]=""
  fi
  CFG[D_CF_PLAN_NOTE]="$([[ "${CFG[CF_PLAN]}" == free ]] \
    && echo 'Free plan: 5 custom rules and 1 rate-limiting rule at most, and the rate-limit period may be fixed (often 10 seconds). Use the closest values the dashboard offers; the nginx limits inside the VM cover the rest (PLAN.md §7.5 layer 4).' \
    || echo "Plan: ${CFG[CF_PLAN]}. Also enable the Cloudflare Managed Ruleset and the OWASP Core Ruleset (Security > WAF > Managed rules).")"

  local out="$FSWP_ROOT/build/${CFG[SERVICE_NAME]}/cloudflare-checklist.md"
  render "$FSWP_ROOT/stack/cloudflare/checklist.md.tmpl" "$out"
  log "wrote $out"
  info "Steps 1-2 block deployment; do them before 'stack'. 'verify' checks the rest from outside."
}
