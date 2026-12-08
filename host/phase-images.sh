# shellcheck shell=bash
# Container images are pulled, built and scanned ON THE HOST, then copied into the
# VM; the VM never contacts a registry (PLAN.md §7.1, review C24).
#
# stack/versions.conf  tags and download versions you choose (may say "latest")
# stack/images.lock    exact digests and checksums, written by `images pin`, committed

container_cli() {
  if command -v podman >/dev/null; then echo podman
  elif command -v docker >/dev/null; then echo docker
  else die "need podman (host) or docker/podman (your machine, for images pin)"; fi
}

# Image tags this service needs, from its settings and stack/versions.conf
images_wanted() {
  printf '%s\n' \
    "wordpress wordpress:${CFG[WP_VERSION]}-php${CFG[PHP_VERSION]}-fpm" \
    "mysql mysql:${CFG[DB_IMAGE_VERSION]}" \
    "nginx nginx:$(versions_val NGINX_TAG)" \
    "waf owasp/modsecurity-crs:$(versions_val CRS_TAG)" \
    "cloudflared cloudflare/cloudflared:$(versions_val CLOUDFLARED_TAG)" \
    "alpine alpine:$(versions_val ALPINE_TAG)"
  [[ "${CFG[REDIS_ENABLED]}" == yes ]] && echo "redis ${CFG[D_REDIS_IMAGE]}"
  return 0
}
versions_val() {
  local v; v="$(sed -n "s/^$1=//p" "$FSWP_ROOT/stack/versions.conf" | head -1)"
  [[ -n "$v" ]] || die "stack/versions.conf has no $1"
  echo "$v"
}
lock_image() { awk -v t="$1" '$1=="image" && $2==t {print $3; exit}' "$FSWP_ROOT/stack/images.lock" 2>/dev/null; }

github_latest_tag() {
  curl -fsSL "https://api.github.com/repos/$1/releases/latest" | jq -r '.tag_name'
}

# images pin: resolve digests and download checksums; run on your machine, then commit.
images_pin() {
  local cli lock="$FSWP_ROOT/stack/images.lock" tmp name tag digest
  cli="$(container_cli)"
  need_cmd curl jq sha256sum
  tmp="$(mktemp)"; trap 'rm -f "$tmp"' RETURN
  [[ -f "$lock" ]] && grep -v '^#' "$lock" >"$tmp" || true
  set_line() { grep -v "^$1 $2 " "$tmp" >"$tmp.n" || true; mv "$tmp.n" "$tmp"; echo "$1 $2 $3" >>"$tmp"; }

  while read -r name tag; do
    log "pinning $tag"
    $cli pull -q "docker.io/$tag" >/dev/null || die "could not pull $tag"
    digest="$($cli image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "docker.io/$tag" | head -1)"
    digest="${digest##*@}"
    [[ "$digest" == sha256:* ]] || die "no digest for $tag"
    set_line image "$tag" "$digest"
  done < <(images_wanted)

  # Downloads: name version url sha256
  local v url sha f
  pin_file() {  # pin_file NAME VERSION URL
    f="$(mktemp)"; curl -fsSL -o "$f" "$3" || die "download failed: $3"
    sha="$(sha256sum "$f" | cut -d' ' -f1)"; rm -f "$f"
    grep -v "^file $1 " "$tmp" >"$tmp.n" || true; mv "$tmp.n" "$tmp"
    echo "file $1 $2 $3 $sha" >>"$tmp"
    info "$1 $2 sha256 $sha"
  }
  v="$(versions_val WPCLI_VERSION)"; [[ "$v" == latest ]] && v="$(github_latest_tag wp-cli/wp-cli)"; v="${v#v}"
  url="https://github.com/wp-cli/wp-cli/releases/download/v$v/wp-cli-$v.phar"
  # wp-cli publishes a SHA-512; check it before trusting the download
  local pub; pub="$(curl -fsSL "$url.sha512" | cut -d' ' -f1)"
  f="$(mktemp)"; curl -fsSL -o "$f" "$url"
  [[ "$(sha512sum "$f" | cut -d' ' -f1)" == "$pub" ]] || die "wp-cli $v does not match its published SHA-512"
  rm -f "$f"; pin_file wp-cli "$v" "$url"

  v="$(versions_val REDIS_CACHE_VERSION)"
  [[ "$v" == latest ]] && v="$(curl -fsSL 'https://api.wordpress.org/plugins/info/1.2/?action=plugin_information&request[slug]=redis-cache' | jq -r .version)"
  pin_file redis-cache "$v" "https://downloads.wordpress.org/plugin/redis-cache.$v.zip"

  v="$(versions_val CRS_WP_PLUGIN_VERSION)"; [[ "$v" == latest ]] && v="$(github_latest_tag coreruleset/wordpress-rule-exclusions-plugin)"
  pin_file crs-wordpress "$v" "https://github.com/coreruleset/wordpress-rule-exclusions-plugin/archive/refs/tags/$v.tar.gz"

  v="$(versions_val DEBIAN_CIS_VERSION)"; [[ "$v" == latest ]] && v="$(github_latest_tag ovh/debian-cis)"
  pin_file debian-cis "$v" "https://github.com/ovh/debian-cis/archive/refs/tags/$v.tar.gz"

  { echo "# Written by 'fswp.sh images pin' on $(date -u +%F). Commit this file."
    echo "# image <tag> <digest> | file <name> <version> <url> <sha256>"
    sort "$tmp"; } >"$lock"
  log "wrote stack/images.lock. Review the diff, then commit it."
}

