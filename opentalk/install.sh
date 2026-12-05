#!/usr/bin/env bash
# Adds OpenTalk video meetings to an OpenCloud that runs with opencloud-compose, and updates them.
# Run it in the opencloud-compose folder of your OpenCloud, the one with docker-compose.yml and .env:
#
#   curl -fsSL https://raw.githubusercontent.com/zerox80/opencloud-compose/opentalk-integration/opentalk/install.sh | bash
#
# Run the same command again to update OpenCloud and OpenTalk. To take OpenTalk out again:
#
#   bash opentalk/install.sh --remove
#
# It asks only what it cannot work out itself. With OPENTALK_YES=1, or without a terminal, it asks
# nothing and takes the defaults; the OpenCloud admin password then comes from
# OPENTALK_OPENCLOUD_ADMIN_PASSWORD or from INITIAL_ADMIN_PASSWORD in .env.
#
# For testing: OPENTALK_REPO and OPENTALK_BRANCH name another source (a URL or a local git
# repository), and OPENTALK_COMPOSE_EXTRA adds more compose files after the OpenTalk ones, separated
# by colons, e.g. opentalk/dev-ca.yml.
set -euo pipefail

REPO="${OPENTALK_REPO:-https://github.com/zerox80/opencloud-compose}"
BRANCH="${OPENTALK_BRANCH:-opentalk-integration}"
MARKER="## OpenTalk (opentalk/install.sh) ##"

if [ -t 2 ]; then bold=$'\033[1m' red=$'\033[31m' off=$'\033[0m'; else bold='' red='' off=''; fi
say() { printf '\n%s==> %s%s\n' "$bold" "$*" "$off" >&2; }
note() { printf '    %s\n' "$*" >&2; }
warn() { printf '%s!!  %s%s\n' "$red" "$*" "$off" >&2; }
die() { warn "$*"; exit 1; }

INTERACTIVE=
if [ -z "${OPENTALK_YES:-}" ] && (exec </dev/tty) 2>/dev/null; then INTERACTIVE=1; fi

# ask "question" default: prints the answer
ask() {
  local answer=''
  if [ -n "$INTERACTIVE" ]; then read -r -p "    $1 [$2] " answer </dev/tty || true; fi
  printf '%s' "${answer:-$2}"
}
# yes_no "question" Y|N: true for yes
yes_no() {
  local answer='' hint="(y/N)"
  [ "$2" = Y ] && hint="(Y/n)"
  if [ -n "$INTERACTIVE" ]; then read -r -p "    $1 $hint " answer </dev/tty || true; fi
  case "${answer:-$2}" in [yYjJ]*) return 0 ;; *) return 1 ;; esac
}
ask_secret() {
  local answer=''
  if [ -n "$INTERACTIVE" ]; then read -r -s -p "    $1 " answer </dev/tty || true; printf '\n' >&2; fi
  printf '%s' "$answer"
}

hex() {
  if command -v openssl >/dev/null 2>&1; then openssl rand -hex "$1"
  else head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; fi
}

# the value of KEY in .env, without quotes
env_get() {
  local line
  line=$(grep -E "^[[:space:]]*$1=" .env | tail -n 1) || true
  line=${line#*=}; line=${line%\"}; line=${line#\"}; line=${line%\'}; line=${line#\'}
  printf '%s' "$line"
}
# sets KEY=VALUE in .env: replaces the line that sets KEY, or adds one below the OpenTalk header
env_set() {
  if grep -qE "^[[:space:]]*$1=" .env; then
    awk -v k="$1" -v v="$2" '
      $0 ~ "^[[:space:]]*" k "=" { if (!done) print k "=" v; done = 1; next }
      { print }' .env >.env.opentalk-tmp
    cat .env.opentalk-tmp >.env && rm -f .env.opentalk-tmp
  else
    [ -z "$(tail -c 1 .env)" ] || echo >>.env
    grep -qxF "$MARKER" .env || printf '\n%s\n' "$MARKER" >>.env
    printf '%s=%s\n' "$1" "$2" >>.env
  fi
}
# sets KEY to VALUE unless .env sets it already
env_default() { [ -n "$(env_get "$1")" ] || env_set "$1" "$2"; }

compose() { "$ENGINE" compose "$@" </dev/null; }
g() { git -c safe.directory="$(pwd -P)" "$@"; }
volume_exists() { "$ENGINE" volume inspect "${PROJECT}_$1" >/dev/null 2>&1; }
ipv4_of() { getent ahostsv4 "$1" 2>/dev/null | awk 'NR == 1 { print $1 }' || true; }
has_file() { case ":$(env_get COMPOSE_FILE):" in *":$1:"*) return 0 ;; *) return 1 ;; esac; }

