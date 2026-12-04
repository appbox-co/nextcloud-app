#!/usr/bin/env bash
# Euro-Office scenarios for the Nextcloud 35.0.0-9 gate. Each runs a fresh
# install in a disposable container with memory set the way Appbox sets it
# (Memory x 10^9 bytes).
#
# "Editor available" means what Nextcloud checks before it offers the editor:
# the connector is enabled and its saved check result is a pass. Whenever the
# gate waits for that, it also runs the connector's background check
# (EditorsCheck) every few seconds the way cron would, honouring its
# 5-minute interval. 35.0.0-8 enabled the connector before the Document
# Server answered, so that check could save an error and hide the editor
# for 5 minutes or more; the editor must be available within 5 minutes.
#
# Usage: eurooffice-scenarios.sh <image> on|memory|off|update [<35.0.0-8 image>]
#   on      EURO_OFFICE=1 with 8 GB: the editor is available; the Document
#           Server answers under /eurooffice/ (WebSocket included) and the
#           connector's own check passes (a conversion that fetches a file
#           from Nextcloud); /internal and /info are refused from outside and
#           DocService answers 127.0.0.1 only; the same after a restart; no
#           secret in the log.
#   memory  EURO_OFFICE=1 with 4 GB: Nextcloud works, the Document Server does
#           not run, the connector is not enabled and the admin has one
#           notification, still one after a restart. Then a live boost to
#           8 GB (docker update, as Appbox does it) makes the editor
#           available within 5 minutes, and a live drop back to 4 GB turns
#           Euro-Office off again and notifies the admin once more.
#   off     EURO_OFFICE unset with 4 GB: nothing of Euro-Office runs, the
#           connector is not installed and /eurooffice/ is not served.
#   update  A 35.0.0-8 installation with Euro-Office on and its editor
#           available, recreated from this image on the same volumes: the
#           editor is available again within 5 minutes.
set -euo pipefail

[ "$#" -ge 2 ] || { echo "usage: $0 <image> on|memory|off|update [<35.0.0-8 image>]" >&2; exit 2; }
image=$1
scenario=$2
case "$scenario" in
    on|memory|off) [ "$#" -eq 2 ] || { echo "usage: $0 <image> $scenario" >&2; exit 2; } ;;
    update) [ "$#" -eq 3 ] || { echo "usage: $0 <image> update <35.0.0-8 image>" >&2; exit 2; }; old_image=$3 ;;
    *) echo "unknown scenario $scenario" >&2; exit 2 ;;
esac

name="nc-eurooffice-gate-$scenario-$$"
readonly mem_ok=8000000000 mem_low=4000000000

volumes="config logs mysql public_html storage"
cleanup() {
    docker rm -f "$name" >/dev/null 2>&1 || true
    local v
    if [ "$scenario" = update ]; then
        for v in $volumes; do docker volume rm "$name-$v" >/dev/null 2>&1 || true; done
    fi
}
trap cleanup EXIT

fail() {
    echo "FAIL ($scenario): $*" >&2
    echo "----- last output of $name" >&2
    docker logs --tail 80 "$name" 2>&1 | sed 's/^/    /' >&2 || true
    docker exec "$name" sh -c 'tail -n 20 /var/log/nextcloud-office/documentserver/docservice/out.log' 2>/dev/null | sed 's/^/    docservice: /' >&2 || true
    exit 1
}

new_cert() {
    docker exec "$name" openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout /ssl/key.pem -out /ssl/cert.pem -subj "/CN=$name" -days 1 >/dev/null 2>&1
}

start() {
    local mem=$1
    shift
    docker run -d --name "$name" --hostname "$name" \
        --memory "$mem" --memory-swap "$mem" --tmpfs /ssl \
        -e "HOSTNAME=$name" -e APP_APEX_CALLBACK=false "$@" \
        "$image" >/dev/null
    new_cert
}

# Empty volumes where Appbox mounts the app's directories, owned like
# Appbox's (uid 1000), for the update scenario.
volume_args=()
make_volumes() {
    local v
    declare -A target=([config]=/home/appbox/config [logs]=/home/appbox/logs [mysql]=/home/appbox/mysql
        [public_html]=/home/appbox/public_html [storage]=/storage)
    for v in $volumes; do
        docker volume create "$name-$v" >/dev/null
        docker run --rm --network none -v "$name-$v:/v" --entrypoint chown "$image" 1000:1000 /v
        volume_args+=(--mount "type=volume,source=$name-$v,target=${target[$v]},volume-nocopy")
    done
}