# build_images: pull pinned bases, build custom images, scan, save one archive.
# Sets CFG[D_IMG_*] (image names inside the VM) and IMAGES_TAR.
build_images() {
  need_cmd podman trivy
  local tag ctx name base digest images=()
  tag="$(git -C "$FSWP_ROOT" rev-parse --short=10 HEAD 2>/dev/null || echo dev)"
  [[ -z "$(git -C "$FSWP_ROOT" status --porcelain 2>/dev/null)" ]] || tag+="-dirty"
  CFG[D_IMAGE_TAG]="$tag"
  ctx="${CFG[BASE_DIR]}/staging/build"
  run rm -rf "$ctx"; run install -d -m 0700 "$ctx"

  # 1. third-party bases, by digest
  local -A pinned=()
  while read -r name base; do
    digest="$(lock_image "$base")"
    [[ -n "$digest" ]] || die "$base is not pinned in stack/images.lock; run 'fswp.sh --service ${CFG[SERVICE_NAME]} images pin' on your machine and commit"
    run podman pull -q "docker.io/$base@$digest" >/dev/null
    pinned[$name]="docker.io/$base@$digest"
  done < <(images_wanted)

  # 2. downloads for the builds
  install -d "$ctx/wordpress" "$ctx/waf" "$ctx/egress-proxy"
  cp -a "$FSWP_ROOT/stack/wordpress/." "$ctx/wordpress/"
  cp -a "$FSWP_ROOT/stack/waf/." "$ctx/waf/"
  cp -a "$FSWP_ROOT/stack/egress-proxy/." "$ctx/egress-proxy/"
  [[ "$DRY_RUN" == 1 ]] || {
    fetch_pinned wp-cli "$ctx/wordpress/wp-cli.phar"
    fetch_pinned redis-cache "$ctx/wordpress/redis-cache.zip"
    fetch_pinned crs-wordpress "$ctx/waf/crs-wordpress.tar.gz"
  }

  # 3. custom images
  short() { local d="${1##*@sha256:}"; echo "${d:0:12}"; }
  CFG[D_IMG_WORDPRESS]="fswp/wordpress:$tag"
  CFG[D_IMG_NGINX]="fswp/nginx:$tag"
  CFG[D_IMG_WAF]="fswp/waf:$tag"
  CFG[D_IMG_EGRESS_PROXY]="fswp/egress-proxy:$tag"
  log "building images (tag $tag)"
  run podman build -q --pull=never --target wordpress -t "${CFG[D_IMG_WORDPRESS]}" \
    --build-arg "WP_IMAGE=${pinned[wordpress]}" --build-arg "NGINX_IMAGE=${pinned[nginx]}" \
    --build-arg "REDIS_ENABLED=${CFG[REDIS_ENABLED]}" --build-arg "PHPREDIS_VERSION=$(versions_val PHPREDIS_VERSION)" \
    "$ctx/wordpress" >/dev/null
  run podman build -q --pull=never --target nginx -t "${CFG[D_IMG_NGINX]}" \
    --build-arg "WP_IMAGE=${pinned[wordpress]}" --build-arg "NGINX_IMAGE=${pinned[nginx]}" \
    --build-arg "REDIS_ENABLED=${CFG[REDIS_ENABLED]}" "$ctx/wordpress" >/dev/null
  run podman build -q --pull=never -t "${CFG[D_IMG_WAF]}" --build-arg "CRS_IMAGE=${pinned[waf]}" "$ctx/waf" >/dev/null
  run podman build -q --pull=never -t "${CFG[D_IMG_EGRESS_PROXY]}" --build-arg "ALPINE_IMAGE=${pinned[alpine]}" "$ctx/egress-proxy" >/dev/null
  images+=("${CFG[D_IMG_WORDPRESS]}" "${CFG[D_IMG_NGINX]}" "${CFG[D_IMG_WAF]}" "${CFG[D_IMG_EGRESS_PROXY]}")

  # 4. third-party images renamed fswp/<name>:<digest> (a loaded image has no registry digest)
  for name in mysql cloudflared redis; do
    [[ -n "${pinned[$name]:-}" ]] || continue
    local local_name; local_name="fswp/$name:$(short "${pinned[$name]}")"
    run podman tag "${pinned[$name]}" "$local_name"
    CFG[D_IMG_${name^^}]="$local_name"
    images+=("$local_name")
  done
  [[ -n "${CFG[D_IMG_REDIS]:-}" ]] || CFG[D_IMG_REDIS]="fswp/redis:disabled"

  # 5. scan (stop on unfixed HIGH/CRITICAL unless accepted in stack/trivy-ignore.yaml)
  local img scan="$ctx/scan.tar"
  for img in "${images[@]}"; do
    [[ "$DRY_RUN" == 1 ]] && { info "[dry-run] trivy $img"; continue; }
    podman save -q -o "$scan" "$img"
    trivy image --quiet --input "$scan" --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 \
      --ignorefile "$FSWP_ROOT/stack/trivy-ignore.yaml" >"${CFG[BASE_DIR]}/reports/trivy-${img//[\/:]/_}.txt" 2>&1 \
      || { cat "${CFG[BASE_DIR]}/reports/trivy-${img//[\/:]/_}.txt" >&2; die "Trivy found unfixed HIGH/CRITICAL issues in $img (accept with a reason in stack/trivy-ignore.yaml, or update)"; }
    rm -f "$scan"
  done
  info "Trivy: no unaccepted HIGH/CRITICAL findings"

  # 6. one archive for the VM
  IMAGES_TAR="${CFG[BASE_DIR]}/staging/images.tar"
  run rm -f "$IMAGES_TAR"
  run podman save -q -m --format docker-archive -o "$IMAGES_TAR" "${images[@]}"
}
