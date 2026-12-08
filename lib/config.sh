# shellcheck shell=bash
# Settings and credentials: parse, validate, derive, render (PLAN.md §10).
# Files are PARSED, never sourced: a value like $(rm -rf /) is an error, not a command.

declare -gA CFG=()        # settings (svc + host scope) after defaults and derivation
declare -gA SEC=()        # credentials (only after cfg_load_secrets)
declare -gA SCHEMA_FILE=() SCHEMA_DEFAULT=() SCHEMA_TYPE=() SCHEMA_FLAGS=()
declare -ga SCHEMA_KEYS=()
declare -ga CFG_ERRORS=() CFG_WARNINGS=()
SECRETS_LOADED=0

cfg_error() { CFG_ERRORS+=("$*"); }
cfg_warn()  { CFG_WARNINGS+=("$*"); }

# ---------------------------------------------------------------- schema ----
cfg_load_schema() {
  local line key file def type flags
  SCHEMA_KEYS=()
  while IFS= read -r line; do
    [[ -z "${line// }" || "$line" == \#* ]] && continue
    IFS='|' read -r key file def type flags <<<"$line"
    SCHEMA_KEYS+=("$key")
    SCHEMA_FILE[$key]="$file" SCHEMA_DEFAULT[$key]="$def" SCHEMA_TYPE[$key]="$type" SCHEMA_FLAGS[$key]="$flags"
  done <"$FSWP_ROOT/lib/schema.conf"
}

schema_has_flag() { [[ ",${SCHEMA_FLAGS[$1]}," == *",$2,"* ]]; }
schema_gen() { local f=",${SCHEMA_FLAGS[$1]},"; [[ "$f" == *,gen=* ]] && { f="${f#*,gen=}"; printf '%s' "${f%%,*}"; }; return 0; }

# ---------------------------------------------------------------- parsing ---
# cfg_parse_file FILE SCOPE MODE TARGET
#   MODE quoted: KEY="value"  # comment   (settings files)
#   MODE dotenv: KEY=value until end of line (decrypted SOPS output)
#   TARGET: name of the associative array to fill (CFG or SEC)
cfg_parse_file() {
  local file="$1" scope="$2" mode="$3" target="$4" label="${5:-$1}"
  local -n _t="$target"
  local -A seen=()
  local n=0 line key rest value tail
  while IFS= read -r line || [[ -n "$line" ]]; do
    ((n++)) || true
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$mode" == dotenv && "$line" == sops_* ]] && continue
    if [[ ! "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]]; then
      cfg_error "$label:$n: not a KEY=value line"; continue
    fi
    key="${BASH_REMATCH[1]}" rest="${BASH_REMATCH[2]}"
    if [[ "$mode" == dotenv ]]; then
      value="$rest"
      if [[ "$value" == \"*\" && ${#value} -ge 2 ]]; then value="${value:1:${#value}-2}"; fi
    elif [[ "$rest" == \"* ]]; then
      rest="${rest:1}"
      [[ "$rest" == *\"* ]] || { cfg_error "$label:$n: $key: missing closing quote"; continue; }
      value="${rest%%\"*}" tail="${rest#*\"}"
      [[ "$tail" =~ ^[[:space:]]*(#.*)?$ ]] || { cfg_error "$label:$n: $key: unexpected text after the closing quote"; continue; }
    else
      value="${rest%%[[:space:]#]*}" tail="${rest:${#value}}"
      [[ "$tail" =~ ^[[:space:]]*(#.*)?$ ]] || { cfg_error "$label:$n: $key: values with spaces must be in double quotes"; continue; }
    fi
    if [[ -z "${SCHEMA_FILE[$key]+x}" ]]; then
      cfg_error "$label:$n: unknown key $key (typo? see lib/schema.conf)"; continue
    fi
    if [[ "${SCHEMA_FILE[$key]}" != "$scope" ]]; then
      case "${SCHEMA_FILE[$key]}" in
        sec)  cfg_error "$label:$n: $key must not be in this file: it is a credential and belongs in services/<name>.secrets.env" ;;
        svc)  cfg_error "$label:$n: $key belongs in services/<name>.conf, not here" ;;
        host) cfg_error "$label:$n: $key belongs in hosts/<hostname>.conf, not here" ;;
      esac
      continue
    fi
    if [[ "$mode" == quoted ]]; then
      if [[ "$value" == *'$('* || "$value" == *'`'* ]]; then
        cfg_error "$label:$n: $key: command substitution is not allowed in values"; continue
      fi
      local probe="${value//'${SERVICE_NAME}'/}"
      [[ "$probe" == *'$'* ]] && { cfg_error "$label:$n: $key: the only variable allowed in values is \${SERVICE_NAME}"; continue; }
    fi
    [[ -n "${seen[$key]+x}" ]] && cfg_error "$label:$n: $key is set twice"
    seen[$key]=1
    _t[$key]="$value"
  done <"$file"
}

# ---------------------------------------------------------------- loading ---
cfg_host_file() { printf '%s/hosts/%s.conf' "$FSWP_ROOT" "${FSWP_HOST:-$(hostname -s)}"; }
cfg_service_file() { printf '%s/services/%s.conf' "$FSWP_ROOT" "$1"; }
cfg_secrets_file() { printf '%s/services/%s.secrets.env' "$FSWP_ROOT" "$1"; }

# cfg_load SERVICE: settings + host settings + defaults (no credentials).
cfg_load() {
  local svc="$1" f k
  CFG=() SEC=() CFG_ERRORS=() CFG_WARNINGS=() SECRETS_LOADED=0
  cfg_load_schema
  f="$(cfg_service_file "$svc")"
  [[ -f "$f" ]] || die "no settings file $f (copy services/minimal.conf to start)"
  cfg_parse_file "$f" svc quoted CFG "services/$svc.conf"
  f="$(cfg_host_file)"
  if [[ -f "$f" ]]; then
    cfg_parse_file "$f" host quoted CFG "hosts/$(basename "$f")"
    CFG[_HOST_FILE]="$f"
  fi
  for k in "${SCHEMA_KEYS[@]}"; do
    [[ "${SCHEMA_FILE[$k]}" == sec ]] && continue
    [[ -z "${CFG[$k]+x}" ]] && CFG[$k]="${SCHEMA_DEFAULT[$k]}"
  done
  [[ "${CFG[SERVICE_NAME]}" == "$svc" ]] || cfg_error "SERVICE_NAME is \"${CFG[SERVICE_NAME]}\" but the file is services/$svc.conf; they must match"
  for k in "${!CFG[@]}"; do CFG[$k]="${CFG[$k]//'${SERVICE_NAME}'/${CFG[SERVICE_NAME]}}"; done
}

secrets_is_encrypted() { grep -q '^sops_mac=' "$1" 2>/dev/null; }

# cfg_load_secrets SERVICE: decrypt with sops into SEC (never written to disk here).
cfg_load_secrets() {
  local svc="$1" f k
  f="$(cfg_secrets_file "$svc")"
  [[ -f "$f" ]] || { cfg_error "no credentials file services/$svc.secrets.env; run 'fswp.sh --service $svc config init-secrets' on your machine"; return 0; }
  if ! secrets_is_encrypted "$f"; then
    cfg_error "services/$svc.secrets.env is not encrypted; encrypt it with sops before use (PLAN.md §11.2)"; return 0
  fi
  need_cmd sops
  local plain
  plain="$(sops --decrypt "$f")" || { cfg_error "could not decrypt services/$svc.secrets.env (is an age key for it available? SOPS_AGE_KEY_FILE)"; return 0; }
  cfg_parse_file <(printf '%s\n' "$plain") sec dotenv SEC "services/$svc.secrets.env"
  unset plain
  for k in "${SCHEMA_KEYS[@]}"; do
    [[ "${SCHEMA_FILE[$k]}" == sec && -z "${SEC[$k]+x}" ]] && SEC[$k]=""
  done
  SECRETS_LOADED=1
}

# ---------------------------------------------------------------- types -----
ip2int() { local IFS=. a b c d; read -r a b c d <<<"$1"; echo $(( (a<<24)|(b<<16)|(c<<8)|d )); }
int2ip() { local i=$1; echo "$(( (i>>24)&255 )).$(( (i>>16)&255 )).$(( (i>>8)&255 )).$(( i&255 ))"; }
is_ip() {
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  local o; for o in "${BASH_REMATCH[@]:1}"; do ((10#$o <= 255)) || return 1; done
}
is_host() { [[ "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]; }
size_to_mb() {  # 512M, 1G, 256mb, 1024 (MB) -> MB
  local v="${1,,}"; v="${v%b}"
  case "$v" in *k) echo $(( ${v%k} / 1024 ));; *m) echo "${v%m}";; *g) echo $(( ${v%g} * 1024 ));; *) echo "$v";; esac
}

# cfg_check_type KEY VALUE -> prints an error message, or nothing when valid.
cfg_check_type() {
  local key="$1" v="$2" t="${SCHEMA_TYPE[$1]}" x
  [[ -z "$v" ]] && return 0   # emptiness is handled by the "req" flag and cross-checks
  case "$t" in
    str|secret) [[ "$v" != *$'\n'* ]] || echo "must be a single line" ;;
    wpslug)  [[ "$v" =~ ^[a-z0-9][a-z0-9-]{0,99}$ ]] || echo "is not a WordPress slug" ;;
    slug)    [[ "$v" =~ ^[a-z][a-z0-9-]{1,11}$ ]] || echo "must be 2-12 characters: lowercase letters, digits, '-' (it becomes the bridge name br-<name>, max 15 characters)" ;;
    enum:*)  x=",${t#enum:},"; [[ "$x" == *",$v,"* ]] || echo "must be one of: ${t#enum:}" ;;
    host)    is_host "$v" || echo "is not a valid lowercase hostname" ;;
    hostlist) for x in $v; do is_host "$x" || { echo "'$x' is not a valid lowercase hostname"; return; }; done ;;
    domainlist) for x in $v; do is_host "${x#\*.}" || { echo "'$x' is not a valid domain (wildcards only as *.example.com)"; return; }; done ;;
    email)   [[ "$v" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || echo "is not an email address" ;;
    locale)  [[ "$v" =~ ^[a-z]{2,3}(_[A-Z]{2})?$ ]] || echo "is not a WordPress locale (el, en_US, ...)" ;;
    tz)      [[ "$v" =~ ^[A-Za-z_]+(/[A-Za-z0-9_+-]+)*$ ]] && { [[ ! -d /usr/share/zoneinfo ]] || [[ -f "/usr/share/zoneinfo/$v" ]]; } || echo "is not a time zone name (e.g. Europe/Athens)" ;;
    pluginlist) for x in $v; do [[ "$x" =~ ^[a-z0-9-]+@[0-9][0-9A-Za-z.-]*$ ]] || { echo "'$x' is not slug@version"; return; }; done ;;
    version) [[ "$v" =~ ^[0-9]+(\.[0-9]+){0,3}$ ]] || echo "is not a version number" ;;
    int:*)   local lo hi; IFS=: read -r _ lo hi <<<"$t"; [[ "$v" =~ ^[0-9]+$ ]] && ((10#$v >= lo && 10#$v <= hi)) || echo "must be a whole number from $lo to $hi" ;;
    autoint) [[ "$v" == auto || "$v" =~ ^[1-9][0-9]*$ ]] || echo "must be 'auto' or a whole number" ;;
    port)    [[ "$v" =~ ^[0-9]+$ ]] && ((v >= 1 && v <= 65535)) || echo "must be a port number" ;;
    roles)   [[ "$v" == auto || "$v" == none || "$v" =~ ^[a-z_]+( [a-z_]+)*$ ]] || echo "must be auto, none, or a list of role names" ;;
    phpsize) [[ "$v" =~ ^[0-9]+[KMG]$ ]] || echo "must look like 256M or 1G" ;;
    size)    [[ "$v" =~ ^[0-9]+([kKmMgG][bB]?)?$ ]] || echo "must look like 512M, 256mb or 1G" ;;
    ident)   [[ "$v" =~ ^[a-z_][a-z0-9_]{0,31}$ ]] || echo "must be lowercase letters, digits and '_' (max 32)" ;;
    login)   [[ "$v" =~ ^[A-Za-z0-9_.-]{3,60}$ ]] || echo "must be 3-60 letters, digits, '_', '.' or '-'" ;;
    prefix)  [[ "$v" =~ ^[a-z][a-z0-9_]{0,15}_$ ]] || echo "must be lowercase, end with '_' (e.g. wp_a1b2_)" ;;
    gaid)    [[ "$v" =~ ^G-[A-Z0-9]{4,12}$ ]] || echo "must look like G-XXXXXXXXXX" ;;
    pathlist) for x in $v; do [[ "$x" =~ ^/[A-Za-z0-9._/-]+$ ]] || { echo "'$x' is not an absolute URL path"; return; }; done ;;
    countrylist) [[ "$v" =~ ^[A-Z]{2}( [A-Z]{2})*$ ]] || echo "must be two-letter country codes separated by spaces" ;;
    relpath) [[ "$v" != /* && "$v" != *..* && -f "$FSWP_ROOT/$v" ]] || echo "must be an existing file path inside the repository" ;;
    abspath) [[ "$v" =~ ^/[A-Za-z0-9._/-]+$ ]] || echo "must be an absolute path" ;;
    rate)    [[ "$v" =~ ^[0-9]+r/[sm]$ ]] || echo "must look like 10r/m or 20r/s" ;;
    time)    [[ "$v" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || echo "must be HH:MM" ;;
    duration) [[ "$v" =~ ^[0-9]+[smh]$ ]] || echo "must look like 30s, 5m or 1h" ;;
    window)  [[ "$v" =~ ^(Mon|Tue|Wed|Thu|Fri|Sat|Sun)\ ([01][0-9]|2[0-3]):[0-5][0-9]-([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || echo "must look like 'Sun 03:00-05:00'" ;;
    retention) [[ "$v" =~ ^[0-9]+d\ [0-9]+w\ [0-9]+m$ ]] || echo "must look like '7d 4w 6m'" ;;
    limit)   [[ "$v" =~ ^[0-9]+(\.[0-9]+)?cpu\ [0-9]+m\ [0-9]+pids$ ]] || echo "must look like '0.5cpu 256m 128pids'" ;;
    lvsizes)
      local want="root var vartmp varlog audit home swap" got=() tok
      for tok in $v; do
        [[ "$tok" =~ ^([a-z]+)=([0-9]+)$ ]] || { echo "'$tok' is not name=GB"; return; }
        [[ " $want " == *" ${BASH_REMATCH[1]} "* ]] || { echo "unknown volume '${BASH_REMATCH[1]}' (allowed: $want)"; return; }
        ((BASH_REMATCH[2] >= 1)) || { echo "'$tok': size must be at least 1 GB"; return; }
        got+=("${BASH_REMATCH[1]}")
      done
      ((${#got[@]} == 7)) || echo "must list all of: $want" ;;
    cidr24)  local net pfx; net="${v%/*}" pfx="${v#*/}"
             [[ "$v" == */* && "$pfx" =~ ^[0-9]+$ ]] && is_ip "$net" && ((pfx >= 16 && pfx <= 29)) || echo "must be a network like 10.66.0.0/24 (prefix /16 to /29)" ;;
    ip)      is_ip "$v" || echo "is not an IPv4 address" ;;
    iplist)  for x in $v; do is_ip "$x" || { echo "'$x' is not an IPv4 address"; return; }; done ;;
    cidrlist) for x in $v; do [[ "$x" == */* && "${x#*/}" =~ ^[0-9]+$ ]] && is_ip "${x%/*}" && (("${x#*/}" <= 32)) || { echo "'$x' is not a network like 192.168.1.0/24"; return; }; done ;;
    pubkey)  [[ "$v" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com)\ [A-Za-z0-9+/=]+(\ .*)?$ ]] || echo "must be an SSH public key line (ssh-ed25519 AAAA... comment)" ;;
    userlist) for x in $v; do [[ "$x" =~ ^[A-Za-z0-9_.-]{3,60}:[a-z_]+:[^@:[:space:]]+@[^@:[:space:]]+$ ]] || { echo "'$x' is not login:role:email"; return; }; done ;;
    url)     [[ "$v" =~ ^https://[^[:space:]]+$ ]] || echo "must be an https:// URL" ;;
    ifname)  [[ "$v" == auto || "$v" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || echo "is not an interface name" ;;
    iflist)  for x in $v; do [[ "$x" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || { echo "'$x' is not an interface name"; return; }; done ;;
    *)       echo "internal: unknown type $t" ;;
  esac
}

# ---------------------------------------------------------------- checks ----
cfg_validate() {
  local k v msg
  # 1. required + types
  for k in "${SCHEMA_KEYS[@]}"; do
    case "${SCHEMA_FILE[$k]}" in
      sec) ((SECRETS_LOADED)) || continue; v="${SEC[$k]}" ;;
      *)   v="${CFG[$k]}" ;;
    esac
    if [[ -z "$v" ]] && schema_has_flag "$k" req; then
      cfg_error "$k is required"; continue
    fi
    msg="$(cfg_check_type "$k" "$v")"
    [[ -n "$msg" ]] && cfg_error "$k $msg"
  done
  ((${#CFG_ERRORS[@]} == 0)) || return 0   # cross-checks assume valid types

  # 2. rules between settings
  local zone="${CFG[CF_ZONE]}" h
  for h in "${CFG[SITE_DOMAIN]}" ${CFG[SITE_ALIASES]}; do
    [[ "$h" == "$zone" || "$h" == *".$zone" ]] || cfg_error "$h is not inside CF_ZONE $zone"
  done
  [[ " ${CFG[SITE_ALIASES]} " == *" ${CFG[SITE_DOMAIN]} "* ]] && cfg_error "SITE_ALIASES must not repeat SITE_DOMAIN"
  [[ "${CFG[SMTP_PROVIDER]}" == custom && -z "${CFG[SMTP_HOST]}" ]] && cfg_error "SMTP_HOST is required when SMTP_PROVIDER=custom"
  if [[ "${CFG[GA_ENABLED]}" == yes ]]; then
    [[ -n "${CFG[GA_MEASUREMENT_ID]}" ]] || cfg_error "GA_MEASUREMENT_ID is required when GA_ENABLED=yes"
    [[ "${CFG[GA_METHOD]}" == gtag && "${CFG[GA_CONSENT_MODE]}" == v2 && -z "${CFG[CONSENT_PLUGIN]}" ]] \
      && cfg_error "GA_ENABLED=yes with GA_METHOD=gtag needs CONSENT_PLUGIN (EU consent, PLAN.md §7.10)"
  fi
  [[ "${CFG[CF_ACCESS_ADMIN]}" == yes && -z "${CFG[CF_ACCESS_ALLOWED]}" ]] && cfg_error "CF_ACCESS_ALLOWED is required when CF_ACCESS_ADMIN=yes"
  [[ "${CFG[CF_BOT_MODE]}" == super-bot-fight && "${CFG[CF_PLAN]}" == free ]] && cfg_error "CF_BOT_MODE=super-bot-fight needs CF_PLAN pro or business"
  [[ "${CFG[TURNSTILE_ENABLED]}" == yes && -z "${CFG[TURNSTILE_SITE_KEY]}" ]] && cfg_error "TURNSTILE_SITE_KEY is empty: create the widget (Cloudflare checklist step 4)"
  [[ "${CFG[VULN_SCAN_TIME]}" > "${CFG[BACKUP_TIME]}" ]] || cfg_error "VULN_SCAN_TIME (${CFG[VULN_SCAN_TIME]}) must be after BACKUP_TIME (${CFG[BACKUP_TIME]})"

  local off="${CFG[BACKUP_OFFSITE_REPO]}"
  if [[ -z "$off" ]]; then
    if [[ "${CFG[SERVICE_ENVIRONMENT]}" == production ]]; then cfg_error "BACKUP_OFFSITE_REPO is required for production (or set it to \"none\")"
    else cfg_warn "no off-site backup copy (BACKUP_OFFSITE_REPO is empty)"; fi
  elif [[ "$off" == none ]]; then
    cfg_warn "BACKUP_OFFSITE_REPO=none: backups exist only on this host (PLAN.md §9)"
  elif [[ ! "$off" =~ ^(s3|b2|sftp|rest|azure|gs|swift):[^[:space:]]+$ ]]; then
    cfg_error "BACKUP_OFFSITE_REPO must be a restic repository URL (s3:, b2:, sftp:, rest:) or none"
  fi
  [[ "${CFG[SERVICE_ENVIRONMENT]}" == production && "${CFG[WAF_MODE]}" == detect ]] \
    && cfg_warn "production with WAF_MODE=detect: switch to block after 1-2 weeks of tuning (PLAN.md §7.5)"

  # network
  local net pfx nint mask hip vip
  net="${CFG[VM_SUBNET]%/*}" pfx="${CFG[VM_SUBNET]#*/}"
  mask=$(( (0xFFFFFFFF << (32 - pfx)) & 0xFFFFFFFF )); nint=$(ip2int "$net")
  (( (nint & mask) == nint )) || cfg_error "VM_SUBNET ${CFG[VM_SUBNET]} is not a network address (host bits set)"
  hip=$(ip2int "${CFG[VM_HOST_IP]}") vip=$(ip2int "${CFG[VM_IP]}")
  for v in "$hip:VM_HOST_IP" "$vip:VM_IP"; do
    local i="${v%%:*}" name="${v#*:}"
    (( (i & mask) == nint )) || cfg_error "$name is not inside VM_SUBNET ${CFG[VM_SUBNET]}"
    (( i != nint && i != (nint | (~mask & 0xFFFFFFFF)) )) || cfg_error "$name must not be the network or broadcast address"
  done
  ((hip != vip)) || cfg_error "VM_HOST_IP and VM_IP must differ"
  local other osub
  for other in "$FSWP_ROOT"/services/*.conf; do
    [[ -f "$other" ]] || continue
    case "$(basename "$other" .conf)" in "${CFG[SERVICE_NAME]}"|minimal|example) continue;; esac
    osub="$(sed -n 's/^VM_SUBNET="\{0,1\}\([0-9./]*\)"\{0,1\}.*/\1/p' "$other" | head -1)"
    [[ -n "$osub" ]] && cidr_overlap "$osub" "${CFG[VM_SUBNET]}" && cfg_error "VM_SUBNET overlaps $(basename "$other") ($osub)"
  done

  # sizes
  local lv sum=0 tok
  for tok in ${CFG[VM_LV_SIZES]}; do lv="${tok#*=}"; sum=$((sum + lv)); done
  ((sum + 3 <= CFG[VM_OS_DISK_GB])) || cfg_error "VM_LV_SIZES total ${sum} GB + 3 GB (boot, EFI, headroom) > VM_OS_DISK_GB ${CFG[VM_OS_DISK_GB]}"
  local datadisk="${CFG[VM_DATA_DISK_GB]}" need="${CFG[WPCONTENT_SIZE_GB]}"
  [[ "${CFG[DATA_SIZE_GB]}" != auto ]] && need=$((need + CFG[DATA_SIZE_GB])) || need=$((need + 5))
  if ((datadisk > 0)); then
    ((need <= datadisk)) || cfg_error "WPCONTENT_SIZE_GB + DATA_SIZE_GB need ${need} GB but VM_DATA_DISK_GB is ${datadisk}"
  else
    ((sum + 3 + need <= CFG[VM_OS_DISK_GB])) || cfg_error "with VM_DATA_DISK_GB=0 the data volumes must also fit on the OS disk (VM_OS_DISK_GB too small)"
  fi
  local mem=0 svcname
  for svcname in WORDPRESS CRON NGINX WAF MYSQL CLOUDFLARED EGRESS_PROXY SMTP_FORWARD; do
    mem=$((mem + $(limit_part "${CFG[LIMIT_$svcname]}" mem)))
  done
  [[ "${CFG[REDIS_ENABLED]}" == yes ]] && mem=$((mem + $(limit_part "${CFG[LIMIT_REDIS]}" mem)))
  ((mem + 768 <= CFG[VM_RAM_MB])) || cfg_error "container memory limits add up to ${mem} MB; with 768 MB for the OS they exceed VM_RAM_MB ${CFG[VM_RAM_MB]}"
  if [[ "${CFG[REDIS_ENABLED]}" == yes ]]; then
    (( $(size_to_mb "${CFG[REDIS_MAXMEMORY]}") < $(limit_part "${CFG[LIMIT_REDIS]}" mem) )) || cfg_error "REDIS_MAXMEMORY must be below the memory in LIMIT_REDIS"
  fi

  # 3. credentials (only when decrypted)
  ((SECRETS_LOADED)) || return 0
  local u="${SEC[WP_ADMIN_USER],,}"
  [[ "$u" == admin || "$u" == administrator || "$u" == "${CFG[SITE_DOMAIN]%%.*}" || "$u" == "${CFG[SITE_DOMAIN]}" ]] \
    && cfg_error "WP_ADMIN_USER must not be admin, administrator or the domain name"
  for k in "${SCHEMA_KEYS[@]}"; do
    [[ "${SCHEMA_FILE[$k]}" == sec && -n "$(schema_gen "$k")" && -z "${SEC[$k]}" ]] || continue
    [[ "$k" == REDIS_PASSWORD && "${CFG[REDIS_ENABLED]}" != yes ]] && continue
    [[ "$k" == BACKUP_OFFSITE_PASSWORD && ( -z "$off" || "$off" == none ) ]] && continue
    cfg_error "$k is empty: run 'fswp.sh --service ${CFG[SERVICE_NAME]} config init-secrets' on your machine, commit, push"
  done
  for k in SMTP_USER SMTP_PASSWORD CF_TUNNEL_TOKEN; do
    [[ "${SEC[$k]}" == \<* ]] && cfg_error "$k still has its placeholder value"
  done
  [[ "${CFG[TURNSTILE_ENABLED]}" == yes && ( -z "${SEC[TURNSTILE_SECRET_KEY]}" || "${SEC[TURNSTILE_SECRET_KEY]}" == \<* ) ]] \
    && cfg_error "TURNSTILE_SECRET_KEY is required when TURNSTILE_ENABLED=yes"
  [[ "${CFG[VULN_SCAN_PROVIDER]}" == wpscan && ( -z "${SEC[VULN_SCAN_API_TOKEN]}" || "${SEC[VULN_SCAN_API_TOKEN]}" == \<* ) ]] \
    && cfg_error "VULN_SCAN_API_TOKEN is required for VULN_SCAN_PROVIDER=wpscan"
  if [[ "$off" =~ ^(s3|b2): ]]; then
    for k in BACKUP_OFFSITE_ACCESS_KEY_ID BACKUP_OFFSITE_SECRET_ACCESS_KEY; do
      [[ -z "${SEC[$k]}" || "${SEC[$k]}" == \<* ]] && cfg_error "$k is required for BACKUP_OFFSITE_REPO $off"
    done
  fi
  return 0
}

cidr_overlap() {
  local a="$1" b="$2" an ap bn bp m
  an=$(ip2int "${a%/*}") ap="${a#*/}" bn=$(ip2int "${b%/*}") bp="${b#*/}"
  m=$(( ap < bp ? ap : bp )); m=$(( (0xFFFFFFFF << (32 - m)) & 0xFFFFFFFF ))
  (( (an & m) == (bn & m) ))
}

# limit_part "0.5cpu 256m 128pids" cpus|mem|pids
limit_part() {
  [[ "$1" =~ ^([0-9.]+)cpu\ ([0-9]+)m\ ([0-9]+)pids$ ]] || { echo 0; return; }
  case "$2" in cpus) echo "${BASH_REMATCH[1]}";; mem) echo "${BASH_REMATCH[2]}";; pids) echo "${BASH_REMATCH[3]}";; esac
}