# Waits for the installer, then for runit to run the services. After a
# restart /etc/app_installer_completed is still there from the last start, so
# only runit shows that this start's installer (and eurooffice.sh boot) ran.
wait_install() {
    local _
    for _ in $(seq 1 360); do
        [ "$(docker inspect --format '{{.State.Running}}' "$name")" = true ] || fail "container exited"
        if docker exec "$name" test -f /etc/app_installer_completed \
            && docker exec "$name" sv status nginx 2>/dev/null | grep -q '^run:'; then
            return 0
        fi
        sleep 5
    done
    fail "installer did not finish within 30 minutes"
}

occ() {
    docker exec "$name" su -s /bin/sh appbox -c 'cd /home/appbox/public_html && exec php occ --no-interaction "$@"' -- occ "$@"
}

nextcloud_healthy() {
    local attempt
    for attempt in $(seq 1 60); do
        if docker exec "$name" curl -fsS --max-time 10 http://localhost/status.php 2>/dev/null | grep -q '"installed":true'; then
            return 0
        fi
        sleep 5
    done
    fail "Nextcloud is not healthy"
}

eo_state() {
    docker exec "$name" cat /home/appbox/config/eurooffice/state 2>/dev/null || echo none
}

connector_enabled() {
    occ app:list --enabled --output=json | grep -q '"eurooffice"'
}

# What Nextcloud checks before it offers the editor (settingsAreSuccessful).
editor_available() {
    connector_enabled && [ -z "$(occ config:app:get eurooffice settings_error 2>/dev/null || true)" ]
}

# The id of the connector's background check (EditorsCheck), registered
# once the connector is first enabled; empty before that.
editors_check_id() {
    occ background-job:list --class 'OCA\Eurooffice\Cron\EditorsCheck' --output=json 2>/dev/null \
        | jq -r '.[0].id // empty' 2>/dev/null || true
}

# Waits up to 5 minutes for the editor. Meanwhile it runs the background check
# every 10 seconds as cron would, only when its 5-minute interval has passed;
# 35.0.0-8 failed here because that check ran while the Document Server was
# starting. Once the editor is available, one forced run of the check, now
# against the running Document Server, must leave it available.
wait_editor() {
    local start=$SECONDS id found=no
    while [ $((SECONDS - start)) -lt 300 ]; do
        id=$(editors_check_id)
        if [ -n "$id" ]; then
            found=yes
            occ background-job:execute "$id" >/dev/null 2>&1 || true
        fi
        if editor_available; then
            id=$(editors_check_id)
            [ -n "$id" ] || fail "the connector's background check is not registered"
            occ background-job:execute --force-execute "$id" >/dev/null 2>&1 \
                || fail "the connector's background check did not run"
            editor_available || fail "the connector's background check took the editor away again"
            echo "$scenario: editor available after $((SECONDS - start)) s"
            return 0
        fi
        sleep 10
    done
    fail "the editor is not available within 5 minutes (background check registered: $found, connector enabled: $(connector_enabled && echo yes || echo no), settings_error: '$(occ config:app:get eurooffice settings_error 2>/dev/null || true)')"
}

ds_running() {
    docker exec "$name" pgrep -f '^/var/www/nextcloud-office/documentserver/server/(DocService/docservice|FileConverter/converter)' >/dev/null 2>&1
}

eurooffice_status() {
    docker exec "$name" curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://localhost/eurooffice/healthcheck
}

notifications() {
    docker exec "$name" bash -c 'MYSQL_PWD=$MYSQL_ROOT_PASSWORD mysql -uroot -N -B --socket=/run/mysqld/mysqld.sock nextcloud \
        -e "SELECT COUNT(*) FROM nc_notifications WHERE user = \"admin\" AND subject_parameters LIKE \"%Euro-Office is turned off%\""'
}

# Waits until eurooffice.sh has reached the state (eo-watch runs every minute).
wait_state() {
    local want=$1 _
    for _ in $(seq 1 36); do
        [ "$(eo_state)" = "$want" ] && return 0
        sleep 5
    done
    fail "Euro-Office state is $(eo_state), expected $want within three minutes"
}

