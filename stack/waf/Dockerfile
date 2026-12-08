# fswp/waf: OWASP ModSecurity CRS nginx image + the CRS WordPress plugin (PLAN.md §7.5).
# Paths inside the base image differ between versions, so they are found at build
# time and exposed under fixed names; the build fails loudly if one is missing.
ARG CRS_IMAGE
FROM ${CRS_IMAGE}
USER root
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]
# Copied, not ADDed: the archive is checked and unpacked selectively below.
# hadolint ignore=DL3010
COPY crs-wordpress.tar.gz /tmp/crs-wordpress.tar.gz
RUN set -eux; \
    mod="$(find / -xdev -name ngx_http_modsecurity_module.so 2>/dev/null | head -1)"; \
    test -n "$mod"; ln -sf "$mod" /usr/lib/fswp-ngx-modsecurity.so; \
    rules="$(find / -xdev -name REQUEST-901-INITIALIZATION.conf 2>/dev/null | head -1)"; \
    test -n "$rules"; ln -sfn "$(dirname "$(dirname "$rules")")" /opt/fswp-crs; \
    test -f /opt/fswp-crs/crs-setup.conf.example; \
    msc="$(find / -xdev -name modsecurity.conf -path '*modsecurity*' 2>/dev/null | head -1)"; \
    test -n "$msc"; ln -sfn "$(dirname "$msc")" /opt/fswp-modsec; \
    test -f /opt/fswp-modsec/unicode.mapping; \
    mkdir -p /tmp/p /opt/fswp-plugins; \
    tar -xzf /tmp/crs-wordpress.tar.gz -C /tmp/p --strip-components=1; \
    cp /tmp/p/plugins/*.conf /opt/fswp-plugins/; \
    ls /opt/fswp-plugins/*-before.conf; \
    rm -rf /tmp/p /tmp/crs-wordpress.tar.gz; \
    test -f /etc/nginx/mime.types
USER 101
