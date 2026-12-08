# One Dockerfile, two images built and tagged together (PLAN.md §7.3, review A5):
#   --target wordpress  -> fswp/wordpress (PHP-FPM, also used by the cron worker and wp-cli)
#   --target nginx      -> fswp/nginx     (same WordPress core for static files)
# Base images are passed in by digest from stack/images.lock.
ARG WP_IMAGE
ARG NGINX_IMAGE

# ---- core: WordPress core + our wp-config + must-use plugins -----------------
FROM ${WP_IMAGE} AS core
ARG REDIS_ENABLED=no
COPY wp-config.php /tmp/fswp/wp-config.php
COPY mu-plugins/ /tmp/fswp/mu-plugins/
COPY redis-cache.zip /tmp/fswp/redis-cache.zip
# hadolint ignore=SC2016
RUN set -eux; \
    cp -a /usr/src/wordpress /core; \
    rm -rf /core/wp-content/plugins /core/wp-content/themes /core/wp-config-sample.php /core/readme.html /core/license.txt; \
    install -d /core/wp-content/plugins /core/wp-content/themes /core/wp-content/uploads /core/wp-content/languages /core/wp-content/upgrade /core/wp-content/mu-plugins; \
    cp /tmp/fswp/mu-plugins/*.php /core/wp-content/mu-plugins/; \
    cp /tmp/fswp/wp-config.php /core/wp-config.php; \
    if [ "$REDIS_ENABLED" = yes ]; then \
      php -r '$z = new ZipArchive; $z->open("/tmp/fswp/redis-cache.zip") === true || exit(1); \
              $d = $z->getFromName("redis-cache/includes/object-cache.php"); $d !== false || exit(2); \
              file_put_contents("/core/wp-content/object-cache.php", $d);'; \
    fi; \
    chown -R root:root /core; chmod -R a+rX,go-w /core

# ---- wordpress: PHP-FPM, runs as www-data (33) -----------------------------
FROM ${WP_IMAGE} AS wordpress
ARG PHPREDIS_VERSION
# Build tools are removed again in the same layer, so their versions do not matter.
# hadolint ignore=DL3008,SC2086
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends $PHPIZE_DEPS; \
    pecl install "redis-${PHPREDIS_VERSION}"; \
    docker-php-ext-enable redis; \
    apt-get purge -y --auto-remove $PHPIZE_DEPS; \
    rm -rf /var/lib/apt/lists/* /tmp/pear
COPY wp-cli.phar /usr/local/bin/wp
COPY php/fswp.ini "$PHP_INI_DIR/conf.d/zz-fswp.ini"
COPY php/zz-fswp-pool.conf /usr/local/etc/php-fpm.d/zz-fswp.conf
COPY imagemagick-policy.xml /tmp/fswp-policy.xml
COPY bin/ /usr/local/bin/
RUN set -eux; \
    chmod 0755 /usr/local/bin/wp /usr/local/bin/fswp-fpm /usr/local/bin/fswp-cron /usr/local/bin/fswp-wp; \
    found=0; for d in /etc/ImageMagick-6 /etc/ImageMagick-7; do \
      if [ -d "$d" ]; then cp /tmp/fswp-policy.xml "$d/policy.xml"; found=1; fi; done; \
    [ "$found" = 1 ] || { echo "no ImageMagick config directory found" >&2; exit 1; }; \
    rm /tmp/fswp-policy.xml; \
    rm -rf /var/www/html; \
    php -r 'exit(extension_loaded("redis") ? 0 : 1);'
COPY --from=core /core /var/www/html
WORKDIR /var/www/html
USER 33:33
ENTRYPOINT ["/usr/local/bin/fswp-fpm"]

# ---- nginx: same core files for static content ------------------------------
FROM ${NGINX_IMAGE} AS nginx
COPY --from=core /core /var/www/html
RUN rm -f /etc/nginx/conf.d/default.conf