# Print all errors/warnings; return 1 if there are errors.
cfg_report() {
  local m
  for m in "${CFG_WARNINGS[@]}"; do warn "$m"; done
  for m in "${CFG_ERRORS[@]}"; do err "$m"; done
  ((${#CFG_ERRORS[@]} == 0))
}

# ---------------------------------------------------------------- derive ----
# Values computed from settings. They live in CFG with a leading underscore
# or a D_ prefix so templates can use them; none of them can be set by hand.
cfg_derive() {
  local s="${CFG[SERVICE_NAME]}" k
  CFG[D_VM_NAME]="$s"
  CFG[D_BRIDGE]="br-$s"
  CFG[D_LIBVIRT_NET]="fswp-$s"
  CFG[D_VM_PREFIX]="${CFG[VM_SUBNET]#*/}"
  CFG[D_VM_NETMASK]="$(int2ip $(( (0xFFFFFFFF << (32 - CFG[D_VM_PREFIX])) & 0xFFFFFFFF )))"
  CFG[D_VM_DNS_COMMA]="${CFG[VM_DNS]// /,}"
  CFG[D_WP_ENVIRONMENT_TYPE]="${CFG[SERVICE_ENVIRONMENT]}"

  # SMTP presets (stack/smtp-presets.conf: provider|host|port|encryption)
  local p h port enc
  while IFS='|' read -r p h port enc; do
    [[ "$p" == "${CFG[SMTP_PROVIDER]}" ]] || continue
    [[ -z "${CFG[SMTP_HOST]}" ]] && CFG[SMTP_HOST]="$h"
    [[ -z "${CFG[SMTP_PORT]}" ]] && CFG[SMTP_PORT]="$port"
    [[ -z "${CFG[SMTP_ENCRYPTION]}" ]] && CFG[SMTP_ENCRYPTION]="$enc"
  done < <(grep -v '^#' "$FSWP_ROOT/stack/smtp-presets.conf")
  [[ -z "${CFG[SMTP_PORT]}" ]] && CFG[SMTP_PORT]=587
  [[ -z "${CFG[SMTP_ENCRYPTION]}" ]] && CFG[SMTP_ENCRYPTION]=starttls

  if [[ -z "${CFG[DB_TABLE_PREFIX]}" ]]; then
    CFG[DB_TABLE_PREFIX]="wp_$(printf '%s' "$s" | sha256sum | cut -c1-4)_"
  fi

  case "${CFG[WP_2FA_REQUIRED]}" in
    auto) [[ "${CFG[CF_ACCESS_ADMIN]}" == yes ]] && CFG[D_2FA_ROLES]="" || CFG[D_2FA_ROLES]="administrator editor" ;;
    none) CFG[D_2FA_ROLES]="" ;;
    *)    CFG[D_2FA_ROLES]="${CFG[WP_2FA_REQUIRED]}" ;;
  esac

  # Plugins installed at first install
  local plugins="${CFG[SITE_PLUGINS]} ${CFG[CONSENT_PLUGIN]}"
  [[ -n "${CFG[D_2FA_ROLES]}" && " $plugins " != *" two-factor@"* ]] && plugins+=" two-factor"
  [[ "${CFG[REDIS_ENABLED]}" == yes && " $plugins " != *" redis-cache@"* ]] && plugins+=" redis-cache"
  CFG[D_FIRST_INSTALL_PLUGINS]="$(echo $plugins)"

  # Egress allow-list (PLAN.md §7.12): proxy and WP_ACCESSIBLE_HOSTS use the same list
  local allow="api.wordpress.org downloads.wordpress.org wordpress.org"
  [[ "${CFG[TURNSTILE_ENABLED]}" == yes ]] && allow+=" challenges.cloudflare.com"
  allow+=" ${CFG[EGRESS_ALLOW_EXTRA]}"
  CFG[D_EGRESS_ALLOW]="$(echo $allow)"
  local squid="" d
  for d in ${CFG[D_EGRESS_ALLOW]}; do
    if [[ "$d" == \*.* ]]; then squid+="${d#\*}"$'\n'; else squid+="$d"$'\n'; fi
  done
  CFG[D_SQUID_ALLOW]="${squid%$'\n'}"
  CFG[D_WP_ACCESSIBLE_HOSTS]="${CFG[D_EGRESS_ALLOW]// /,}"

  # Container limits -> separate values for the compose .env
  for k in WORDPRESS CRON NGINX WAF MYSQL REDIS CLOUDFLARED EGRESS_PROXY SMTP_FORWARD; do
    CFG[D_${k}_CPUS]="$(limit_part "${CFG[LIMIT_$k]}" cpus)"
    CFG[D_${k}_MEM]="$(limit_part "${CFG[LIMIT_$k]}" mem)m"
    CFG[D_${k}_PIDS]="$(limit_part "${CFG[LIMIT_$k]}" pids)"
  done

  # PHP-FPM workers (PLAN.md §7.3)
  if [[ "${CFG[PHP_FPM_MAX_CHILDREN]}" == auto ]]; then
    local wpmem phpmem n
    wpmem="$(limit_part "${CFG[LIMIT_WORDPRESS]}" mem)" phpmem="$(size_to_mb "${CFG[PHP_MEMORY_LIMIT]}")"
    n=$(( (wpmem - 128) / phpmem )); ((n < 2)) && n=2
    CFG[D_FPM_CHILDREN]="$n"
  else
    CFG[D_FPM_CHILDREN]="${CFG[PHP_FPM_MAX_CHILDREN]}"
  fi

  # Data volume size
  if [[ "${CFG[DATA_SIZE_GB]}" == auto ]]; then
    if ((CFG[VM_DATA_DISK_GB] > 0)); then
      CFG[D_DATA_SIZE_GB]=$(( (CFG[VM_DATA_DISK_GB] - CFG[WPCONTENT_SIZE_GB]) * 9 / 10 ))
    else
      CFG[D_DATA_SIZE_GB]=5
    fi
  else
    CFG[D_DATA_SIZE_GB]="${CFG[DATA_SIZE_GB]}"
  fi

  CFG[D_WAF_BODY_LIMIT]=$(( (CFG[PHP_UPLOAD_MAX_MB] + 1) * 1048576 ))
  if [[ "${CFG[REDIS_ROLE]}" == queue ]]; then
    CFG[D_REDIS_POLICY]=noeviction CFG[D_REDIS_AOF]=yes CFG[D_REDIS_DIR]=/data
  else
    CFG[D_REDIS_POLICY]=allkeys-lru CFG[D_REDIS_AOF]=no CFG[D_REDIS_DIR]=/tmp
  fi
  CFG[D_WAF_RULE_ENGINE]="$([[ "${CFG[WAF_MODE]}" == block ]] && echo On || echo DetectionOnly)"
  CFG[D_SEARCH_PUBLIC]="$([[ "${CFG[SITE_SEARCH_INDEXING]}" == allow && "${CFG[SERVICE_ENVIRONMENT]}" == production ]] && echo 1 || echo 0)"
  # "tools" (wpcli) is not listed: `compose run wpcli` enables its profile by itself, and
  # listing it would make `compose up --wait` start the one-off container and fail.
  local profiles=()
  [[ "${CFG[WP_CRON_MODE]}" == worker ]] && profiles+=(worker)
  [[ "${CFG[REDIS_ENABLED]}" == yes ]] && profiles+=(redis)
  CFG[D_COMPOSE_PROFILES]="$(IFS=,; echo "${profiles[*]}")"
  CFG[D_PLUGINS_RO]="$([[ "${CFG[WP_PLUGIN_MODE]}" == locked ]] && echo true || echo false)"
  CFG[D_REDIS_IMAGE]="$([[ "${CFG[REDIS_IMAGE]}" == valkey ]] && echo "valkey/valkey:${CFG[REDIS_VERSION]}-alpine" || echo "redis:${CFG[REDIS_VERSION]}-alpine")"

  # Retention -> restic flags
  [[ "${CFG[BACKUP_RETENTION]}" =~ ^([0-9]+)d\ ([0-9]+)w\ ([0-9]+)m$ ]]
  CFG[D_RESTIC_KEEP]="--keep-daily ${BASH_REMATCH[1]} --keep-weekly ${BASH_REMATCH[2]} --keep-monthly ${BASH_REMATCH[3]}"

  # Content-Security-Policy additions
  local csp_script="" csp_frame="" csp_connect=""
  if [[ "${CFG[TURNSTILE_ENABLED]}" == yes ]]; then
    csp_script+=" https://challenges.cloudflare.com"; csp_frame+=" https://challenges.cloudflare.com"
  fi
  if [[ "${CFG[GA_ENABLED]}" == yes && "${CFG[GA_METHOD]}" == gtag ]]; then
    csp_script+=" https://www.googletagmanager.com"
    csp_connect+=" https://*.google-analytics.com https://*.analytics.google.com https://www.googletagmanager.com"
  fi
  CFG[D_CSP]="default-src 'self'; script-src 'self' 'unsafe-inline' 'unsafe-eval'${csp_script}; style-src 'self' 'unsafe-inline'; img-src 'self' data: https:; font-src 'self' data:; connect-src 'self'${csp_connect}; frame-src 'self'${csp_frame}; frame-ancestors 'self'; base-uri 'self'; form-action 'self'"

  # nginx: alias redirects and xmlrpc handling
  local alias_blocks="" a
  for a in ${CFG[SITE_ALIASES]}; do
    alias_blocks+="server { listen 8080; server_name $a; return 301 https://${CFG[SITE_DOMAIN]}\$request_uri; }"$'\n'
  done
  CFG[D_ALIAS_SERVERS]="$alias_blocks"
  CFG[D_SERVER_NAMES]="${CFG[SITE_DOMAIN]}"
  if [[ "${CFG[WP_XMLRPC]}" == off ]]; then
    CFG[D_XMLRPC_WAF]="return 403;"
    CFG[D_XMLRPC_NGINX]="return 403;"
  else
    CFG[D_XMLRPC_WAF]="limit_req zone=fswp_login burst=5 nodelay; include /etc/fswp/proxy.conf;"
    CFG[D_XMLRPC_NGINX]="include /etc/fswp/php.conf;"
  fi
  CFG[D_GIT_COMMIT]="$(git_head)"
}

