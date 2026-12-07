#!/usr/bin/env bash
# Adds the team chat (the Chat app of OpenCloud Web) to an OpenCloud that runs with
# opencloud-compose, and updates it. Run it in the opencloud-compose folder of your OpenCloud, the
# one with docker-compose.yml and .env:
#
#   curl -fsSL https://raw.githubusercontent.com/zerox80/opencloud-compose/chat-integration/chat/install.sh | bash
#
# It works in the original opencloud-compose and in a changed one, and adds only the chat: your
# folder stays on its git branch. Run the same command again to update the chat. When an update
# brings a new major version of the database of the chats, it moves the chats over and keeps the
# old database. To take the chat out again:
#
#   bash chat/install.sh --remove
#
# The chats are kept by a Matrix server: a new one that belongs to this OpenCloud only, or a Synapse
# that you run already. The script asks which. It never changes a Matrix server of yours: it shows
# the settings that server needs, and you add them.
#
# It sets up the reverse proxy for the chat domain: the Traefik of opencloud-compose, or Nginx on
# the server with a certificate of Let's Encrypt (certbot). With another proxy, it tells you what to
# route.
#
# It asks only what it cannot work out itself. With CHAT_YES=1, or without a terminal, it asks
# nothing and takes the defaults: a new Matrix server, or the existing one named by
# CHAT_MATRIX_URL and CHAT_MATRIX_REGISTRATION_SECRET.
#
# For testing: CHAT_REPO and CHAT_BRANCH name another source (a URL or a local git repository),
# CHAT_COMPOSE_EXTRA adds more compose files after the chat ones, separated by colons, and
# CHAT_NGINX_CERT and CHAT_NGINX_KEY give Nginx a certificate instead of getting one from Let's
# Encrypt.
set -euo pipefail

REPO="${CHAT_REPO:-https://github.com/zerox80/opencloud-compose}"
BRANCH="${CHAT_BRANCH:-chat-integration}"
MARKER="## Chat (chat/install.sh) ##"

if [ -t 2 ]; then bold=$'\033[1m' red=$'\033[31m' off=$'\033[0m'; else bold='' red='' off=''; fi
say() { printf '\n%s==> %s%s\n' "$bold" "$*" "$off" >&2; }
note() { printf '    %s\n' "$*" >&2; }
warn() { printf '%s!!  %s%s\n' "$red" "$*" "$off" >&2; }
die() { warn "$*"; exit 1; }

