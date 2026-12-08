# fswp/egress-proxy: Squid with a domain allow-list (PLAN.md §7.12)
ARG ALPINE_IMAGE
FROM ${ALPINE_IMAGE}
# The base image is pinned by digest; squid comes from that Alpine release's repository.
# Pinning the package version too would block its security updates.
# hadolint ignore=DL3018
RUN apk add --no-cache squid && squid -v
# hadolint ignore=DL3066
USER squid