# --------------------------------------------------------------- render ----
# render TEMPLATE OUTPUT: replace {{KEY}} with CFG[KEY]. Credentials are never
# rendered into templates; they are written to separate files (PLAN.md §10.7).
render() {
  local in="$1" out="$2" content key
  content="$(<"$in")"
  local -A placeholders=()
  while IFS= read -r key; do placeholders[$key]=1; done < <(grep -o '{{[A-Z_][A-Z0-9_]*}}' "$in" | tr -d '{}' | sort -u)
  for key in "${!placeholders[@]}"; do
    [[ -n "${CFG[$key]+x}" ]] || die "$in: unknown placeholder {{$key}}"
    content="${content//"{{$key}}"/"${CFG[$key]}"}"
  done
  mkdir -p "$(dirname "$out")"
  printf '%s\n' "$content" >"$out"
}

# Shell-quoted KEY=value lines of all settings (no credentials), for the VM side.
cfg_env_file() {
  local k
  for k in $(printf '%s\n' "${!CFG[@]}" | sort); do
    [[ "$k" == _* ]] && continue
    printf '%s=%q\n' "$k" "${CFG[$k]}"
  done
}

cfg_show() {
  local k v t
  for k in "${SCHEMA_KEYS[@]}"; do
    case "${SCHEMA_FILE[$k]}" in
      sec) ((SECRETS_LOADED)) || continue
           v="${SEC[$k]}"; t="${SCHEMA_TYPE[$k]}"
           [[ "$t" == secret || "$t" == url ]] && [[ -n "$v" ]] && v="••••" ;;
      *)   v="${CFG[$k]}" ;;
    esac
    printf '%-34s %s\n' "$k" "$v"
  done
  printf '\n# derived (not settable)\n'
  for k in $(printf '%s\n' "${!CFG[@]}" | grep '^D_' | sort); do
    printf '%-34s %s\n' "$k" "${CFG[$k]//$'\n'/ | }"
  done
}