INTERACTIVE=
if [ -z "${CHAT_YES:-}" ] && (exec </dev/tty) 2>/dev/null; then INTERACTIVE=1; fi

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
# sets KEY=VALUE in .env: replaces the line that sets KEY, or adds one below the chat header
env_set() {
  if grep -qE "^[[:space:]]*$1=" .env; then
    awk -v k="$1" -v v="$2" '
      $0 ~ "^[[:space:]]*" k "=" { if (!done) print k "=" v; done = 1; next }
      { print }' .env >.env.chat-tmp
    cat .env.chat-tmp >.env && rm -f .env.chat-tmp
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
ipv4s_of() { getent ahostsv4 "$1" 2>/dev/null | awk '{ print $1 }' | sort -u || true; }
own_ips() { ip -4 -o addr show scope global 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print $4 }' || true; }
# OpenCloud reads its apps and what they may reach only when it starts
web_state() {
  { find config/opencloud/apps -type f -exec cksum {} + 2>/dev/null || true
    cksum config/opencloud/csp.yaml config/opencloud/apps.yaml 2>/dev/null || true; } | sort | cksum
}
# the chat containers read their files in config/chat only when they start
chat_state() { { cksum config/chat/* 2>/dev/null || true; } | cksum; }
has_file() { case ":$(env_get COMPOSE_FILE):" in *":$1:"*) return 0 ;; *) return 1 ;; esac; }
chat_port() { local port; port=$(env_get CHAT_PORT); printf '%s' "${port:-9320}"; }
# the domain of OpenCloud; opencloud-compose has this one when .env names none
oc_domain() { local domain; domain=$(env_get OC_DOMAIN); printf '%s' "${domain:-cloud.opencloud.test}"; }

# The Chat app in the app menu of OpenCloud Web, on (1) or off (0). OpenCloud reads the config.json in
# the folder of an app when it starts; "disabled" in config/opencloud/apps.yaml has no effect there.
APP_OFF='{"disabled": true}'
app_enabled() {
  local f=config/opencloud/apps/chat/config.json
  if [ "$1" = 1 ]; then
    [ ! -f "$f" ] || [ "$(cat "$f")" != "$APP_OFF" ] || rm -f "$f"
  elif [ -d config/opencloud/apps/chat ] && [ ! -f "$f" ]; then
    printf '%s\n' "$APP_OFF" >"$f"
  fi
}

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
  # the reverse proxy in front of OpenCloud
  if has_file traefik/opencloud.yml; then PROXY=traefik
  elif command -v nginx >/dev/null 2>&1 && [ -d /etc/nginx ]; then PROXY=nginx
  else PROXY=other; fi
  [ "$PROXY" != nginx ] || [ "$(id -u)" = 0 ] ||
    die "The chat sets up the Nginx of this server, which needs root. Run the command with sudo in front of bash: ... | sudo bash"

  PROJECT=$(compose config 2>/dev/null | sed -n 's/^name: //p' | head -n 1) || true
  [ -n "$PROJECT" ] || die "docker compose config fails in this folder. Fix that first: OpenCloud would not start either."
}

# The files that are the chat. The branch of the chat is a whole opencloud-compose and holds more:
# other additions like the meetings of OpenTalk, which this script never installs.
CHAT_PATHS="chat config/chat config/opencloud/apps/chat traefik/chat.yml external-proxy/chat.yml"
# files of opencloud-compose that the chat adds lines to
CHAT_SHARED=".env.example .gitignore config/opencloud/csp.yaml"
# The volume with the database of the chats (chat/matrix-server.yml), and the one of PostgreSQL 17,
# which the chat used before, with the path of the data in it.
DB_VOLUME="chat-postgres-19-data"
DB_VOLUME_OLD="chat-postgres-data"
DB_OLD_PATH="/var/lib/postgresql/data"

fetch_chat() {
  if g remote get-url chat >/dev/null 2>&1; then g remote set-url chat "$REPO"
  else g remote add chat "$REPO"; fi
  [ "$(g rev-parse --is-shallow-repository)" != true ] || g fetch -q --unshallow || true
  g fetch -q chat "$BRANCH" || die "Cannot download $REPO."
}

# True when this folder can follow the branch of the chat with git: it is on that branch already,
# or the branch is exactly this folder plus the chat. Any other opencloud-compose, like the original
# one, stays on its own branch and gets the files of the chat copied in.
follows_chat_branch() {
  local target="chat/$BRANCH" path
  local -a others=(.)
  [ "$(g symbolic-ref -q --short HEAD 2>/dev/null)" != "$BRANCH" ] || return 0
  g merge-base --is-ancestor HEAD "$target" 2>/dev/null || return 1
  for path in $CHAT_PATHS $CHAT_SHARED; do others+=(":(exclude)$path"); done
  [ -z "$(g diff --name-only HEAD "$target" -- "${others[@]}")" ]
}

STASH_MESSAGE="your changes, saved by chat/install.sh"
get_files_git() {
  say "Getting the chat ($REPO, $BRANCH)"
  local target="chat/$BRANCH" stashed='' kept f
  # changes saved by an earlier run that stopped half-way
  if g diff --quiet HEAD -- && grep -qF "$STASH_MESSAGE" < <(g stash list -n 1 2>/dev/null); then
    g stash pop -q 2>/dev/null || g reset -q --hard HEAD
  fi
  # Your own changes to files of opencloud-compose are kept. When the new version changes the same
  # lines, stop before changing anything.
  local clash='' tmp
  tmp=$(mktemp -d)
  while IFS= read -r f; do
    if g diff --quiet HEAD "$target" -- "$f"; then continue; fi
    if [ -f "$f" ] && g show "HEAD:$f" >"$tmp/base" 2>/dev/null && g show "$target:$f" >"$tmp/new" 2>/dev/null &&
      git merge-file -q -p "$f" "$tmp/base" "$tmp/new" >/dev/null 2>&1; then
      continue
    fi
    clash+="      $f"$'\n'
  done < <(g diff --name-only HEAD --)
  rm -rf "$tmp"
  if [ -n "$clash" ]; then
    warn "You changed these files of opencloud-compose, and the new version changes the same lines:"
    printf '%s' "$clash" >&2
    note "Nothing was changed. Move your settings to docker-compose.override.yml, or undo your"
    note "changes (see: git diff), then run this again."
    exit 1
  fi
  if ! g diff --quiet HEAD --; then
    g stash push -q -m "$STASH_MESSAGE" && stashed=1
  fi
  # Files you added yourself that opencloud-compose has by now too: set aside for the switch, then
  # put back as they were.
  kept=$(mktemp -d)
  while IFS= read -r f; do
    if g cat-file -e "$target:$f" 2>/dev/null; then
      mkdir -p "$kept/$(dirname "$f")"
      mv "$f" "$kept/$f"
    fi
  done < <(g ls-files --others --exclude-standard)
  put_back() {
    cp -Rp "$kept/." .
    rm -rf "$kept"
  }

  if g merge-base --is-ancestor HEAD "$target" 2>/dev/null; then
    if ! g checkout -q -B "$BRANCH" "$target"; then
      put_back
      [ -z "$stashed" ] || g stash pop -q || true
      die "Switching to the chat failed (messages above). Nothing was changed."
    fi
    g branch -q --set-upstream-to="$target" "$BRANCH"
  elif ! g -c user.name="chat/install.sh" -c user.email="install@chat.invalid" \
    merge -q --no-edit "$target" >/dev/null; then
    g merge --abort || true
    put_back
    [ -z "$stashed" ] || g stash pop -q || true
    die "Your opencloud-compose has changes that clash with the chat. Nothing was changed. See chat/README.md to add the chat by hand."
  fi
  if [ -n "$stashed" ] && ! g stash pop -q 2>/dev/null; then
    g reset -q --hard HEAD
    warn "Your own changes to files of opencloud-compose clash with the chat's. They are saved: git stash list"
  fi
  put_back
}

# adds a line below the first line that matches, unless the file has the word already
csp_add() {
  local word=$1 below=$2 f=config/opencloud/csp.yaml
  shift 2
  ! grep -q "$word" "$f" || return 0
  awk -v below="$below" -v lines="$(printf '%s\n' "$@")" '{ print }
    $0 ~ below && !done { print lines; done = 1 }' "$f" >"$f.chat-tmp"
  cat "$f.chat-tmp" >"$f" && rm -f "$f.chat-tmp"
}

# Copies the files of the chat into this folder and adds its lines to the files it shares with
# opencloud-compose. $1: how the branch of the chat gets here, git or download.
get_files_copy() {
  say "Downloading the chat ($REPO, $BRANCH)"
  local path tmp
  DOWNLOAD=$(mktemp -d)
  trap 'rm -rf "$DOWNLOAD"' EXIT
  tmp=$DOWNLOAD
  if [ "$1" = git ]; then
    # shellcheck disable=SC2086
    g archive "chat/$BRANCH" -- $CHAT_PATHS | tar -x -C "$tmp" || die "Cannot unpack the chat."
  else
    curl -fsSL "$REPO/archive/refs/heads/$BRANCH.tar.gz" | tar -xz -C "$tmp" --strip-components=1 ||
      die "Cannot download $REPO."
  fi
  for path in $CHAT_PATHS; do
    [ -e "$tmp/$path" ] || die "The download has no $path."
    rm -rf "$path"; mkdir -p "$(dirname "$path")"; cp -R "$tmp/$path" "$path"
  done
  csp_add 'CHAT_DOMAIN' '^[[:space:]]*connect-src:' \
    "    # the chat bridge and the Matrix server, for the Chat app" \
    "    - 'https://\${CHAT_DOMAIN|chat.opencloud.test}\${TRAEFIK_PORT_HTTPS}/'"
  csp_add 'wasm-unsafe-eval' '^[[:space:]]*script-src:' \
    "    # the encryption of the Chat app runs as WebAssembly" \
    "    - '''wasm-unsafe-eval'''"
}

get_files() {
  if command -v git >/dev/null 2>&1 && [ "$(g rev-parse --show-toplevel 2>/dev/null)" = "$(pwd -P)" ]; then
    fetch_chat
    if follows_chat_branch; then get_files_git; else get_files_copy git; fi
  else
    get_files_copy download
  fi
}

# true when the chats are kept by a Matrix server of the user
uses_existing_matrix() { [ -n "$(env_get CHAT_MATRIX_URL)" ]; }

configure() {
  local oc_domain base chat port url secret files extra f proxy_dir
  oc_domain=$(oc_domain)
  base=$oc_domain
  case "$oc_domain" in *.*.*) base=${oc_domain#*.} ;; esac

  if [ -z "$(env_get CHAT_DOMAIN)" ]; then
    chat="chat.$base"
    say "The chat needs one more domain name for this server"
    note "$chat"
    yes_no "Use it?" Y || chat=$(ask "Domain for the chat:" "$chat")
    env_set CHAT_DOMAIN "$chat"
  fi
  chat=$(env_get CHAT_DOMAIN)
  # the Chat app guesses chat.<domain of OpenCloud without its first label>
  if [ "$chat" != "chat.$base" ] && ! grep -q '^chat:' config/opencloud/apps.yaml; then
    port=$(env_get TRAEFIK_PORT_HTTPS)
    printf 'chat:\n  config:\n    url: https://%s\n' "$chat${port:+:$port}" >>config/opencloud/apps.yaml
  fi
  app_enabled 1

  # which Matrix server keeps the chats: asked once
  if ! has_file chat/chat.yml && ! uses_existing_matrix; then
    url=${CHAT_MATRIX_URL:-}
    if [ -z "$url" ] && [ -n "$INTERACTIVE" ]; then
      say "Where are the chats kept?"
      note "1  On a new Matrix server that belongs to this OpenCloud only (recommended)."
      note "2  On a Matrix server (Synapse) that you run already. OpenCloud users get accounts there and"
      note "   can write with the people who are on it. That server needs a few new settings, which"
      note "   you add yourself: this script shows them and changes nothing there."
      if [ "$(ask "1 or 2?" 1)" = 2 ]; then
        note "The address of your Matrix server, as this server reaches it, for example"
        note "https://matrix.example.com, or http://host.docker.internal:8008 for one on this machine."
        url=$(ask "Address:" "")
        [ -n "$url" ] || die "Stopped: no address. Nothing was started."
      fi
    fi
    if [ -n "$url" ]; then
      secret=${CHAT_MATRIX_REGISTRATION_SECRET:-}
      if [ -z "$secret" ]; then
        note "The chat manages its accounts on your Matrix server with the value of"
        note "registration_shared_secret in the homeserver.yaml of that server."
        secret=$(ask_secret "registration_shared_secret:")
      fi
      [ -n "$secret" ] || die "Stopped: the registration secret of your Matrix server is needed. Nothing was started."
      env_set CHAT_MATRIX_URL "${url%/}"
      env_set CHAT_MATRIX_REGISTRATION_SECRET "$secret"
    fi
  fi

  # Secrets. CHAT_SECRET must stay as it is once there are chats: their keys are derived from it.
  if volume_exists "$DB_VOLUME" || volume_exists "$DB_VOLUME_OLD" || { uses_existing_matrix && has_file chat/chat.yml; }; then
    [ -n "$(env_get CHAT_SECRET)" ] ||
      die "This OpenCloud has chats, but CHAT_SECRET is missing in .env. Put the value back that it had: without it the encrypted chats cannot be opened."
  else
    env_default CHAT_SECRET "$(hex 32)"
    uses_existing_matrix || env_default CHAT_DB_PASSWORD "$(hex 24)"
  fi

  proxy_dir=external-proxy
  [ "$PROXY" != traefik ] || proxy_dir=traefik
  files=(chat/chat.yml)
  uses_existing_matrix || files+=(chat/matrix-server.yml)
  files+=("$proxy_dir/chat.yml")
  IFS=: read -r -a extra <<<"${CHAT_COMPOSE_EXTRA:-}"
  for f in "${files[@]}" "${extra[@]}"; do
    [ -z "$f" ] || has_file "$f" || env_set COMPOSE_FILE "$(env_get COMPOSE_FILE):$f"
  done

  OC_DOMAIN_IP=$(ipv4_of "$oc_domain")
}

check_dns() {
  local domain ip ips found='' server
  domain=$(env_get CHAT_DOMAIN)
  # Behind a CDN the OpenCloud domain has the addresses of the CDN, not the one of this server. So
  # the name is right when it points to either of them.
  server=" $(ipv4s_of "$(oc_domain)" | tr '\n' ' ') $(own_ips | tr '\n' ' ') "
  ips=$(ipv4s_of "$domain")
  # an OpenCloud domain without an address, e.g. in a test setup: any address will do
  [ -z "$ips" ] || [ -n "$OC_DOMAIN_IP" ] || found=1
  for ip in $ips; do
    case "$server" in *" $ip "*) found=1 ;; esac
  done
  [ -z "$found" ] || return 0
  say "DNS record missing"
  note "Point this name to this server${OC_DOMAIN_IP:+ ($OC_DOMAIN_IP)}:"
  note "  $domain"
  note "Until then, its certificate cannot be issued and the chat does not open."
  yes_no "Continue anyway?" Y || die "Stopped. Run the command again when the DNS record is there."
}

# stops when another program or container uses the local port the reverse proxy forwards to
check_port() {
  [ "$PROXY" != traefik ] || return 0
  command -v ss >/dev/null 2>&1 || return 0
  # a running chat holds it itself
  [ -z "$(compose ps -q chat-bridge 2>/dev/null)" ] || return 0
  local port
  port=$(chat_port)
  grep -q . < <(ss -Htln "sport = :$port" 2>/dev/null) || return 0
  cp -p "$ENV_BACKUP" .env
  die "The chat needs the local port $port, which something else on this server uses. Set another one in .env (CHAT_PORT), then run this again. OpenCloud runs as before."
}

NGINX_MARKER="# Written by chat/install.sh"
NGINX_ACME=/var/lib/opencloud-chat/acme
NGINX_CERT_NAME=opencloud-chat
nginx_paths() {
  if [ -d /etc/nginx/sites-enabled ] && grep -qs 'sites-enabled' /etc/nginx/nginx.conf; then
    NGINX_SITE=/etc/nginx/sites-available/opencloud-chat.conf NGINX_LINK=/etc/nginx/sites-enabled/opencloud-chat.conf
  else
    NGINX_SITE=/etc/nginx/conf.d/opencloud-chat.conf NGINX_LINK=
  fi
}

# the server blocks of the chat domain: port 80 only, or with HTTPS when given a certificate
nginx_config() {
  local cert=${1:-} key=${2:-} v6='' h2='' h2old='' version domain port
  domain=$(env_get CHAT_DOMAIN) port=$(chat_port)
  # listen on IPv6 and use HTTP/2 like the rest of the Nginx config
  if grep -qE '^[[:space:]]*listen[[:space:]]+\[::\]' < <(nginx -T 2>/dev/null); then v6=1; fi
  version=$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9][0-9.]*\).*|\1|p')
  if [ "$(printf '%s\n' 1.25.1 "$version" | sort -V | head -n 1)" = 1.25.1 ]; then h2=1; else h2old=1; fi

  cat <<EOF
$NGINX_MARKER for the chat of the OpenCloud in
# $(pwd -P)
# Running it again overwrites this file, and --remove deletes it.

server {
    listen 80;
${v6:+    listen [::]:80;
}    server_name $domain;
    location /.well-known/acme-challenge/ {
        root $NGINX_ACME;
    }
    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
  [ -n "$cert" ] || return 0
  cat <<EOF

server {
    listen 443 ssl${h2old:+ http2};
${v6:+    listen [::]:443 ssl${h2old:+ http2};
}${h2:+    http2 on;
}    server_name $domain;
    ssl_certificate $cert;
    ssl_certificate_key $key;
    add_header Strict-Transport-Security "max-age=31536000" always;
    # pictures and files in chats
    client_max_body_size 100m;

    location / {
        proxy_pass http://127.0.0.1:$port;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Connection "";
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto https;
        # the Chat app waits for news with requests that stay open
        proxy_read_timeout 10m;
        proxy_send_timeout 10m;
        proxy_buffering off;
        proxy_request_buffering off;
    }
}
EOF
}

nginx_reload() {
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet nginx 2>/dev/null; then
    systemctl reload nginx
  else
    nginx -s reload
  fi
}

# writes the config file and reloads Nginx; puts the old file back if Nginx rejects the new one
nginx_apply() {
  local old='' output
  [ ! -f "$NGINX_SITE" ] || old=$(cat "$NGINX_SITE")
  mkdir -p "$(dirname "$NGINX_SITE")"
  printf '%s\n' "$1" >"$NGINX_SITE"
  [ -z "$NGINX_LINK" ] || ln -sfn "$NGINX_SITE" "$NGINX_LINK"
  if ! output=$(nginx -t 2>&1); then
    if [ -n "$old" ]; then printf '%s\n' "$old" >"$NGINX_SITE"
    else rm -f "$NGINX_SITE" ${NGINX_LINK:+"$NGINX_LINK"}; fi
    printf '%s\n' "$output" >&2
    die "Nginx does not accept the config of the chat (messages above). Nginx was not changed."
  fi
  nginx_reload || die "Reloading Nginx failed. Check: nginx -t; systemctl status nginx"
}

# Let's Encrypt certificate for the chat domain, renewed by certbot. Prints nothing; sets CERT and KEY.
nginx_certificate() {
  local domain
  domain=$(env_get CHAT_DOMAIN)
  if [ -n "${CHAT_NGINX_CERT:-}" ]; then
    CERT=$CHAT_NGINX_CERT KEY=${CHAT_NGINX_KEY:?CHAT_NGINX_KEY is missing}
    return 0
  fi
  CERT=/etc/letsencrypt/live/$NGINX_CERT_NAME/fullchain.pem KEY=/etc/letsencrypt/live/$NGINX_CERT_NAME/privkey.pem
  if [ -f "$CERT" ] && grep -qE "DNS:$domain(,|\$)" < <(openssl x509 -noout -ext subjectAltName -in "$CERT" 2>/dev/null); then
    return 0
  fi

  say "Getting a certificate for the chat domain (Let's Encrypt)"
  if ! command -v certbot >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then apt-get install -y -q certbot >/dev/null
    elif command -v dnf >/dev/null 2>&1; then dnf install -y -q certbot >/dev/null
    fi
    command -v certbot >/dev/null 2>&1 || die "certbot is missing: install it first, then run this again."
  fi
  mkdir -p "$NGINX_ACME"
  nginx_apply "$(nginx_config)"
  # certbot asks its own questions when it is used for the first time (email address, terms)
  if [ -n "$INTERACTIVE" ]; then
    certbot certonly --webroot -w "$NGINX_ACME" --cert-name "$NGINX_CERT_NAME" -d "$domain" \
      --keep-until-expiring --deploy-hook 'nginx -s reload' </dev/tty >&2
  else
    certbot certonly --non-interactive --webroot -w "$NGINX_ACME" --cert-name "$NGINX_CERT_NAME" -d "$domain" \
      --keep-until-expiring --deploy-hook 'nginx -s reload' </dev/null >&2
  fi
}

# the other Nginx config files that serve the chat domain
nginx_taken() {
  nginx -T 2>/dev/null | awk -v own="$NGINX_SITE" -v link="$NGINX_LINK" -v domain="$(env_get CHAT_DOMAIN)" '
    /^# configuration file / { file = $4; sub(/:$/, "", file); next }
    file != own && file != link && $1 == "server_name" {
      for (i = 2; i <= NF && $i !~ /^#/; i++) {
        name = $i; sub(/;.*/, "", name)
        if (name == domain) print file
      }
    }' | sort -u
}