preflight() {
  [ -f docker-compose.yml ] && grep -q 'opencloud' docker-compose.yml && [ -f .env ] ||
    die "Run this in the opencloud-compose folder of your OpenCloud (the folder with docker-compose.yml and .env), e.g. after: cd /opt/opencloud-compose"
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then ENGINE=docker
  elif command -v podman >/dev/null 2>&1 && podman compose version >/dev/null 2>&1; then ENGINE=podman
  else die "Docker Compose is missing. OpenCloud runs with it: install it first."; fi
  "$ENGINE" info >/dev/null 2>&1 ||
    die "No access to $ENGINE. Run the command with sudo in front of bash: ... | sudo bash"
  command -v curl >/dev/null 2>&1 || die "curl is missing: install it first."

  [ -n "$(env_get COMPOSE_FILE)" ] ||
    die "COMPOSE_FILE is not set in .env. Set it to the files you start OpenCloud with (see README.md), then run this again."
  has_file traefik/opencloud.yml ||
    die "This sets OpenTalk up behind the Traefik of opencloud-compose (traefik/opencloud.yml), which your OpenCloud does not use. For other reverse proxies, see opentalk/README.md."
  ! has_file idm/external-idp.yml ||
    die "OpenTalk works with the built-in sign-in of OpenCloud and with Keycloak (idm/ldap-keycloak.yml), not with an external identity provider yet."
  if has_file idm/ldap-keycloak.yml; then IDP_FILE=opentalk/keycloak.yml; else IDP_FILE=opentalk/builtin-idp.yml; fi

  PROJECT=$(compose config 2>/dev/null | sed -n 's/^name: //p' | head -n 1) || true
  [ -n "$PROJECT" ] || die "docker compose config fails in this folder. Fix that first: OpenCloud would not start either."
}

get_files_git() {
  say "Getting OpenTalk ($REPO, $BRANCH)"
  if g remote get-url opentalk >/dev/null 2>&1; then g remote set-url opentalk "$REPO"
  else g remote add opentalk "$REPO"; fi
  [ "$(g rev-parse --is-shallow-repository)" != true ] || g fetch -q --unshallow || true
  g fetch -q opentalk "$BRANCH" || die "Cannot download $REPO."
  local target="opentalk/$BRANCH" stashed=
  if ! g diff --quiet HEAD --; then
    g stash push -q -m "your changes, saved by opentalk/install.sh" && stashed=1
  fi
  if g merge-base --is-ancestor HEAD "$target" 2>/dev/null; then
    g checkout -q -B "$BRANCH" "$target"
    g branch -q --set-upstream-to="$target" "$BRANCH"
  elif ! g -c user.name="opentalk/install.sh" -c user.email="install@opentalk.invalid" \
    merge -q --no-edit "$target" >/dev/null; then
    g merge --abort || true
    [ -z "$stashed" ] || g stash pop -q || true
    die "Your opencloud-compose has changes that clash with OpenTalk. Nothing was changed. See opentalk/README.md to add OpenTalk by hand."
  fi
  if [ -n "$stashed" ] && ! g stash pop -q 2>/dev/null; then
    g reset -q --hard HEAD
    warn "Your own changes to files of opencloud-compose clash with OpenTalk's. They are saved: g stash list"
  fi
}

