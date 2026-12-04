#!/bin/bash
# Euro-Office (Nextcloud Office) for the Appbox Nextcloud app.
#
# The Document Server runs only when the app was installed with
# EURO_OFFICE=1 and the container has at least 8 GB of memory (Appbox sets
# the limit as Memory x 10^9 bytes, so 8 GB is 8,000,000,000). Below that,
# Nextcloud keeps running without it.
#
#   eurooffice.sh boot   from /etc/my_init.d/30_installer.sh, while MySQL,
#                        Redis and PHP run and Nextcloud is installed, before
#                        runit starts the services. Switches services with
#                        runit "down" files.
#   eurooffice.sh watch  from the runit service eo-watch, every minute. A
#                        boost changes the memory limit without a restart, so
#                        this turns Euro-Office on when the limit reaches 8 GB
#                        and off when it drops below. It also enables the
#                        Nextcloud Office connector once the Document Server
#                        answers (see connect).
#
# It never stops Nextcloud: every failure is logged and leaves Euro-Office
# off. Lines start with "appbox-eurooffice:" and never contain secrets.

set -u

readonly min_bytes=8000000000
readonly state_dir=/home/appbox/config/eurooffice
readonly ds_dir=/var/www/nextcloud-office/documentserver
readonly ds_conf=/etc/nextcloud-office/documentserver
readonly nc_dir=/home/appbox/public_html
readonly app_tarball=/app-sources/eurooffice-app.tar.gz
readonly nginx_snippets=/etc/nginx/appbox-eurooffice
readonly ds_port=8095
readonly ds_services="rabbitmq eo-docservice eo-converter"
readonly db_name=eurooffice
readonly db_user=eurooffice
# Present while the connector is enabled and its check has run since the
# Document Server last started.
readonly connected=$state_dir/connected

mode=${1:-}

log() {
    echo "appbox-eurooffice: $*"
}

# Runs occ as the appbox user. Arguments are passed through unchanged.
occ() {
    su -s /bin/sh appbox -c 'cd /home/appbox/public_html && exec php occ --no-interaction "$@"' -- occ "$@"
}

# Prints the container's memory limit in bytes, "unlimited", or "unknown"
# when no limit can be read (then Euro-Office stays off).
memory_limit() {
    local value=
    if [ -r /sys/fs/cgroup/memory.max ]; then
        value=$(cat /sys/fs/cgroup/memory.max)
    elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
        value=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)
    fi
    case "$value" in
        max) echo unlimited ;;
        ''|*[!0-9]*) echo unknown ;;
        *)
            # cgroup v1 reports "no limit" as a number close to 2^63.
            if [ "${#value}" -ge 19 ]; then echo unlimited; else echo "$value"; fi
            ;;
    esac
}

# Prints on, memory or off: what Euro-Office should be now.
desired_state() {
    [ "${EURO_OFFICE:-0}" = 1 ] || { echo off; return; }
    local limit
    limit=$(memory_limit)
    case "$limit" in
        unlimited) echo on ;;
        unknown) echo memory ;;
        *) if [ "$limit" -ge "$min_bytes" ]; then echo on; else echo memory; fi ;;
    esac
}

current_state() {
    cat "$state_dir/state" 2>/dev/null || echo off
}

save_state() {
    printf '%s\n' "$1" > "$state_dir/state.tmp" && mv -f "$state_dir/state.tmp" "$state_dir/state"
}

# Creates a random hex secret in $state_dir/$1 once and prints it.
secret() {
    local file=$state_dir/$1
    if [ ! -s "$file" ]; then
        (umask 077; openssl rand -hex 32 > "$file.tmp") && mv -f "$file.tmp" "$file" || return 1
    fi
    cat "$file"
}

memory_gb() {
    local limit
    limit=$(memory_limit)
    case "$limit" in unlimited|unknown) echo "$limit"; return ;; esac
    awk -v b="$limit" 'BEGIN { printf "%.1f", b / 1000000000 }'
}