setup_nginx() {
  local taken
  nginx_paths
  if [ -f "$NGINX_SITE" ] && ! grep -qF "$NGINX_MARKER" "$NGINX_SITE"; then
    die "$NGINX_SITE exists and was not written by the chat. Rename it, then run this again."
  fi
  taken=$(nginx_taken)
  if [ -n "$taken" ]; then
    cp -p "$ENV_BACKUP" .env
    warn "Another site of your Nginx uses the domain name $(env_get CHAT_DOMAIN):"
    note "  $taken"
    die "Use another domain name for the chat (CHAT_DOMAIN in .env), then run this again. OpenCloud runs as before."
  fi
  say "Setting up Nginx for the chat domain ($NGINX_SITE)"
  if ! nginx_certificate; then
    cp -p "$ENV_BACKUP" .env
    warn "No certificate for the chat domain. Does its DNS record point to this server, and is port 80"
    warn "open? The chat was not started, OpenCloud runs as before."
    die "Run the command again when that is fixed."
  fi
  nginx_apply "$(nginx_config "$CERT" "$KEY")"
}

remove_nginx() {
  nginx_paths
  [ -f "$NGINX_SITE" ] && grep -qF "$NGINX_MARKER" "$NGINX_SITE" || return 0
  [ "$(id -u)" = 0 ] || { warn "Not removed, needs root: $NGINX_SITE"; return 0; }
  rm -f "$NGINX_SITE" ${NGINX_LINK:+"$NGINX_LINK"}
  if ! nginx -t >/dev/null 2>&1 || ! nginx_reload; then warn "Reloading Nginx failed. Check: nginx -t"; fi
  if command -v certbot >/dev/null 2>&1 && [ -d "/etc/letsencrypt/live/$NGINX_CERT_NAME" ]; then
    certbot delete --non-interactive --cert-name "$NGINX_CERT_NAME" >/dev/null 2>&1 || true
  fi
  note "Removed the Nginx config of the chat and its certificate."
}

