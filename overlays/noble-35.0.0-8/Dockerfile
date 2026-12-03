# Nextcloud 35.0.0-8: the released 35.0.0-7 image with Euro-Office, the
# Document Server behind Nextcloud Office, built in and off by default.
#
# The install field EURO_OFFICE=1 turns it on. It runs only while the
# container has at least 8 GB of memory (eurooffice/eurooffice.sh); below that
# Nextcloud runs as in 35.0.0-7 and the admin gets a notification.
#
# What this layer adds:
#   - nextcloud-office-documentserver from Nextcloud's signed APT repository
#     (key pinned in this directory), installed the way its Docker image does
#     (DS_DOCKER_INSTALLATION: no systemd, no services started), against a
#     throwaway MySQL that is deleted again. At run time the Document Server
#     uses its own database and user in Nextcloud's MySQL;
#   - appbox-nginx-extras-shim, so the package's nginx-extras dependency is met
#     by the image's nginx.org nginx instead of replacing it with Ubuntu's;
#   - RabbitMQ, which the Document Server needs for its queue;
#   - no new scheduled job: the APT::Periodic settings and certbot's cron
#     entry that the dependencies bring are removed again;
#   - runit services rabbitmq, eo-docservice, eo-converter and eo-watch, all
#     with a "down" file, so nothing new starts unless eurooffice.sh says so;
#   - the Nextcloud Office connector (app id eurooffice), pinned by checksum,
#     which eurooffice.sh installs into Nextcloud when it turns Euro-Office on;
#   - 30_installer.sh calling eurooffice.sh before it stops its services
#     (recorded in release/30_installer.sh.diff), and an include for the
#     /eurooffice/ location in both servers of the Nextcloud site.
FROM repo.cylo.net/nextcloud@sha256:d778b44909170eed5d9f0fd8fb31f40cb727cb5139a3f135c0510694c962dc38

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG DS_VERSION=9.3.8-0
ARG DS_SIGNER_FPR=C013F0BEF96800BBBC4D93DDE6E70E5FA287C3D0
ARG EUROOFFICE_APP_VERSION=11.0.6
ARG EUROOFFICE_APP_SHA256=12a0cb41694bdf9e29a99d569069d15cc711bf54290ef8ae24d4b668ceeab9fd

COPY nextcloud-office.asc /etc/apt/keyrings/nextcloud-office.asc
COPY eurooffice/appbox-nginx-extras-shim.ctl /tmp/shim/appbox-nginx-extras-shim.ctl

