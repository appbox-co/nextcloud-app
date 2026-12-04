#!/usr/bin/env bash
# Release gate for repo.cylo.net/nextcloud:35.0.0-9: the released 35.0.0-8
# image with /app-sources/eurooffice.sh changed so that the Nextcloud Office
# connector is enabled only once the Document Server answers.
#
# Usage: ./release-gate.sh repo.cylo.net/nextcloud:35.0.0-9       (release)
#        ./release-gate.sh repo.cylo.net/nextcloud:35.0.0-9-rc2   (release candidate)
#        ./release-gate.sh local/nextcloud-trial:35.0.0-9         (trial)
#
# Every mode runs every test and requires the tag it would push to be absent
# from the registry (the trial checks the release tag). Trial images are
# never pushed. The release candidate is pushed for the staging test; once it
# passes, stage-build.sh promote tags the same digest as 35.0.0-9, which is
# what the catalogue pins.
#
# Against the 35.0.0-8 base it checks:
#   - the 35.0.0-8 layers plus this Dockerfile's one, and identical runtime
#     configuration;
#   - identical packages;
#   - file manifests of the compared paths change exactly as
#     release/file-changes.txt says (eurooffice.sh only), and the image's
#     eurooffice.sh is this directory's.
# Nothing else changed, so the 35.0.0-8 gate's admin setup, password and
# MySQL update tests are not repeated. release/eurooffice-scenarios.sh runs
# Euro-Office on with 8 GB (and after a restart), on with 4 GB (off,
# notification, live boost on, live drop off), off, and a 35.0.0-8
# installation with Euro-Office on updated to this image. Whenever it waits
# for the editor it also runs the connector's background check as cron would,
# and the editor must be available within 5 minutes.
set -euo pipefail

release_ref=repo.cylo.net/nextcloud:35.0.0-9
rc_ref=repo.cylo.net/nextcloud:35.0.0-9-rc2
trial_ref=local/nextcloud-trial:35.0.0-9
# 35.0.0-8, the image this overlay is built on and the current default.
base_ref=repo.cylo.net/nextcloud@sha256:b387f9fe6f0ade48c6533a33d6dd0a4e2f67349d09748ed7a519b3e66cd8442b
added_layers=1
compared_paths="/etc/my_init.d /app-sources /etc/nginx /etc/service/ /etc/runit /etc/container_environment /etc/cron.d /etc/cron.hourly /etc/cron.daily /etc/cron.weekly /etc/cron.monthly /etc/ssh/sshd_config /scripts /sources /sbin/my_init /etc/apt /usr/share/keyrings /etc/nextcloud-redis.conf /etc/redis /etc/php /usr/bin/php8.4 /usr/sbin/php-fpm8.4 /etc/nextcloud-office"
gate_dir=$(cd "$(dirname "$0")" && pwd)

usage() {
    echo "Usage: $0 $release_ref  (or $rc_ref for the release candidate, $trial_ref for a trial build)" >&2
    exit 2
}

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[ "$#" -eq 1 ] || usage
case "$1" in
    "$release_ref") mode=release; push_ref=$release_ref ;;
    "$rc_ref") mode=rc; push_ref=$rc_ref ;;
    "$trial_ref") mode=trial; push_ref=$release_ref ;;
    *) usage ;;
esac
image_ref=$1

work=$(mktemp -d)
eurooffice_test=$gate_dir/release/eurooffice-scenarios.sh
cleanup() {
    rm -rf "$work"
}
trap cleanup EXIT

in_image() {
    local ref=$1
    shift
    docker run --rm --network none -v "$gate_dir/release:/release:ro" --entrypoint sh "$ref" "$@"
}

echo "== Image and base ($mode)"
docker image inspect "$base_ref" >/dev/null 2>&1 || docker pull -q "$base_ref" >/dev/null
platform=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image_ref")
[ "$platform" = linux/amd64 ] || fail "wrong image platform: $platform"

config_filter='{Env, Cmd, Entrypoint, User, WorkingDir, ExposedPorts, Volumes, StopSignal, Shell, Healthcheck, Labels}'
diff -u <(docker image inspect --format '{{json .Config}}' "$base_ref" | jq -S "$config_filter") \
    <(docker image inspect --format '{{json .Config}}' "$image_ref" | jq -S "$config_filter") \
    || fail "runtime configuration differs from 35.0.0-8"

