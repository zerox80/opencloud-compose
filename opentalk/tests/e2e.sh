#!/usr/bin/env bash
# End-to-end test of OpenTalk, as .github/workflows/opentalk-e2e.yml runs it. Sets up the OpenCloud
# of a user, with a file in it, installs OpenTalk from this checkout with opentalk/install.sh as a
# user would, checks that the file is still there and runs the browser tests.
#
#   e2e.sh new-install   # the user runs opencloud-compose of opencloud-eu
#   e2e.sh update        # the user runs the published branch opentalk-integration, with OpenTalk
#   e2e.sh nginx         # the user runs opencloud-compose of opencloud-eu behind Nginx on the host;
#                        # also removes OpenTalk again
#
# Needs Docker, git, curl, openssl, python3, Node with Playwright (PLAYWRIGHT_MODULE), and the names
# cloud, talk, talk-controller and livekit .opencloud.test pointing to 127.0.0.1. Works in E2E_WORK.
# nginx needs Nginx (Debian layout, sites-enabled) and sudo, and changes the Nginx config.
set -euo pipefail

FROM=${1:?usage: e2e.sh new-install|update|nginx}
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
  new-install | nginx) git clone -q https://github.com/opencloud-eu/opencloud-compose user ;;
  update) git clone -q --branch opentalk-integration "$PUBLISHED" user ;;
  *) echo "usage: e2e.sh new-install|update|nginx" >&2; exit 2 ;;
esac
cd user
proxy=traefik/opencloud.yml
[ "$FROM" != nginx ] || proxy=external-proxy/opencloud.yml:host-nginx.yml
cat >.env <<EOF
COMPOSE_PROJECT_NAME=e2e
COMPOSE_FILE=docker-compose.yml:$proxy
INSECURE=true
TRAEFIK_SERVICES_TLS_CONFIG="tls=true"
OC_DOMAIN=cloud.opencloud.test
INITIAL_ADMIN_PASSWORD=$ADMIN_PASSWORD
DEMO_USERS=true
EOF
sh "$CANDIDATE/opentalk/dev-certs.sh" >/dev/null

if [ "$FROM" = nginx ]; then
  log "Put OpenCloud behind Nginx on the host"
  # OpenCloud reaches its own public name through Nginx, like through public DNS on a server
  printf 'services:\n  opencloud:\n    extra_hosts:\n      - "cloud.opencloud.test:host-gateway"\n' >host-nginx.yml
  sudo tee /etc/nginx/sites-available/opencloud >/dev/null <<EOF
server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name cloud.opencloud.test;
    ssl_certificate $PWD/certs/opencloud.test.crt;
    ssl_certificate_key $PWD/certs/opencloud.test.key;
    client_max_body_size 0;
    location / {
        proxy_pass http://127.0.0.1:9200;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_http_version 1.1;
        proxy_buffering off;
    }
}
EOF
  sudo ln -sfn /etc/nginx/sites-available/opencloud /etc/nginx/sites-enabled/opencloud
  sudo nginx -t
  # the runner installs Nginx without starting it
  sudo systemctl restart nginx
fi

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
install=(env OPENTALK_REPO="$CANDIDATE" OPENTALK_BRANCH=e2e-candidate OPENTALK_YES=1
  OPENTALK_COMPOSE_EXTRA=opentalk/dev-ca.yml)
if [ "$FROM" = nginx ]; then
  # as root, like users do for Nginx; the certificate of the test domains instead of Let's Encrypt
  install=(sudo "${install[@]}" OPENTALK_NGINX_CERT="$PWD/certs/opencloud.test.crt"
    OPENTALK_NGINX_KEY="$PWD/certs/opencloud.test.key"
    # root fetches the candidate from a checkout of another user
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="$CANDIDATE")
fi
"${install[@]}" bash "$CANDIDATE/opentalk/install.sh"

log "Check the file"
[ "$(dav "$OC_URL/remote.php/webdav/Project%20Alpha/keep-me.txt")" = "kept by the update" ]
echo "the file is still there"

log "Check that the OpenTalk API allows OpenCloud Web (CORS)"
cors() {
  curl -sSk -o /dev/null -D - -X OPTIONS -H "Origin: $OC_URL" -H "Access-Control-Request-Method: GET" \
    -H "Access-Control-Request-Headers: authorization" https://talk-controller.opencloud.test/v1/users/me
}
# the controller may still be starting
for _ in $(seq 1 30); do grep -qi "^access-control-allow-origin: $OC_URL" < <(cors) && break; sleep 2; done
cors | grep -i "^access-control-allow-origin: $OC_URL"

failed=0
for test in meetings invite; do
  log "Browser test: $test"
  node "$CANDIDATE/opentalk/tests/$test.cjs" || failed=1
done

if [ "$FROM" = nginx ]; then
  log "Remove OpenTalk"
  sudo bash "$CANDIDATE/opentalk/install.sh" --remove
  [ ! -e /etc/nginx/sites-enabled/opentalk.conf ] && [ ! -e /etc/nginx/sites-available/opentalk.conf ]
  # OpenCloud restarts without OpenTalk
  for _ in $(seq 1 60); do curl -fsSk "$OC_URL/status.php" >/dev/null && token >/dev/null && break; sleep 2; done
  [ "$(dav "$OC_URL/remote.php/webdav/Project%20Alpha/keep-me.txt")" = "kept by the update" ]
  [ -z "$(docker ps -aq --filter label=com.docker.compose.project=e2e --filter label=com.docker.compose.service=opentalk-controller)" ]
  echo "OpenTalk and its Nginx config are gone, OpenCloud and the file are there"
fi
exit "$failed"