# asks the chat bridge whether the Matrix server is ready; prints what is wrong
matrix_problem() {
  compose exec -T chat-bridge node -e "
    fetch('http://127.0.0.1:8080/_chat/check').then((r) => r.json()).then(
      (check) => { if (!check.ok) console.log(check.problem || 'not ready'); process.exit(check.ok ? 0 : 1) },
      () => { console.log('the chat bridge does not answer'); process.exit(1) })" 2>/dev/null
}

# an existing Matrix server needs settings that only its owner adds
check_existing_matrix() {
  local problem try
  for try in 1 2 3 4 5 6; do
    if problem=$(matrix_problem); then return 0; fi
    say "Your Matrix server is not ready for the chat yet"
    note "$problem"
    case "$problem" in
      *"registration secret"*)
        die "Set CHAT_MATRIX_REGISTRATION_SECRET in .env to the value of registration_shared_secret in the homeserver.yaml of your Matrix server, then run this command again." ;;
    esac
    note "The homeserver.yaml of your Matrix server needs these lines. Add them and restart it:"
    printf '\n' >&2
    compose exec -T chat-bridge node /opt/chat/bridge.mjs --matrix-config | sed 's/^/      /' >&2
    printf '\n' >&2
    [ -n "$INTERACTIVE" ] || break
    read -r -p "    Press Enter when your Matrix server runs again (Ctrl+C to stop here) " _ </dev/tty || break
    sleep 4
  done
  die "The chat is installed, but your Matrix server does not accept it yet. Run this command again when the lines above are in place."
}