docker image inspect --format '{{json .RootFS.Layers}}' "$base_ref" | jq -r '.[]' > "$work/base-layers"
docker image inspect --format '{{json .RootFS.Layers}}' "$image_ref" | jq -r '.[]' > "$work/image-layers"
[ "$(wc -l < "$work/image-layers")" -eq "$(( $(wc -l < "$work/base-layers") + added_layers ))" ] \
    || fail "expected $added_layers layer on top of 35.0.0-8"
head -n "$(wc -l < "$work/base-layers")" "$work/image-layers" | cmp -s - "$work/base-layers" \
    || fail "image is not built on the 35.0.0-8 layers"
echo "$added_layers layer on top of $base_ref, same runtime configuration"

echo "== Packages"
dpkg_list='dpkg-query -W -f="\${db:Status-Abbrev}|\${binary:Package}|\${Version}\n"'
diff -u <(in_image "$base_ref" -c "$dpkg_list" | sort) <(in_image "$image_ref" -c "$dpkg_list" | sort) \
    || fail "packages differ from 35.0.0-8"
echo "packages identical to 35.0.0-8"

echo "== Files against 35.0.0-8"
# shellcheck disable=SC2086
in_image "$base_ref" /release/file-manifest.sh $compared_paths > "$work/base-files"
# shellcheck disable=SC2086
in_image "$image_ref" /release/file-manifest.sh $compared_paths > "$work/image-files"
diff "$work/base-files" "$work/image-files" | grep '^[<>]' > "$work/file-changes" || true
diff -u "$gate_dir/release/file-changes.txt" "$work/file-changes" \
    || fail "file changes differ from release/file-changes.txt"
docker run --rm --network none --entrypoint cat "$image_ref" /app-sources/eurooffice.sh > "$work/eurooffice.sh"
cmp -s "$work/eurooffice.sh" "$gate_dir/eurooffice.sh" \
    || fail "/app-sources/eurooffice.sh in the image is not overlays/noble-35.0.0-9/eurooffice.sh"
docker run --rm --network none --entrypoint bash "$image_ref" -n /app-sources/eurooffice.sh \
    || fail "/app-sources/eurooffice.sh has a syntax error"
echo "only /app-sources/eurooffice.sh changed, and it is this overlay's"

echo "== Euro-Office scenarios"
# Each MySQL 8.4 server takes about 14,000 of the host's asynchronous I/O
# contexts (fs.aio-max-nr is 65536), so at most three scenarios run at a time.
failed=
run_batch() {
    local scenario status
    declare -A scenario_pid
    for scenario in "$@"; do
        if [ "$scenario" = update ]; then
            "$eurooffice_test" "$image_ref" update "$base_ref" > "$work/scenario-$scenario.log" 2>&1 &
        else
            "$eurooffice_test" "$image_ref" "$scenario" > "$work/scenario-$scenario.log" 2>&1 &
        fi
        scenario_pid[$scenario]=$!
    done
    for scenario in "$@"; do
        status=0
        wait "${scenario_pid[$scenario]}" || status=$?
        echo "--- eurooffice-$scenario (exit $status)"
        tail -n 60 "$work/scenario-$scenario.log"
        [ "$status" -eq 0 ] || failed="$failed eurooffice-$scenario"
    done
}
run_batch on memory off
run_batch update
[ -z "$failed" ] || fail "tests failed:$failed"
echo "Euro-Office scenarios passed: on, memory, off, update"

echo "== Registry tag must not exist"
"$gate_dir/release/registry-absent.sh" "$push_ref" \
    || fail "registry precondition for $push_ref not met"

summary="only eurooffice.sh changed against 35.0.0-8; editor available within 5 minutes with the connector's background check running: on, after a restart, after a live boost, after an update from 35.0.0-8; under-memory, live drop and off as before"
if [ "$mode" = rc ]; then
    echo "PASS (release candidate): $rc_ref, for the staging test only ($summary; tag absent)"
elif [ "$mode" = trial ]; then
    echo "TRIAL PASSED: $image_ref ($summary; $release_ref absent)"
else
    echo "PASS: $release_ref ($summary; tag absent)"
fi
