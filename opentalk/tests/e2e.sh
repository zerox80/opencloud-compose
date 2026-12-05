#!/usr/bin/env bash
# End-to-end test of OpenTalk, as .github/workflows/opentalk-e2e.yml runs it. Sets up the OpenCloud
# of a user, with a file in it, installs OpenTalk from this checkout with opentalk/install.sh as a
# user would, checks that the file is still there and runs the browser tests.
#
#   e2e.sh new-install   # the user runs opencloud-compose of opencloud-eu
#   e2e.sh update        # the user runs the published branch opentalk-integration, with OpenTalk
#
# Needs Docker, git, curl, openssl, python3, Node with Playwright (PLAYWRIGHT_MODULE), and the names
# cloud, talk, talk-controller and livekit .opencloud.test pointing to 127.0.0.1. Works in E2E_WORK.
set -euo pipefail

FROM=${1:?usage: e2e.sh new-install|update}
CANDIDATE=$(cd "$(dirname "$0")/../.." && pwd)
WORK=${E2E_WORK:-$PWD/e2e}
PUBLISHED=${E2E_PUBLISHED:-https://github.com/zerox80/opencloud-compose}
export OC_URL=https://cloud.opencloud.test ADMIN_PASSWORD=admin SHOTS="$WORK/shots"

log() { printf '\n=== %s\n' "$*"; }
token() {
  sh "$CANDIDATE/opentalk/tests/login.sh" "$OC_URL" admin "$ADMIN_PASSWORD" 2>/dev/null |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["access_token"])'
}
dav() { curl -fsSk -H "Authorization: Bearer $(token)" "$@"; }
# shellcheck disable=SC2329 # called by the EXIT trap
logs() { (cd "$WORK/user" && docker compose logs --no-color >"$WORK/compose.log" 2>&1) || true; }
trap logs EXIT

# the installer fetches this commit as a branch
git -C "$CANDIDATE" branch -f e2e-candidate HEAD

rm -rf "$WORK" && mkdir -p "$WORK" && cd "$WORK"
case "$FROM" in
  new-install) git clone -q https://github.com/opencloud-eu/opencloud-compose user ;;
  update) git clone -q --branch opentalk-integration "$PUBLISHED" user ;;
  *) echo "usage: e2e.sh new-install|update" >&2; exit 2 ;;
esac
cd user
cat >.env <<EOF
COMPOSE_PROJECT_NAME=e2e
COMPOSE_FILE=docker-compose.yml:traefik/opencloud.yml
INSECURE=true
TRAEFIK_SERVICES_TLS_CONFIG="tls=true"
OC_DOMAIN=cloud.opencloud.test
INITIAL_ADMIN_PASSWORD=$ADMIN_PASSWORD
DEMO_USERS=true
EOF
sh "$CANDIDATE/opentalk/dev-certs.sh" >/dev/null

log "Start OpenCloud ($(git log --oneline -1))"
docker compose up -d --quiet-pull
for _ in $(seq 1 60); do curl -fsSk -o /dev/null "$OC_URL/status.php" && break; sleep 5; done
curl -fsSk -o /dev/null "$OC_URL/status.php"

if [ "$FROM" = update ]; then
  log "Install the published OpenTalk"
  OPENTALK_YES=1 OPENTALK_COMPOSE_EXTRA=opentalk/dev-ca.yml bash opentalk/install.sh
fi

log "Add a file that must survive"
dav -X MKCOL "$OC_URL/remote.php/webdav/Project%20Alpha"
printf 'kept by the update\n' >"$WORK/keep-me.txt"
dav -T "$WORK/keep-me.txt" "$OC_URL/remote.php/webdav/Project%20Alpha/keep-me.txt"

log "Install OpenTalk from $(git -C "$CANDIDATE" log --oneline -1) with opentalk/install.sh"
OPENTALK_REPO="$CANDIDATE" OPENTALK_BRANCH=e2e-candidate OPENTALK_YES=1 \
  OPENTALK_COMPOSE_EXTRA=opentalk/dev-ca.yml bash "$CANDIDATE/opentalk/install.sh"

log "Check the file"
[ "$(dav "$OC_URL/remote.php/webdav/Project%20Alpha/keep-me.txt")" = "kept by the update" ]
echo "the file is still there"

failed=0
for test in meetings invite; do
  log "Browser test: $test"
  node "$CANDIDATE/opentalk/tests/$test.cjs" || failed=1
done
exit "$failed"