check_on() {
    local _ body
    [ "$(eo_state)" = on ] || fail "state is $(eo_state), expected on"
    for _ in $(seq 1 60); do
        body=$(docker exec "$name" curl -s --max-time 10 http://localhost/eurooffice/healthcheck || true)
        [ "$body" = true ] && break
        sleep 5
    done
    [ "$body" = true ] || fail "/eurooffice/healthcheck answered '$body'"
    occ eurooffice:documentserver --check > /tmp/eurooffice-check.$$ 2>&1 \
        || { cat /tmp/eurooffice-check.$$ >&2; rm -f /tmp/eurooffice-check.$$; fail "occ eurooffice:documentserver --check failed"; }
    rm -f /tmp/eurooffice-check.$$
    docker exec "$name" /bin/bash -ec '
        ds=/var/www/nextcloud-office/documentserver/server
        [ "$(ps -o user= -p "$(pgrep -f "^$ds/DocService/docservice" | head -n 1)")" = ds ]
        [ "$(ps -o user= -p "$(pgrep -f "^$ds/FileConverter/converter" | head -n 1)")" = ds ]
        [ "$(ps -o user= -p "$(pgrep -f beam.smp | head -n 1)")" = rabbitmq ]
        # The converter master and two workers, whatever the host CPU count.
        [ "$(pgrep -fc "^$ds/FileConverter/converter")" -le 3 ]
        # RabbitMQ (AMQP, epmd, distribution) and the Document Server nginx
        # listen on loopback only. DocService itself (8000) cannot be bound to
        # an address and listens on all of the container network.
        for f in /proc/net/tcp /proc/net/tcp6; do
            tail -n +2 "$f" | while read -r _ local _ st _; do
                [ "$st" = 0A ] || continue
                port=$((16#${local##*:})); addr=${local%:*}
                case "$port" in 5672|4369|8095|25672) ;; *) continue ;; esac
                case "$addr" in 0100007F|00000000000000000000000001000000) ;; *) echo "port $port on $addr" >&2; exit 1 ;; esac
            done
        done
        [ "$(stat -c "%U:%G %a" /etc/nextcloud-office/documentserver/local.json)" = "ds:ds 640" ]
        # The Document Server serves /internal and /info to 127.0.0.1 only,
        # and everything proxied through /eurooffice/ comes from 127.0.0.1.
        code() { curl -s -o /dev/null -w "%{http_code}" --max-time 10 "$@"; }
        ver=$(curl -fsS http://localhost/eurooffice/web-apps/apps/api/documents/api.js \
            | grep -oE "[0-9]+\.[0-9]+\.[0-9]+-[0-9a-f]{32}" | head -n 1)
        [ -n "$ver" ]
        for path in info/info.json INFO/info.json internal/cluster/inactive "$ver/info/info.json" "$ver/internal/cluster/inactive"; do
            [ "$(code "http://localhost/eurooffice/$path")" = 404 ] || { echo "/eurooffice/$path is served" >&2; exit 1; }
        done
        [ "$(code -X PUT http://localhost/eurooffice/internal/cluster/inactive)" = 404 ]
        [ "$(code http://127.0.0.1:8095/info/info.json)" = 200 ]
        # A browser behind a proxy that sends X-Forwarded-For still gets in.
        [ "$(code -H "X-Forwarded-For: 203.0.113.9" http://localhost/eurooffice/healthcheck)" = 200 ]
        [ "$(code --http1.1 -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Sec-WebSocket-Version: 13" \
            -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" -H "X-Forwarded-For: 203.0.113.9" \
            "http://localhost/eurooffice/$ver/doc/gate/c/?EIO=4&transport=websocket")" = 101 ]
        [ "$(stat -c "%a" /home/appbox/config/eurooffice)" = 700 ]
        curl -fsS http://localhost/eurooffice/web-apps/apps/api/documents/api.js | grep -q DocsAPI
    ' || fail "process, listener or permission checks failed"
    # DocService listens on every address of the container but answers the
    # container itself only: another container gets 403.
    local ip status
    ip=$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$name")
    status=$(docker run --rm --entrypoint curl "$image" -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$ip:8000/healthcheck")
    [ "$status" = 403 ] || fail "DocService answered another container with HTTP $status"
    local secret log
    secret=$(docker exec "$name" cat /home/appbox/config/eurooffice/jwt_secret)
    log=$(docker logs "$name" 2>&1)
    if grep -qF -- "$secret" <<< "$log"; then fail "the JWT secret appears in the container log"; fi
}

check_off() {
    local want=$1 status
    [ "$(eo_state)" = "$want" ] || fail "state is $(eo_state), expected $want"
    ! ds_running || fail "the Document Server runs"
    ! docker exec "$name" pgrep -f beam.smp >/dev/null 2>&1 || fail "RabbitMQ runs"
    ! connector_enabled || fail "the eurooffice connector is enabled"
    status=$(eurooffice_status)
    [ "$status" = 404 ] || fail "/eurooffice/healthcheck answered HTTP $status, expected 404"
}

case "$scenario" in
    on)
        start "$mem_ok" -e EURO_OFFICE=1
        wait_install
        nextcloud_healthy
        wait_editor
        check_on
        echo "on: Document Server healthy under /eurooffice/, connector check passes"
        docker restart "$name" >/dev/null
        new_cert
        wait_install
        nextcloud_healthy
        wait_editor
        check_on
        [ "$(notifications)" = 0 ] || fail "the admin has a memory notification"
        echo "on: the same after a restart, no notification"
        ;;
    memory)
        start "$mem_low" -e EURO_OFFICE=1
        wait_install
        nextcloud_healthy
        check_off memory
        [ "$(notifications)" = 1 ] || fail "expected one memory notification, found $(notifications)"
        docker restart "$name" >/dev/null
        new_cert
        wait_install
        nextcloud_healthy
        check_off memory
        [ "$(notifications)" = 1 ] || fail "a restart repeated the notification ($(notifications))"
        echo "memory: Nextcloud works, Euro-Office off, one notification, not repeated on restart"
        docker update --memory "$mem_ok" --memory-swap "$mem_ok" "$name" >/dev/null
        wait_editor
        check_on
        echo "memory: a live boost to 8 GB turned Euro-Office on"
        docker update --memory "$mem_low" --memory-swap "$mem_low" "$name" >/dev/null
        wait_state memory
        sleep 5
        check_off memory
        nextcloud_healthy
        [ "$(notifications)" = 2 ] || fail "expected a second notification after the drop, found $(notifications)"
        echo "memory: a live drop to 4 GB turned it off again and notified the admin"
        ;;
    off)
        start "$mem_low"
        wait_install
        nextcloud_healthy
        [ "$(eo_state)" = off ] || fail "state is $(eo_state), expected off"
        check_off off
        ! docker exec "$name" test -e /home/appbox/public_html/apps/eurooffice || fail "the connector was installed"
        [ "$(notifications)" = 0 ] || fail "the admin has a memory notification"
        echo "off: nothing of Euro-Office runs or is installed"
        ;;
    update)
        make_volumes
        new_image=$image
        image=$old_image
        start "$mem_ok" -e EURO_OFFICE=1 -e INSTANCE_ID=0 -e PUID=1000 -e PGID=1000 "${volume_args[@]}"
        wait_install
        nextcloud_healthy
        wait_state on
        # The 35.0.0-8 baseline: once the Document Server answers, the
        # connector's own check passes and the editor is available.
        for _ in $(seq 1 60); do
            [ "$(eurooffice_status)" = 200 ] && break
            sleep 5
        done
        for _ in $(seq 1 12); do
            occ eurooffice:documentserver --check >/dev/null 2>&1 && break
            sleep 10
        done
        editor_available || fail "the 35.0.0-8 installation has no editor"
        echo "update: 35.0.0-8 installed with Euro-Office on and the editor available"
        docker rm -f "$name" >/dev/null
        image=$new_image
        start "$mem_ok" -e EURO_OFFICE=1 -e INSTANCE_ID=0 -e PUID=1000 -e PGID=1000 "${volume_args[@]}"
        wait_install
        nextcloud_healthy
        wait_editor
        check_on
        [ "$(notifications)" = 0 ] || fail "the admin has a memory notification"
        echo "update: recreated from the new image, the editor is available again"
        ;;
esac