get_files_archive() {
  say "Downloading OpenTalk ($REPO, $BRANCH)"
  local path tmp
  DOWNLOAD=$(mktemp -d)
  trap 'rm -rf "$DOWNLOAD"' EXIT
  tmp=$DOWNLOAD
  curl -fsSL "$REPO/archive/refs/heads/$BRANCH.tar.gz" | tar -xz -C "$tmp" --strip-components=1 ||
    die "Cannot download $REPO."
  for path in opentalk config/opentalk config/opencloud/apps/opentalk; do
    rm -rf "$path"; mkdir -p "$(dirname "$path")"; cp -R "$tmp/$path" "$path"
  done
  cp "$tmp/traefik/opentalk.yml" "$tmp/traefik/opentalk-meeting-notes.yml" traefik/
  if ! grep -q 'OPENTALK_DOMAIN' config/opencloud/csp.yaml; then
    awk '{ print }
      /^[[:space:]]*frame-src:/ && !done {
        print "    # OpenTalk meetings embedded in OpenCloud Web"
        print "    - '\''https://${OPENTALK_DOMAIN|talk.opencloud.test}${TRAEFIK_PORT_HTTPS}/'\''"
        done = 1
      }' config/opencloud/csp.yaml >config/opencloud/csp.yaml.opentalk-tmp
    cat config/opencloud/csp.yaml.opentalk-tmp >config/opencloud/csp.yaml
    rm -f config/opencloud/csp.yaml.opentalk-tmp
  fi
}

get_files() {
  if command -v git >/dev/null 2>&1 && [ "$(g rev-parse --show-toplevel 2>/dev/null)" = "$(pwd -P)" ]; then
    get_files_git
  else
    get_files_archive
  fi
}

configure() {
  local oc_domain base talk controller livekit ip files extra f
  oc_domain=$(env_get OC_DOMAIN); oc_domain=${oc_domain:-cloud.opencloud.test}
  base=$oc_domain
  case "$oc_domain" in *.*.*) base=${oc_domain#*.} ;; esac

  if [ -z "$(env_get OPENTALK_DOMAIN)" ]; then
    talk="talk.$base" controller="talk-controller.$base" livekit="livekit.$base"
    say "OpenTalk needs three more domain names for this server"
    note "$talk: the meetings"
    note "$controller: the meeting server"
    note "$livekit: audio and video"
    if ! yes_no "Use these?" Y; then
      talk=$(ask "Domain for the meetings:" "$talk")
      controller=$(ask "Domain for the meeting server:" "$controller")
      livekit=$(ask "Domain for audio and video:" "$livekit")
    fi
    env_set OPENTALK_DOMAIN "$talk"
    env_set OPENTALK_CONTROLLER_DOMAIN "$controller"
    env_set OPENTALK_LIVEKIT_DOMAIN "$livekit"
    # the Meetings app guesses talk.<domain of OpenCloud without its first label>
    if [ "$talk" != "talk.$base" ] && ! grep -q '^opentalk:' config/opencloud/apps.yaml; then
      printf 'opentalk:\n  config:\n    frontendUrl: https://%s\n' "$talk" >>config/opencloud/apps.yaml
    fi

    say "Shared meeting notes"
    note "Everybody in a meeting writes in one document, which can be saved as PDF to OpenCloud."
    note "Needs the domain pad.$base too, and a 1.6 GB download."
    if yes_no "Add them?" N; then env_set OPENTALK_PAD_DOMAIN "pad.$base"; fi
  fi

  # where the browsers send audio and video: the address of the OpenCloud domain
  if [ -z "$(env_get OPENTALK_LIVEKIT_NODE_IP)$(env_get OPENTALK_LIVEKIT_USE_EXTERNAL_IP)" ]; then
    ip=$(ipv4_of "$oc_domain")
    case "$oc_domain:$ip" in
      *.test:* | *.localhost:* | localhost:*) ;; # local testing: the default 127.0.0.1
      *:127.* | *:) env_set OPENTALK_LIVEKIT_USE_EXTERNAL_IP true ;; # LiveKit looks it up itself
      *) env_set OPENTALK_LIVEKIT_NODE_IP "$ip" ;;
    esac
  fi

  # Secrets. An OpenTalk that ran before without them keeps the defaults it was set up with: its
  # database and storage only take the first ones.
  if ! volume_exists opentalk-postgres-data; then
    env_default OPENTALK_OPENCLOUD_PASSWORD "Ot-$(hex 16)-x1A"
    env_default OPENTALK_DB_PASSWORD "$(hex 24)"
    env_default OPENTALK_SIGNALING_SALT "$(hex 32)"
    env_default OPENTALK_SERVICE_API_SECRET "$(hex 32)"
    env_default OPENTALK_LIVEKIT_API_SECRET "$(hex 32)"
    env_default OPENTALK_GARAGE_RPC_SECRET "$(hex 32)"
    env_default OPENTALK_S3_ACCESS_KEY "GK$(hex 12)"
    env_default OPENTALK_S3_SECRET_KEY "$(hex 32)"
    if [ "$IDP_FILE" = opentalk/keycloak.yml ]; then env_default OPENTALK_KEYCLOAK_CLIENT_SECRET "$(hex 32)"
    else env_default OPENTALK_OIDC_ADAPTER_SECRET "$(hex 32)"; fi
  fi

  files=(opentalk/opentalk.yml "$IDP_FILE" traefik/opentalk.yml)
  if [ -n "$(env_get OPENTALK_PAD_DOMAIN)" ]; then
    env_default OPENTALK_PAD_API_KEY "$(hex 32)"
    files+=(opentalk/meeting-notes.yml traefik/opentalk-meeting-notes.yml)
  fi
  IFS=: read -r -a extra <<<"${OPENTALK_COMPOSE_EXTRA:-}"
  for f in "${files[@]}" "${extra[@]}"; do
    [ -z "$f" ] || has_file "$f" || env_set COMPOSE_FILE "$(env_get COMPOSE_FILE):$f"
  done

  OC_DOMAIN_IP=$(ipv4_of "$oc_domain")
}