# ------------------------------------------------------------ credentials ---
# config init-secrets and secrets rotate run on the ADMIN'S MACHINE (PLAN.md §10.2).
# They let sops open the decrypted file in a temporary location and use
# lib/secrets-fill.sh as the "editor", so this script never handles plaintext files.

secrets_gen_spec() {  # "KEY:pw KEY:salt ..." for all generated keys
  local k g out=""
  for k in "${SCHEMA_KEYS[@]}"; do
    [[ "${SCHEMA_FILE[$k]}" == sec ]] || continue
    g="$(schema_gen "$k")"; [[ -n "$g" ]] && out+="$k:$g "
  done
  printf '%s' "${out% }"
}

secrets_init() {
  local svc="$1" f
  f="$(cfg_secrets_file "$svc")"
  need_cmd sops
  grep -q 'age1REPLACE' "$FSWP_ROOT/.sops.yaml" && die ".sops.yaml still has placeholder age keys; put your admin, host and recovery public keys in it first (README.md)"
  if [[ ! -f "$f" ]]; then
    log "creating services/$svc.secrets.env from the template"
    (umask 077 && cp "$FSWP_ROOT/services/example.secrets.env.template" "$f")
    FSWP_FILL_SPEC="$(secrets_gen_spec)" FSWP_FILL_MODE=empty "$FSWP_ROOT/lib/secrets-fill.sh" "$f"
    sops --encrypt --in-place "$f" || { shred -u "$f"; die "sops could not encrypt $f"; }
  elif secrets_is_encrypted "$f"; then
    log "filling empty generated values in services/$svc.secrets.env"
    EDITOR="$FSWP_ROOT/lib/secrets-fill.sh" FSWP_FILL_SPEC="$(secrets_gen_spec)" FSWP_FILL_MODE=empty sops "$f" || [[ $? == 200 ]]
  else
    die "$f exists but is not encrypted. Encrypt it first: sops --encrypt --in-place $f"
  fi
  log "done. Now add the values that come from outside (tunnel token, SMTP login, Turnstile secret, WPScan token, off-site storage keys):"
  info "sops $f"
}

