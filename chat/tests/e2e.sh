#!/usr/bin/env bash
# End-to-end test of the chat, as the workflow "Chat e2e" runs it. Sets up the OpenCloud of a user,
# installs the chat from this checkout with chat/install.sh as a user would, with a new Matrix
# server, and lets two users write to each other in a browser (chat.cjs).
#
#   e2e.sh new-install   # the user runs opencloud-compose of opencloud-eu, without the chat
#   e2e.sh update        # the user runs the published branch chat-integration with the chat, and
#                        # has a chat that must still be readable after the update
#
# Needs Docker, git, curl, Node with Playwright (PLAYWRIGHT_MODULE), and the names cloud and chat
# .opencloud.test pointing to 127.0.0.1. Works in E2E_WORK. To run it where the defaults do not fit,
# E2E_ENV adds lines to the .env of the OpenCloud (other ports, another log driver) and OC_URL is
# the address of that OpenCloud.
set -euo pipefail

FROM=${1:-}
case "$FROM" in
  new-install | update) ;;
  *) echo "usage: e2e.sh new-install|update" >&2; exit 2 ;;
esac
CANDIDATE=$(cd "$(dirname "$0")/../.." && pwd)
WORK=${E2E_WORK:-$PWD/e2e}
PUBLISHED=${E2E_PUBLISHED:-https://github.com/zerox80/opencloud-compose}
export OC_URL=${OC_URL:-https://cloud.opencloud.test} SHOTS="$WORK/shots"
# in every message, to find them on the Matrix server
MARK="e2e-$(date +%s)-$$"

log() { printf '\n=== %s\n' "$*"; }
# shellcheck disable=SC2329 # called by the EXIT trap
logs() { (cd "$WORK/user" && docker compose logs --no-color >"$WORK/compose.log" 2>&1) || true; }
trap logs EXIT
browser() { node "$CANDIDATE/chat/tests/chat.cjs"; }
sql() { docker compose exec -T chat-postgres psql -U synapse -d synapse -Atc "$1" </dev/null; }

# what an earlier run left behind, also the volume of an old database that no file names anymore
if [ -f "$WORK/user/docker-compose.yml" ]; then
  (cd "$WORK/user" && docker compose down -v --remove-orphans >/dev/null 2>&1) || true
fi
docker volume ls -q --filter label=com.docker.compose.project=chat-e2e | xargs -r docker volume rm >/dev/null 2>&1 || true
rm -rf "$WORK" && mkdir -p "$WORK" && cd "$WORK"

# The installer gets this commit the way users get a new version: as the branch chat-integration
# of a repository.
git init -q --bare candidate.git
git -C "$CANDIDATE" push -q "$WORK/candidate.git" HEAD:refs/heads/chat-integration

if [ "$FROM" = update ]; then
  git clone -q --branch chat-integration "$PUBLISHED" user
else
  git clone -q https://github.com/opencloud-eu/opencloud-compose user
fi
cd user
cat >.env <<EOF
COMPOSE_PROJECT_NAME=chat-e2e
COMPOSE_FILE=docker-compose.yml:traefik/opencloud.yml
INSECURE=true
TRAEFIK_SERVICES_TLS_CONFIG="tls=true"
OC_DOMAIN=cloud.opencloud.test
INITIAL_ADMIN_PASSWORD=admin
DEMO_USERS=true
${E2E_ENV:-}
EOF

log "Start OpenCloud ($(git log --oneline -1))"
docker compose up -d --quiet-pull
for _ in $(seq 1 60); do curl -fsSk -o /dev/null "$OC_URL/status.php" && break; sleep 5; done
curl -fsSk -o /dev/null "$OC_URL/status.php"

if [ "$FROM" = update ]; then
  log "Install the published chat"
  CHAT_REPO="$PUBLISHED" CHAT_YES=1 bash chat/install.sh
  log "Browser test: a chat before the update"
  MESSAGE="Before the update $MARK" browser
fi

log "Install the chat from $(git -C "$CANDIDATE" log --oneline -1) with chat/install.sh"
CHAT_REPO="$WORK/candidate.git" CHAT_YES=1 bash "$CANDIDATE/chat/install.sh"

log "Browser test: two users write to each other"
if [ "$FROM" = update ]; then
  EARLIER="Before the update $MARK" MESSAGE="After the update $MARK" browser
else
  MESSAGE="Hello Mary $MARK" browser
fi

log "Check that the Matrix server has the messages, and only encrypted"
encrypted=$(sql "select count(*) from events where type = 'm.room.encrypted'")
readable=$(sql "select count(*) from event_json where json like '%$MARK%'")
echo "PostgreSQL $(sql 'show server_version'), encrypted messages: $encrypted, readable by the server: $readable"
[ "$encrypted" -ge 2 ] && [ "$readable" = 0 ]