check_dns() {
  local domain ip missing=()
  for domain in "$(env_get OPENTALK_DOMAIN)" "$(env_get OPENTALK_CONTROLLER_DOMAIN)" \
    "$(env_get OPENTALK_LIVEKIT_DOMAIN)" "$(env_get OPENTALK_PAD_DOMAIN)"; do
    [ -n "$domain" ] || continue
    ip=$(ipv4_of "$domain")
    [ -n "$ip" ] && { [ -z "$OC_DOMAIN_IP" ] || [ "$ip" = "$OC_DOMAIN_IP" ]; } || missing+=("$domain")
  done
  [ ${#missing[@]} -gt 0 ] || return 0
  say "DNS records missing"
  note "Point these names to this server, like $(env_get OC_DOMAIN)${OC_DOMAIN_IP:+ ($OC_DOMAIN_IP)}:"
  for domain in "${missing[@]}"; do note "  $domain"; done
  note "Until then, their certificates cannot be issued and meetings do not open."
  yes_no "Continue anyway?" Y || die "Stopped. Run the command again when the DNS records are there."
}

# the OpenCloud account of OpenTalk is created with the admin account, once
admin_login() {
  local id user password
  [ "$IDP_FILE" = opentalk/builtin-idp.yml ] || return 0
  id=$(compose ps -a -q opentalk-opencloud-init 2>/dev/null | head -n 1) || true
  if [ -n "$id" ] && [ "$("$ENGINE" inspect -f '{{.State.ExitCode}}' "$id" 2>/dev/null)" = 0 ]; then return 0; fi
  say "Sign in as the OpenCloud admin once"
  note "OpenTalk gets its own OpenCloud account (\"opentalk\") for the folders of meetings."
  note "Creating it needs the admin. The password is not saved."
  user=$(ask "Admin user name:" "${OPENTALK_OPENCLOUD_ADMIN_USER:-admin}")
  password=$(ask_secret "Password of $user:")
  password=${password:-${OPENTALK_OPENCLOUD_ADMIN_PASSWORD:-$(env_get INITIAL_ADMIN_PASSWORD)}}
  [ -n "$password" ] || die "OpenTalk needs the admin password once. Run the command again in a terminal."
  export OPENTALK_OPENCLOUD_ADMIN_USER="$user" OPENTALK_OPENCLOUD_ADMIN_PASSWORD="$password"
}

media_ports() {
  local tcp udp_start udp_end
  tcp=$(env_get OPENTALK_LIVEKIT_TCP_PORT)
  udp_start=$(env_get OPENTALK_LIVEKIT_UDP_PORT_START)
  udp_end=$(env_get OPENTALK_LIVEKIT_UDP_PORT_END)
  printf '%s/tcp and %s-%s/udp' "${tcp:-7881}" "${udp_start:-50000}" "${udp_end:-50200}"
}

start() {
  say "Downloading and starting (the first time takes a few minutes)"
  compose pull --quiet --ignore-buildable 2>/dev/null || compose pull --quiet || true
  compose up -d || die "Starting failed. The messages above tell why."

  local id state
  for _ in $(seq 1 90); do
    id=$(compose ps -a -q opentalk-opencloud-init 2>/dev/null | head -n 1) || true
    state=$([ -z "$id" ] || "$ENGINE" inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$id" 2>/dev/null) || true
    case "$state" in
      "exited 0") break ;;
      exited*)
        compose logs --no-log-prefix --tail 15 opentalk-opencloud-init >&2 || true
        die "OpenTalk could not get its OpenCloud account (messages above). A wrong admin password? Run the command again." ;;
    esac
    sleep 5
  done
  [ "$state" = "exited 0" ] || die "OpenTalk did not finish starting. See: $ENGINE compose logs opentalk-opencloud-init"
  if grep -q 'keeping your own' < <(compose logs --no-log-prefix opentalk-idp-clients 2>/dev/null); then
    warn "Your OpenCloud has its own config/idp.yaml. Add the client OtFrontend of config/opentalk/idp-clients.yaml to it, or sign-in to meetings fails."
  fi
}

remove() {
  local files
  files=$(env_get COMPOSE_FILE | tr ':' '\n' | grep -vE '^(opentalk/|traefik/opentalk)' | paste -sd: -)
  say "Removing OpenTalk"
  compose exec -T opencloud sh -c \
    'f=/etc/opencloud/idp.yaml; ! grep -q "^# Written by opentalk-idp-clients" "$f" 2>/dev/null || rm -f "$f"' || true
  cp -p .env ".env.backup-$(date +%Y%m%d-%H%M%S)"
  env_set COMPOSE_FILE "$files"
  compose up -d --remove-orphans
  say "OpenTalk is removed"
  note "OpenCloud runs as before. Kept, in case you add OpenTalk again: its settings in .env, the"
  note "volumes ${PROJECT}_opentalk-* and the OpenCloud account \"opentalk\" with the meeting folders."
}

main() {
  preflight
  if [ "${1:-}" = --remove ]; then remove; return; fi

  local update=
  has_file opentalk/opentalk.yml && update=1
  if [ -n "$update" ]; then
    say "Updating OpenCloud and OpenTalk in $(pwd -P)"
  else
    say "Adding OpenTalk video meetings to the OpenCloud in $(pwd -P)"
    note "- downloads the OpenTalk files into this folder"
    note "- adds its settings to .env (the old one is kept as .env.backup-...)"
    note "- restarts OpenCloud once, for about a minute"
    note "Your files, users and shares stay as they are."
  fi
  yes_no "Continue?" Y || die "Stopped. Nothing was changed."

  cp -p .env ".env.backup-$(date +%Y%m%d-%H%M%S)"
  get_files
  configure
  check_dns
  admin_login
  start

  say "Done: OpenTalk is ready"
  local port
  port=$(env_get TRAEFIK_PORT_HTTPS)
  note "Open https://$(env_get OC_DOMAIN)${port:+:$port} and sign in: \"Meetings\" is in the app menu, and the"
  note "meeting button in the top bar starts a meeting."
  note "Audio and video need $(media_ports) open to this server, besides 443: check the"
  note "firewall of your hosting provider or the port forwarding of your router."
  note "To update later, run the same command again."
}

main "$@"; exit $?
