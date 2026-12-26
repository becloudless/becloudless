# Homer (the dashboard of app-homer) with the logos of the apps in `/www/assets/logos/<app>.<svg|png>`.
#
# The apps are behind the login of authelia: the logo of a tile can not be the favicon of the app (a user that has no access to the app, whose tile
# is greyed out, would not see it). The logos are files of Homer itself, which has no login, and no third party sees the browsers.
# The names are the ones of the tiles of app-homer (`logo: assets/logos/<app>.svg`). Not an app of the icons: whoami (the tile has a font icon).
FROM --platform=$BUILDPLATFORM alpine:3.24.4 AS fetch

RUN apk add --no-cache curl=8.23.0-r0

# The icons of https://github.com/homarr-labs/dashboard-icons (Apache-2.0, the logos belong to their projects), at a commit: the icons of a
# branch change without notice.
# renovate: datasource=github-commits depName=homarr-labs/dashboard-icons
ARG DASHBOARD_ICONS_REVISION=a3b1928ca23eb004d33577c7473474aeb0d58bef

WORKDIR /logos

# `<app> <icon of the set>`: the variant of an icon that is made for a dark background when there are several (the theme of app-homer is dark)
RUN set -eu; \
    download() { curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o "$1" "$2"; }; \
    base="https://raw.githubusercontent.com/homarr-labs/dashboard-icons/${DASHBOARD_ICONS_REVISION}"; \
    while read -r app icon; do \
      ext="${icon##*.}"; \
      download "${app}.${ext}" "${base}/${icon}"; \
    done <<'EOF'
alertmanager svg/alertmanager.svg
authelia svg/authelia.svg
element svg/element.svg
forgejo svg/forgejo.svg
frigate svg/frigate.svg
grafana svg/grafana.svg
immich svg/immich.svg
jellyfin svg/jellyfin.svg
lidarr svg/lidarr.svg
lldap svg/lldap-dark.svg
loki svg/loki.svg
longhorn svg/longhorn.svg
mailu png/mailu.png
paperless svg/paperless-dark.svg
pinchflat png/pinchflat.png
prometheus svg/prometheus.svg
prowlarr svg/prowlarr.svg
qbittorrent svg/qbittorrent.svg
radarr svg/radarr.svg
seafile svg/seafile.svg
seerr svg/seerr.svg
sonarr svg/sonarr.svg
syncthing svg/syncthing.svg
vaultwarden svg/vaultwarden-light.svg
vikunja svg/vikunja.svg
EOF

# the logo of app-su, it has no icon in the set: the same file as docker/misc/app-su/internal/web/static/logo.svg (the build context is this folder)
COPY su.svg /logos/su.svg

# a failed download must fail the build, not ship an error page that the browsers would show as a broken image
RUN set -eu; \
    for f in /logos/*.svg; do \
      grep -q '<svg' "$f" || { echo "$f is not an SVG"; exit 1; }; \
    done; \
    for f in /logos/*.png; do \
      head -c 8 "$f" | od -An -tx1 | grep -q '89 50 4e 47 0d 0a 1a 0a' || { echo "$f is not a PNG"; exit 1; }; \
    done; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o LICENSE-dashboard-icons \
      "https://raw.githubusercontent.com/homarr-labs/dashboard-icons/${DASHBOARD_ICONS_REVISION}/LICENSE"; \
    chmod 0755 /logos; \
    chmod 0644 /logos/*

FROM b4bz/homer:v26.11.4

COPY --from=fetch /logos /www/assets/logos