# secrets rotate WHAT: new random values for the chosen credentials.
secrets_rotate() {
  local svc="$1" what="$2" f keys=""
  f="$(cfg_secrets_file "$svc")"
  case "$what" in
    db)        keys="DB_PASSWORD:pw DB_ROOT_PASSWORD:pw" ;;
    redis)     keys="REDIS_PASSWORD:pw" ;;
    wp-admin)  keys="WP_ADMIN_PASSWORD:pw" ;;
    salts)     keys="WP_AUTH_KEY:salt WP_SECURE_AUTH_KEY:salt WP_LOGGED_IN_KEY:salt WP_NONCE_KEY:salt WP_AUTH_SALT:salt WP_SECURE_AUTH_SALT:salt WP_LOGGED_IN_SALT:salt WP_NONCE_SALT:salt" ;;
    backup)    keys="BACKUP_PASSWORD:pw" ;;
    vm-admin)  keys="VM_ADMIN_PASSWORD:pw" ;;
    all)       keys="$(secrets_gen_spec)"; keys="${keys//BACKUP_OFFSITE_PASSWORD:pw/}" ;;
    *) die "secrets rotate: unknown '$what' (db, redis, wp-admin, salts, backup, vm-admin, all)" ;;
  esac
  secrets_is_encrypted "$f" || die "$f is missing or not encrypted"
  need_cmd sops
  EDITOR="$FSWP_ROOT/lib/secrets-fill.sh" FSWP_FILL_SPEC="$keys" FSWP_FILL_MODE=rotate sops "$f" || [[ $? == 200 ]]
  log "rotated: $(echo "$keys" | sed 's/:[a-z]*//g'). Commit and push; the next 'stack' (or 'host' for backup) run on the host applies it."
}