# true when the container $1 has the volume $2 of this project
has_volume() {
  case " $("$ENGINE" inspect -f '{{range .Mounts}}{{.Name}} {{end}}' "$1" 2>/dev/null) " in
    *" ${PROJECT}_$2 "*) return 0 ;;
    *) return 1 ;;
  esac
}
# asks the database in the container $1 and prints the answer
db_ask() { "$ENGINE" exec "$1" psql -X -U synapse -d synapse -Atc "$2" 2>/dev/null; }
db_has_chats() { [ "$(db_ask "$1" "select to_regclass('public.events') is not null")" = t ]; }

# Moves the chats from the database of PostgreSQL 17 to the one of chat/matrix-server.yml, whose
# PostgreSQL cannot read the files of 17. The old database is only read and stays in its volume.
# The new one is filled by a second database server, before any container of the chat is
# replaced: when something fails, the chat starts again with its old database.
move_database() {
  ! uses_existing_matrix || return 0
  volume_exists "$DB_VOLUME_OLD" || return 0
  local current new="${PROJECT}-chat-postgres-move" old="${PROJECT}-chat-postgres-old"
  local had_volume='' filled='' image tag old_image='' major net old_rows new_rows
  current=$(compose ps -aq chat-postgres 2>/dev/null | head -n 1) || true
  # after the move: the database of the chat is the new one and has the chats
  if [ -n "$current" ] && has_volume "$current" "$DB_VOLUME" && db_has_chats "$current"; then return 0; fi

  say "Moving the chats to the new version of their database"
  note "The chat is stopped while this runs, which takes some minutes when there are many chats."
  note "The old database is only read, and it stays where it is: ${PROJECT}_$DB_VOLUME_OLD"
  ! volume_exists "$DB_VOLUME" || had_volume=1
  # the image that the old database ran with
  if [ -n "$current" ] && has_volume "$current" "$DB_VOLUME_OLD"; then
    old_image=$("$ENGINE" inspect -f '{{.Config.Image}}' "$current" 2>/dev/null) || true
  fi
  compose stop chat-bridge chat-synapse chat-postgres >/dev/null 2>&1 || true
  "$ENGINE" rm -f "$new" "$old" >/dev/null 2>&1 || true

  move_done() {
    "$ENGINE" stop -t 120 "$new" "$old" >/dev/null 2>&1 || true
    "$ENGINE" rm -f "$new" "$old" >/dev/null 2>&1 || true
  }
  # move_failed "what failed" [container whose last messages tell more]
  move_failed() {
    [ -z "${2:-}" ] || "$ENGINE" logs --tail 15 "$2" >&2 || true
    warn "$1"
    # what the new database got so far is not complete: the next run starts again
    [ -z "$filled" ] || db_ask "$new" 'drop schema public cascade; create schema public' >/dev/null || true
    move_done
    [ -n "$had_volume" ] || "$ENGINE" volume rm "${PROJECT}_$DB_VOLUME" >/dev/null 2>&1 || true
    compose start chat-postgres chat-synapse chat-bridge >/dev/null 2>&1 ||
      warn "Starting the chat again failed. Run: $ENGINE compose start chat-postgres chat-synapse chat-bridge"
    # the files of the Chat app are the new ones already
    [ "$WEB_BEFORE" = "$(web_state)" ] || compose restart opencloud >/dev/null 2>&1 || true
    die "The chats were not moved, and nothing is lost: the old database is untouched and the chat is back as it was before. Run this again when the problem above is solved."
  }
  db_wait() {
    local _
    for _ in $(seq 1 60); do
      if "$ENGINE" exec "$new" pg_isready -q -h "$1" -U synapse -d synapse >/dev/null 2>&1; then return 0; fi
      sleep 2
    done
    return 1
  }

  # a second database server, of the new version and on the volume of the new database
  compose run -d --no-deps --quiet-pull --name "$new" chat-postgres >/dev/null ||
    move_failed "Starting the new database failed (messages above)."
  db_wait 127.0.0.1 || move_failed "The new database did not start." "$new"
  if db_has_chats "$new"; then
    note "The chats are in the new database already."
    move_done
    return 0
  fi

  image=$("$ENGINE" inspect -f '{{.Config.Image}}' "$new" 2>/dev/null) || true
  # shellcheck disable=SC2016 # a template of the container engine, not of the shell
  net=$("$ENGINE" inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$new" 2>/dev/null | head -n 1) || true
  [ -n "$image" ] && [ -n "$net" ] || move_failed "The new database has no network." "$new"
  major=$("$ENGINE" run --rm -v "${PROJECT}_$DB_VOLUME_OLD:/old:ro" --entrypoint cat "$image" /old/PG_VERSION 2>/dev/null) || true
  if [ -z "$major" ]; then
    note "The old volume has no database: nothing to move."
    move_done
    return 0
  fi
  if [ -z "$old_image" ]; then
    # the same kind of image as the new one, in the version of the old files: postgres:17-alpine
    tag=${image##*:}
    old_image="${image%:*}:$major"
    case "$tag" in *-*) old_image+="-${tag#*-}" ;; esac
  fi
  "$ENGINE" run -d --name "$old" --network "$net" --network-alias chat-postgres-old \
    -v "${PROJECT}_$DB_VOLUME_OLD:$DB_OLD_PATH" "$old_image" >/dev/null ||
    move_failed "Starting the old database failed (messages above)."
  db_wait chat-postgres-old || move_failed "The old database did not start." "$old"

  note "Copying the chats from PostgreSQL $major to $("$ENGINE" exec "$new" postgres --version | sed 's/.* //') ..."
  # all or nothing: with one error the new database stays empty
  "$ENGINE" exec "$new" bash -o pipefail -c \
    'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h chat-postgres-old -U synapse -d synapse |
      psql -q -X -v ON_ERROR_STOP=1 --single-transaction -U synapse -d synapse >/dev/null' ||
    move_failed "Copying the chats to the new database failed (messages above)."
  filled=1
  old_rows=$(db_ask "$old" 'select count(*) from events') || true
  new_rows=$(db_ask "$new" 'select count(*) from events') || true
  [ -n "$old_rows" ] && [ "$old_rows" = "$new_rows" ] ||
    move_failed "The new database does not have everything: ${new_rows:-0} of ${old_rows:-?} entries."
  # the new database has no statistics yet, which makes it slow
  db_ask "$new" 'analyze' >/dev/null || true
  move_done
  DB_MOVED=1
  note "Moved: $new_rows entries."
}

start() {
  say "Downloading and starting (the first time takes a few minutes)"
  local services=(chat-bridge) running id state=''
  uses_existing_matrix || services+=(chat-synapse chat-postgres)
  compose pull --quiet "${services[@]}" || true
  running=$(compose ps -q opencloud 2>/dev/null | head -n 1) || true
  local bridge
  bridge=$(compose ps -q chat-bridge 2>/dev/null | head -n 1) || true
  compose up -d || die "Starting failed. The messages above tell why."
  # A new version of the chat needs a restart of its containers, unless they were just created.
  if [ -n "$bridge" ] && [ "$bridge" = "$(compose ps -q chat-bridge 2>/dev/null | head -n 1)" ] &&
    [ "$CHAT_BEFORE" != "$(chat_state)" ]; then
    say "Restarting the chat for its new version"
    uses_existing_matrix || compose restart chat-synapse || die "Restarting the chat failed. The messages above tell why."
    compose restart chat-bridge || die "Restarting the chat failed. The messages above tell why."
  fi

  for _ in $(seq 1 60); do
    id=$(compose ps -q chat-bridge 2>/dev/null | head -n 1) || true
    state=$([ -z "$id" ] || "$ENGINE" inspect -f '{{.State.Health.Status}}' "$id" 2>/dev/null) || true
    [ "$state" != healthy ] || break
    sleep 3
  done
  [ "$state" = healthy ] || die "The chat did not finish starting. See: $ENGINE compose logs chat-bridge chat-synapse"

  # A new Chat app needs a restart, unless OpenCloud was just started or recreated anyway.
  if [ -n "$running" ] && [ "$running" = "$(compose ps -q opencloud 2>/dev/null | head -n 1)" ] &&
    [ "$WEB_BEFORE" != "$(web_state)" ]; then
    say "Restarting OpenCloud for the new Chat app (about a minute)"
    compose restart opencloud || die "Restarting OpenCloud failed. Run: $ENGINE compose restart opencloud"
    for _ in $(seq 1 60); do
      compose exec -T opencloud opencloud proxy health >/dev/null 2>&1 && break
      sleep 2
    done
  fi

  if uses_existing_matrix; then
    check_existing_matrix
  else
    # the Matrix server takes some seconds to start
    local problem=''
    for _ in $(seq 1 40); do
      if problem=$(matrix_problem); then break; fi
      sleep 3
    done
    [ -z "$problem" ] || die "The chat does not work yet: $problem. See: $ENGINE compose logs chat-bridge chat-synapse"
  fi
}

remove() {
  local files
  files=$(env_get COMPOSE_FILE | tr ':' '\n' | grep -vE '^(chat/|(traefik|external-proxy)/chat\.yml$)' | paste -sd: -)
  say "Removing the chat"
  cp -p .env ".env.backup-$(date +%Y%m%d-%H%M%S)"
  env_set COMPOSE_FILE "$files"
  # takes "Chat" out of the app menu, which OpenCloud reads when it starts
  app_enabled 0
  local running
  running=$(compose ps -q opencloud 2>/dev/null | head -n 1) || true
  compose up -d --remove-orphans
  if [ -n "$running" ] && [ "$running" = "$(compose ps -q opencloud 2>/dev/null | head -n 1)" ]; then
    compose restart opencloud || warn "Restarting OpenCloud failed. Run: $ENGINE compose restart opencloud"
  fi
  [ "$PROXY" != nginx ] || remove_nginx
  say "The chat is removed"
  note "OpenCloud runs as before. Kept, in case you add the chat again: its settings in .env and the"
  note "volumes ${PROJECT}_chat-* with the chats. Keep CHAT_SECRET with them: without it the encrypted"
  note "chats cannot be opened again."
}

main() {
  preflight
  if [ "${1:-}" = --remove ]; then remove; return; fi

  local is_new=''
  if has_file chat/chat.yml; then
    say "Updating the chat of the OpenCloud in $(pwd -P)"
  else
    is_new=1
    say "Adding the team chat to the OpenCloud in $(pwd -P)"
    note "- downloads the chat files into this folder"
    note "- adds its settings to .env (the old one is kept as .env.backup-...)"
    note "- restarts OpenCloud once, for about a minute"
    note "Your files, users and shares stay as they are."
  fi
  yes_no "Continue?" Y || die "Stopped. Nothing was changed."

  ENV_BACKUP=".env.backup-$(date +%Y%m%d-%H%M%S)"
  cp -p .env "$ENV_BACKUP"
  WEB_BEFORE=$(web_state)
  CHAT_BEFORE=$(chat_state)
  get_files
  configure
  check_port
  check_dns
  [ "$PROXY" != nginx ] || setup_nginx
  DB_MOVED=
  move_database
  start

  say "Done: the chat is ready"
  local port
  port=$(env_get TRAEFIK_PORT_HTTPS)
  note "Open https://$(oc_domain)${port:+:$port} and sign in: \"Chat\" is in the app menu."
  if [ -n "$is_new" ]; then
    note "If the app cannot reach the chat and its DNS name is new: your own network may still"
    note "remember that the name did not exist. That passes by itself, usually within an hour."
  fi
  if [ "$PROXY" = other ]; then
    note "Route this domain in your reverse proxy to this server:"
    note "  https://$(env_get CHAT_DOMAIN)${port:+:$port} -> http://127.0.0.1:$(chat_port)"
    note "Allow uploads of 50 MB and requests that stay open for a minute."
  fi
  if [ -n "$DB_MOVED" ]; then
    note "The old database of the chats is kept. When the chat has run well for some days, you can"
    note "remove it: $ENGINE volume rm ${PROJECT}_$DB_VOLUME_OLD"
  fi
  note "Back up CHAT_SECRET of .env together with the chats: their keys are derived from it."
  note "To update later, run the same command again."
}

main "$@"; exit $?
