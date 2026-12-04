#!/usr/bin/env bash
# Tags the release candidate's gated image as the release, without a rebuild:
# the registry gets a second tag for the same digest, so what staging tested
# is exactly what customers install.
#
# Usage: promote.sh <candidate ref> <release ref> <sha256:digest>
#   for example promote.sh repo.cylo.net/nextcloud:35.0.0-8-rc2 \
#       repo.cylo.net/nextcloud:35.0.0-8 sha256:<digest the gate passed>
#
# Refuses unless the release tag is absent (registry-absent.sh) and the
# candidate tag still points at the digest given. Checks the release tag's
# digest afterwards.
set -euo pipefail

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[ "$#" -eq 3 ] || fail "usage: $0 <candidate ref> <release ref> <sha256:digest>"
candidate_ref=$1
release_ref=$2
digest=$3
case "$digest" in sha256:[0-9a-f]*) ;; *) fail "invalid digest: $digest" ;; esac
[ "${#digest}" -eq 71 ] || fail "invalid digest: $digest"
repository=${release_ref%:*}
[ "${candidate_ref%:*}" = "$repository" ] || fail "$candidate_ref and $release_ref are not the same repository"

manifest_digest() {
    docker buildx imagetools inspect --format '{{json .Manifest}}' "$1" | jq -r .digest
}

"$(dirname "$0")/registry-absent.sh" "$release_ref"
[ "$(manifest_digest "$candidate_ref")" = "$digest" ] \
    || fail "$candidate_ref does not point at $digest"
docker buildx imagetools create -t "$release_ref" "$repository@$digest"
[ "$(manifest_digest "$release_ref")" = "$digest" ] \
    || fail "$release_ref was created but does not point at $digest"
echo "PROMOTED: $release_ref = $repository@$digest"