RUN set -eux; \
    export DEBIAN_FRONTEND=noninteractive; \
    [ "$(gpg --show-keys --with-colons /etc/apt/keyrings/nextcloud-office.asc | awk -F: '$1 == "fpr" { print $10; exit }')" = "$DS_SIGNER_FPR" ]; \
    chmod 0644 /etc/apt/keyrings/nextcloud-office.asc; \
    echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/nextcloud-office.asc] https://download.nextcloud.com/office/repo/deb stable main" \
        > /etc/apt/sources.list.d/nextcloud-office.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends equivs; \
    (cd /tmp/shim && equivs-build appbox-nginx-extras-shim.ctl && dpkg -i appbox-nginx-extras-shim_*_all.deb); \
    apt-get purge -y --auto-remove equivs; \
    apt-get install -y --no-install-recommends rabbitmq-server; \
    # A throwaway MySQL for the package's install script, deleted below.
    install -d /tmp/ds-build-mysql /tmp/ds-build-run; \
    mysqld --initialize-insecure --user=root --datadir=/tmp/ds-build-mysql; \
    (mysqld --user=root --datadir=/tmp/ds-build-mysql --port=3307 --bind-address=127.0.0.1 \
        --socket=/tmp/ds-build-run/mysqld.sock --mysqlx=OFF --log-error=/tmp/ds-build-run/error.log &); \
    for i in $(seq 1 60); do mysqladmin --socket=/tmp/ds-build-run/mysqld.sock ping >/dev/null 2>&1 && break; sleep 1; done; \
    mysql --socket=/tmp/ds-build-run/mysqld.sock -uroot -e \
        "CREATE USER 'ds'@'%' IDENTIFIED BY 'build-only'; CREATE DATABASE ds; GRANT ALL ON ds.* TO 'ds'@'%';"; \
    printf '%s\n' \
        "ds ds/db-type select mysql" "ds ds/db-host string 127.0.0.1" "ds ds/db-port string 3307" \
        "ds ds/db-user string ds" "ds ds/db-pwd password build-only" "ds ds/db-name string ds" \
        "ds ds/jwt-enabled boolean true" \
        "ttf-mscorefonts-installer msttcorefonts/accepted-mscorefonts-eula select true" | debconf-set-selections; \
    DS_DOCKER_INSTALLATION=1 apt-get install -y --no-install-recommends "nextcloud-office-documentserver=$DS_VERSION"; \
    mysqladmin --socket=/tmp/ds-build-run/mysqld.sock -uroot shutdown; \
    while pgrep -x mysqld >/dev/null; do sleep 1; done; \
    rm -rf /tmp/ds-build-mysql /tmp/ds-build-run /tmp/shim; \
    # No build-time secret stays in the image: the package wrote the throwaway
    # database and a generated JWT secret into local.json and debconf.
    # eurooffice.sh writes this container's values before anything starts.
    echo '{}' > /etc/nextcloud-office/documentserver/local.json; \
    chown ds:ds /etc/nextcloud-office/documentserver/local.json; \
    chmod 0640 /etc/nextcloud-office/documentserver/local.json; \
    echo PURGE | debconf-communicate nextcloud-office-documentserver >/dev/null; \
    # Fonts and the cache tag, which the Docker install mode leaves for later.
    documentserver-generate-allfonts.sh false; \
    # The cache tag (browser cache-buster) comes from the versions, not the
    # build time, so every build of this release has the same files.
    documentserver-flush-cache.sh -h "$(printf 'nextcloud-35.0.0-8 %s' "$DS_VERSION" | md5sum | cut -c1-32)" -r false; \
    # The example app is not run; its config held a generated JWT secret.
    echo '{}' > /etc/nextcloud-office/documentserver-example/local.json; \
    # Serve the Document Server on 127.0.0.1:8095 only; Nextcloud keeps port 80.
    sed -i -E 's/^(\s*)listen\s+\[::\].*$//; s/^(\s*)listen\s+[^;]*;/\1listen 127.0.0.1:8095;/' \
        /etc/nextcloud-office/documentserver/nginx/ds.conf; \
    # The fonts installer (through update-notifier-common) and certbot bring
    # scheduled jobs the base image never ran: APT::Periodic settings, which
    # make the existing cron.daily/apt-compat run apt-get update every day,
    # the Ubuntu Pro apt hook, and certbot renewals. Nothing here uses them.
    rm -f /etc/apt/apt.conf.d/10periodic /etc/apt/apt.conf.d/15update-stamp \
        /etc/apt/apt.conf.d/20archive /etc/apt/apt.conf.d/99update-notifier \
        /etc/apt/apt.conf.d/20apt-esm-hook.conf /etc/cron.d/certbot; \
    # The example app and the admin panel are not run here: do not serve them.
    rm -f /etc/nginx/includes/ds-example.conf /etc/nginx/includes/ds-adminpanel.conf; \
    # nginx runs as appbox and serves the Document Server's cache and fonts.
    usermod -aG ds appbox; \
    apt-get clean; rm -rf /var/lib/apt/lists/*

RUN --mount=type=bind,source=eurooffice,target=/tmp/eurooffice \
    set -eux; \
    curl -fsSL -o /app-sources/eurooffice-app.tar.gz \
        "https://github.com/nextcloud-releases/eurooffice/releases/download/v${EUROOFFICE_APP_VERSION}/eurooffice-v${EUROOFFICE_APP_VERSION}.tar.gz"; \
    echo "$EUROOFFICE_APP_SHA256  /app-sources/eurooffice-app.tar.gz" | sha256sum -c -; \
    install -m 0755 /tmp/eurooffice/eurooffice.sh /app-sources/eurooffice.sh; \
    install -m 0644 /tmp/eurooffice/eurooffice-location.conf /app-sources/eurooffice-location.conf; \
    install -d -m 0755 /etc/nginx/appbox-eurooffice; \
    for svc in rabbitmq eo-docservice eo-converter eo-watch; do \
        install -d -m 0755 "/etc/service/$svc"; \
        install -m 0755 "/tmp/eurooffice/service/$svc.run" "/etc/service/$svc/run"; \
        touch "/etc/service/$svc/down"; \
    done; \
    # Both servers of the Nextcloud site include the location while it is on.
    grep -c 'location = /robots.txt {' /app-sources/nextcloud.conf | grep -qx 2; \
    sed -i 's|^\(\s*\)location = /robots.txt {|\1include /etc/nginx/appbox-eurooffice/*.conf;\n\n\1location = /robots.txt {|' \
        /app-sources/nextcloud.conf; \
    [ "$(grep -c 'include /etc/nginx/appbox-eurooffice/\*.conf;' /app-sources/nextcloud.conf)" = 2 ]

COPY --chmod=0775 30_installer.sh /etc/my_init.d/30_installer.sh