# The Document Server's own database in Nextcloud's MySQL, with its own user.
# createdb.sql only creates missing tables, so it is safe on every start.
setup_database() {
    local db_pass
    db_pass=$(secret db_password) || return 1
    MYSQL_PWD=$MYSQL_ROOT_PASSWORD mysql -uroot --socket=/run/mysqld/mysqld.sock <<SQL || return 1
CREATE DATABASE IF NOT EXISTS \`$db_name\` DEFAULT CHARACTER SET utf8 DEFAULT COLLATE utf8_general_ci;
CREATE USER IF NOT EXISTS '$db_user'@'localhost' IDENTIFIED BY '$db_pass';
CREATE USER IF NOT EXISTS '$db_user'@'127.0.0.1' IDENTIFIED BY '$db_pass';
ALTER USER '$db_user'@'localhost' IDENTIFIED BY '$db_pass';
ALTER USER '$db_user'@'127.0.0.1' IDENTIFIED BY '$db_pass';
GRANT ALL PRIVILEGES ON \`$db_name\`.* TO '$db_user'@'localhost';
GRANT ALL PRIVILEGES ON \`$db_name\`.* TO '$db_user'@'127.0.0.1';
SQL
    MYSQL_PWD=$db_pass mysql -u"$db_user" -h127.0.0.1 -P3306 "$db_name" < "$ds_dir/server/schema/mysql/createdb.sql"
}

# Writes this container's settings into the Document Server's local.json,
# which the image ships empty ({}).
configure_document_server() {
    local jwt db_pass link
    jwt=$(secret jwt_secret) || return 1
    db_pass=$(secret db_password) || return 1
    link=$(secret securelink_secret) || return 1
    # The converter starts (CPUs x maxprocesscount) workers, rounded up, and
    # sees every CPU of the host (about 170 MB each). Two are plenty for one
    # Nextcloud: 1.5 / CPUs rounds up to 2 on any host.
    local cpus own_ip
    cpus=$(grep -c '^processor' /proc/cpuinfo)
    [ "$cpus" -ge 1 ] 2>/dev/null || cpus=1
    # The container's own address, where $HOSTNAME resolves (Docker's hosts
    # entry). It changes when the container is recreated, and boot writes it
    # again then.
    own_ip=$(getent hosts "$HOSTNAME" | awk '{print $1; exit}')
    EO_JWT=$jwt EO_DB_PASS=$db_pass EO_LINK=$link EO_DB_NAME=$db_name EO_DB_USER=$db_user EO_CPUS=$cpus \
    EO_OWN_IP=$own_ip EO_HOST=$HOSTNAME \
    php -r '
        $file = $argv[1];
        $c = json_decode(file_get_contents($file), true);
        if (!is_array($c)) { fwrite(STDERR, "appbox-eurooffice: local.json is not valid JSON\n"); exit(1); }
        $jwt = getenv("EO_JWT");
        $c["services"]["CoAuthoring"]["sql"] = [
            "type" => "mysql", "dbHost" => "127.0.0.1", "dbPort" => 3306,
            "dbName" => getenv("EO_DB_NAME"), "dbUser" => getenv("EO_DB_USER"), "dbPass" => getenv("EO_DB_PASS"),
        ];
        $c["rabbitmq"]["url"] = "amqp://guest:guest@127.0.0.1";
        foreach (["browser", "inbox", "outbox", "session"] as $k) {
            $c["services"]["CoAuthoring"]["secret"][$k]["string"] = $jwt;
        }
        $c["services"]["CoAuthoring"]["token"]["enable"]["browser"] = true;
        $c["services"]["CoAuthoring"]["token"]["enable"]["request"]["inbox"] = true;
        $c["services"]["CoAuthoring"]["token"]["enable"]["request"]["outbox"] = true;
        $c["services"]["CoAuthoring"]["token"]["inbox"]["header"] = "AuthorizationJwt";
        $c["services"]["CoAuthoring"]["token"]["outbox"]["header"] = "AuthorizationJwt";
        // DocService listens on every address of the container and cannot
        // be bound to one. Allow the container itself only: 127.0.0.1, where
        // the Document Server nginx and Nextcloud call from, and its own
        // address and name, which the filter also checks for the files it
        // downloads from Nextcloud (StorageUrl). The filter reads
        // X-Forwarded-For, so another container on the same Cylo network
        // could still get past it by sending that header itself.
        $own = [["address" => "127.0.0.1", "allowed" => true], ["address" => "::1", "allowed" => true]];
        foreach (["EO_OWN_IP", "EO_HOST"] as $k) {
            if (getenv($k) !== false && getenv($k) !== "") { $own[] = ["address" => getenv($k), "allowed" => true]; }
        }
        $c["services"]["CoAuthoring"]["ipfilter"] = [
            "rules" => array_merge($own, [["address" => "*", "allowed" => false]]),
            "useforrequest" => true,
            "errorcode" => 403,
        ];
        // Nextcloud is reached inside the container, on a private address.
        $c["services"]["CoAuthoring"]["request-filtering-agent"]["allowPrivateIPAddress"] = true;
        $c["services"]["CoAuthoring"]["request-filtering-agent"]["allowMetaIPAddress"] = true;
        $c["storage"]["fs"]["secretString"] = getenv("EO_LINK");
        $c["FileConverter"]["converter"]["maxprocesscount"] = 1.5 / max(1, (int) getenv("EO_CPUS"));
        $tmp = $file . ".tmp";
        if (file_put_contents($tmp, json_encode($c, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES)) === false || !rename($tmp, $file)) { exit(1); }
    ' "$ds_conf/local.json" || return 1
    chown ds:ds "$ds_conf/local.json"
    chmod 0640 "$ds_conf/local.json"
    # nginx's secure links for cached files use the same secret.
    sed -i "s|set \$secure_link_secret .*;|set \$secure_link_secret $link;|" "$ds_conf/nginx/ds.conf"
}

# Serves the Document Server under /eurooffice/ on the Nextcloud site.
enable_nginx() {
    install -d -m 0755 "$nginx_snippets"
    cp /app-sources/eurooffice-location.conf "$nginx_snippets/location.conf"
}

disable_nginx() {
    rm -f "$nginx_snippets/location.conf"
}

# Installs the bundled connector when Nextcloud has none, enables it and
# points it at the Document Server.
enable_connector() {
    local jwt public_url
    jwt=$(secret jwt_secret) || return 1
    public_url="https://$HOSTNAME/eurooffice/"
    if [ ! -d "$nc_dir/apps/eurooffice" ] && [ ! -d "$nc_dir/custom_apps/eurooffice" ]; then
        log "installing the bundled Nextcloud Office connector"
        tar -xzf "$app_tarball" -C "$nc_dir/apps" || return 1
        chown -R appbox:appbox "$nc_dir/apps/eurooffice"
    fi
    occ app:enable eurooffice >/dev/null || return 1
    occ config:app:set eurooffice DocumentServerUrl --value="$public_url" >/dev/null || return 1
    occ config:app:set eurooffice DocumentServerInternalUrl --value="http://127.0.0.1:$ds_port/" >/dev/null || return 1
    occ config:app:set eurooffice StorageUrl --value="http://$HOSTNAME/" >/dev/null || return 1
    occ config:app:set eurooffice jwt_header --value=AuthorizationJwt >/dev/null || return 1
    occ config:app:set eurooffice jwt_secret --sensitive --value="$jwt" >/dev/null || return 1
}

# The Document Server's own health check, through its nginx on loopback.
ds_healthy() {
    [ "$(curl -s --max-time 5 "http://127.0.0.1:$ds_port/healthcheck" 2>/dev/null)" = true ]
}

# Enables the connector once the Document Server answers, then runs the
# connector's own check so the result it saves is a pass. Enabled any earlier,
# the connector's background check (every 5 minutes) can run while the
# Document Server is still starting: it saves the error, and Nextcloud hides
# the editor until a later check passes. Waits up to three minutes; eo-watch
# calls it again a minute later if the Document Server is not ready by then.
connect() {
    local _
    for _ in $(seq 1 36); do
        ds_healthy && break
        sleep 5
    done
    if ! ds_healthy; then
        log "the Document Server is not answering yet"
        return 1
    fi
    if ! enable_connector; then
        log "could not enable the Nextcloud Office connector; trying again in a minute"
        return 1
    fi
    # The check converts a file, which can fail while the converter starts.
    for _ in $(seq 1 12); do
        if occ eurooffice:documentserver --check >/dev/null 2>&1; then
            touch "$connected"
            log "editor available"
            return 0
        fi
        sleep 10
    done
    # The connector's background check takes over from here.
    touch "$connected"
    log "the Nextcloud Office connector's check fails; it tries again every 5 minutes"
    return 1
}

disable_connector() {
    if occ app:list --enabled --output=json 2>/dev/null | grep -q '"eurooffice"'; then
        occ app:disable eurooffice >/dev/null
    fi
}

# Tells Nextcloud's admin why Euro-Office is off. Only on the change into
# that state, so a restart does not repeat it.
notify_memory() {
    local admin=${ADMIN_USER:-admin} gb message
    gb=$(memory_gb)
    if [ "$gb" = unknown ]; then
        message="Euro-Office could not read this Nextcloud's memory limit, so it stays off. Contact Appbox support."
    else
        message="This Nextcloud has $gb GB of memory and Euro-Office needs at least 8 GB. Add boost slots to Nextcloud in your Appbox dashboard. Euro-Office turns on a few minutes after you add them."
    fi
    occ notification:generate "$admin" "Euro-Office is turned off" -l "$message" \
        >/dev/null 2>&1 || log "could not send the admin notification"
}

# boot: runit has not started yet, so "down" files decide what starts.
services_boot() {
    local svc
    for svc in $ds_services; do
        if [ "$1" = up ]; then rm -f "/etc/service/$svc/down"; else touch "/etc/service/$svc/down"; fi
    done
}

# watch: runit is running.
services_now() {
    local svc
    for svc in $ds_services; do
        if [ "$1" = up ]; then
            rm -f "/etc/service/$svc/down"
            sv up "$svc" >/dev/null
        else
            touch "/etc/service/$svc/down"
            sv down "$svc" >/dev/null
        fi
    done
}

apply() {
    local want=$1 was services
    was=$(current_state)
    rm -f "$connected"
    if [ "$mode" = boot ]; then services=services_boot; else services=services_now; fi
    case "$want" in
        on)
            # The connector waits for the Document Server (connect).
            if setup_database && configure_document_server && enable_nginx && disable_connector; then
                "$services" up
                [ "$mode" = watch ] && sv hup nginx >/dev/null 2>&1
                save_state on
                log "on ($(memory_gb) GB of memory)"
                return 0
            fi
            log "setting up Euro-Office failed; leaving it off"
            want=failed
            ;;
    esac
    "$services" down
    disable_nginx
    [ "$mode" = watch ] && sv hup nginx >/dev/null 2>&1
    # A failed setup can leave the connector enabled; when EURO_OFFICE is
    # unset, only a connector this script enabled is touched.
    if [ "$was" = on ] || [ "${EURO_OFFICE:-0}" = 1 ]; then
        disable_connector
    fi
    if [ "$want" = memory ] && [ "$was" != memory ]; then
        notify_memory
    fi
    save_state "$want"
    case "$want" in
        memory)
            if [ "$(memory_gb)" = unknown ]; then log "off: the memory limit cannot be read"
            else log "off: $(memory_gb) GB of memory, Euro-Office needs at least 8 GB"; fi
            ;;
        failed) ;;
        *) log "off" ;;
    esac
}

install -d -m 0700 "$state_dir"

case "$mode" in
    boot)
        if [ "${EURO_OFFICE:-0}" = 1 ]; then
            rm -f /etc/service/eo-watch/down
        else
            touch /etc/service/eo-watch/down
        fi
        apply "$(desired_state)"
        ;;
    watch)
        want=$(desired_state)
        [ "$want" = "$(current_state)" ] || apply "$want"
        if [ "$(current_state)" = on ] && [ ! -e "$connected" ]; then
            connect
        fi
        ;;
    *)
        echo "usage: $0 boot|watch" >&2
        exit 2
        ;;
esac
exit 0
