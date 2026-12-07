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
# It sets up the reverse proxy for the OpenTalk domains: the Traefik of opencloud-compose, or Nginx on
# the server with certificates of Let's Encrypt (certbot). With another proxy, it tells you what to
# route.
#
# It asks only what it cannot work out itself. With OPENTALK_YES=1, or without a terminal, it asks
# nothing and takes the defaults; the OpenCloud admin password then comes from
# OPENTALK_OPENCLOUD_ADMIN_PASSWORD or from INITIAL_ADMIN_PASSWORD in .env.
#
# For testing: OPENTALK_REPO and OPENTALK_BRANCH name another source (a URL or a local git
# repository), OPENTALK_COMPOSE_EXTRA adds more compose files after the OpenTalk ones, separated by
# colons, e.g. opentalk/dev-ca.yml, and OPENTALK_NGINX_CERT and OPENTALK_NGINX_KEY give Nginx a
# certificate instead of getting one from Let's Encrypt.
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
ipv4s_of() { getent ahostsv4 "$1" 2>/dev/null | awk '{ print $1 }' | sort -u || true; }
# the addresses of this server: of its network interfaces, and the one set for audio and video
own_ips() {
  ip -4 -o addr show scope global 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print $4 }' || true
  env_get OPENTALK_LIVEKIT_NODE_IP
}
# OpenCloud reads the apps in config/opencloud/apps only when it starts
apps_state() { { find config/opencloud/apps -type f -exec cksum {} + 2>/dev/null || true; } | sort | cksum; }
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
  # the reverse proxy in front of OpenCloud
  if has_file traefik/opencloud.yml; then PROXY=traefik
  elif command -v nginx >/dev/null 2>&1 && [ -d /etc/nginx ]; then PROXY=nginx
  else PROXY=other; fi
  [ "$PROXY" != nginx ] || [ "$(id -u)" = 0 ] ||
    die "OpenTalk sets up the Nginx of this server, which needs root. Run the command with sudo in front of bash: ... | sudo bash"
  ! has_file idm/external-idp.yml ||
    die "OpenTalk works with the built-in sign-in of OpenCloud and with Keycloak (idm/ldap-keycloak.yml), not with an external identity provider yet."
  if has_file idm/ldap-keycloak.yml; then IDP_FILE=opentalk/keycloak.yml; else IDP_FILE=opentalk/builtin-idp.yml; fi

  PROJECT=$(compose config 2>/dev/null | sed -n 's/^name: //p' | head -n 1) || true
  [ -n "$PROJECT" ] || die "docker compose config fails in this folder. Fix that first: OpenCloud would not start either."
}

STASH_MESSAGE="your changes, saved by opentalk/install.sh"
get_files_git() {
  say "Getting OpenTalk ($REPO, $BRANCH)"
  if g remote get-url opentalk >/dev/null 2>&1; then g remote set-url opentalk "$REPO"
  else g remote add opentalk "$REPO"; fi
  [ "$(g rev-parse --is-shallow-repository)" != true ] || g fetch -q --unshallow || true
  g fetch -q opentalk "$BRANCH" || die "Cannot download $REPO."
  local target="opentalk/$BRANCH" stashed='' kept f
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
  # Files you added yourself that opencloud-compose has by now too, e.g. weboffice/euro-office.yml:
  # set aside for the switch, then put back as they were.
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
      die "Switching to OpenTalk failed (messages above). Nothing was changed."
    fi
    g branch -q --set-upstream-to="$target" "$BRANCH"
  elif ! g -c user.name="opentalk/install.sh" -c user.email="install@opentalk.invalid" \
    merge -q --no-edit "$target" >/dev/null; then
    g merge --abort || true
    put_back
    [ -z "$stashed" ] || g stash pop -q || true
    die "Your opencloud-compose has changes that clash with OpenTalk. Nothing was changed. See opentalk/README.md to add OpenTalk by hand."
  fi
  if [ -n "$stashed" ] && ! g stash pop -q 2>/dev/null; then
    g reset -q --hard HEAD
    warn "Your own changes to files of opencloud-compose clash with OpenTalk's. They are saved: git stash list"
  fi
  put_back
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
  cp "$tmp/external-proxy/opentalk.yml" "$tmp/external-proxy/opentalk-meeting-notes.yml" external-proxy/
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
  if ! grep -q 'OPENTALK_CONTROLLER_DOMAIN' config/opencloud/csp.yaml; then
    awk '{ print }
      /^[[:space:]]*connect-src:/ && !done {
        print "    # the OpenTalk API, for the Meetings app"
        print "    - '\''https://${OPENTALK_CONTROLLER_DOMAIN|talk-controller.opencloud.test}${TRAEFIK_PORT_HTTPS}/'\''"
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
  local oc_domain base talk controller livekit ip files extra f proxy_dir port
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
    # the Meetings app guesses talk. and talk-controller.<domain of OpenCloud without its first label>
    if { [ "$talk" != "talk.$base" ] || [ "$controller" != "talk-controller.$base" ]; } &&
      ! grep -q '^opentalk:' config/opencloud/apps.yaml; then
      port=$(env_get TRAEFIK_PORT_HTTPS)
      printf 'opentalk:\n  config:\n    frontendUrl: https://%s\n    apiUrl: https://%s\n' \
        "$talk${port:+:$port}" "$controller${port:+:$port}" >>config/opencloud/apps.yaml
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

  proxy_dir=external-proxy
  [ "$PROXY" != traefik ] || proxy_dir=traefik
  files=(opentalk/opentalk.yml "$IDP_FILE" "$proxy_dir/opentalk.yml")
  if [ -n "$(env_get OPENTALK_PAD_DOMAIN)" ]; then
    env_default OPENTALK_PAD_API_KEY "$(hex 32)"
    files+=(opentalk/meeting-notes.yml "$proxy_dir/opentalk-meeting-notes.yml")
  fi
  IFS=: read -r -a extra <<<"${OPENTALK_COMPOSE_EXTRA:-}"
  for f in "${files[@]}" "${extra[@]}"; do
    [ -z "$f" ] || has_file "$f" || env_set COMPOSE_FILE "$(env_get COMPOSE_FILE):$f"
  done

  OC_DOMAIN_IP=$(ipv4_of "$oc_domain")
}

check_dns() {
  local domain ip ips found server missing=()
  # Behind a CDN the OpenCloud domain has the addresses of the CDN, not the one of this server. So a
  # name is right when it points to either of them.
  server=" $(ipv4s_of "$(env_get OC_DOMAIN)" | tr '\n' ' ') $(own_ips | tr '\n' ' ') "
  for domain in "$(env_get OPENTALK_DOMAIN)" "$(env_get OPENTALK_CONTROLLER_DOMAIN)" \
    "$(env_get OPENTALK_LIVEKIT_DOMAIN)" "$(env_get OPENTALK_PAD_DOMAIN)"; do
    [ -n "$domain" ] || continue
    ips=$(ipv4s_of "$domain")
    found=
    # an OpenCloud domain without an address, e.g. in a test setup: any address will do
    [ -z "$ips" ] || [ -n "$OC_DOMAIN_IP" ] || found=1
    for ip in $ips; do
      case "$server" in *" $ip "*) found=1 ;; esac
    done
    [ -n "$found" ] || missing+=("$domain")
  done
  [ ${#missing[@]} -gt 0 ] || return 0
  ip=$(env_get OPENTALK_LIVEKIT_NODE_IP); ip=${ip:-$OC_DOMAIN_IP}
  say "DNS records missing"
  note "Point these names to this server${ip:+ ($ip)}:"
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

# stops when another program or container uses a port that OpenTalk needs
check_ports() {
  command -v ss >/dev/null 2>&1 || return 0
  # a running OpenTalk holds them itself
  [ -z "$(compose ps -q opentalk-livekit 2>/dev/null)" ] || return 0
  local tcp udp_start udp_end port ports=() taken=()
  tcp=$(env_get OPENTALK_LIVEKIT_TCP_PORT); ports=("${tcp:-7881}")
  udp_start=$(env_get OPENTALK_LIVEKIT_UDP_PORT_START); udp_start=${udp_start:-50000}
  udp_end=$(env_get OPENTALK_LIVEKIT_UDP_PORT_END); udp_end=${udp_end:-50200}
  # the local ports Nginx or another proxy forwards to
  [ "$PROXY" = traefik ] || while read -r _ port; do ports+=("$port"); done < <(routes)
  for port in "${ports[@]}"; do
    if grep -q . < <(ss -Htln "sport = :$port" 2>/dev/null); then taken+=("$port/tcp"); fi
  done
  if ss -Huln 2>/dev/null | awk -v a="$udp_start" -v b="$udp_end" \
    '{ n = split($4, x, ":"); p = x[n] + 0 } p >= a && p <= b { found = 1 } END { exit !found }'; then
    taken+=("$udp_start-$udp_end/udp")
  fi
  [ ${#taken[@]} -gt 0 ] || return 0
  cp -p "$ENV_BACKUP" .env
  warn "OpenTalk needs ports that something else on this server uses: ${taken[*]}"
  "$ENGINE" ps --format '{{.Names}}: {{.Ports}}' 2>/dev/null |
    grep -E "(:|-)($(printf '%s|' "${taken[@]%%[/-]*}" | sed 's/|$//'))\b" | sed 's/^/      /' >&2 || true
  die "Stop that, or set other ports in .env (OPENTALK_LIVEKIT_TCP_PORT, OPENTALK_LIVEKIT_UDP_PORT_START and _END), then run this again. OpenCloud runs as before."
}

# OpenTalk domains and the local ports their containers listen on (external-proxy/opentalk*.yml)
routes() {
  local pad
  printf '%s %s\n' "$(env_get OPENTALK_DOMAIN)" "$(env_get OPENTALK_FRONTEND_PORT)" \
    "$(env_get OPENTALK_CONTROLLER_DOMAIN)" "$(env_get OPENTALK_CONTROLLER_PORT)" \
    "$(env_get OPENTALK_LIVEKIT_DOMAIN)" "$(env_get OPENTALK_LIVEKIT_PORT)" |
    awk 'NR == 1 && $2 == "" { $2 = 9310 } NR == 2 && $2 == "" { $2 = 9311 } NR == 3 && $2 == "" { $2 = 9312 } { print }'
  pad=$(env_get OPENTALK_PAD_DOMAIN)
  [ -z "$pad" ] || printf '%s %s\n' "$pad" "$(p=$(env_get OPENTALK_PAD_PORT); echo "${p:-9313}")"
}

NGINX_MARKER="# Written by opentalk/install.sh"
NGINX_ACME=/var/lib/opentalk/acme
nginx_paths() {
  if [ -d /etc/nginx/sites-enabled ] && grep -qs 'sites-enabled' /etc/nginx/nginx.conf; then
    NGINX_SITE=/etc/nginx/sites-available/opentalk.conf NGINX_LINK=/etc/nginx/sites-enabled/opentalk.conf
  else
    NGINX_SITE=/etc/nginx/conf.d/opentalk.conf NGINX_LINK=
  fi
}

# the server blocks of the OpenTalk domains: port 80 only, or with HTTPS when given a certificate
nginx_config() {
  local cert=${1:-} key=${2:-} v6='' h2='' h2old='' version domain port
  # listen on IPv6 and use HTTP/2 like the rest of the Nginx config
  if grep -qE '^[[:space:]]*listen[[:space:]]+\[::\]' < <(nginx -T 2>/dev/null); then v6=1; fi
  version=$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9][0-9.]*\).*|\1|p')
  if [ "$(printf '%s\n' 1.25.1 "$version" | sort -V | head -n 1)" = 1.25.1 ]; then h2=1; else h2old=1; fi

  cat <<EOF
$NGINX_MARKER for the OpenTalk video meetings of the OpenCloud in
# $(pwd -P)
# Running it again overwrites this file, and --remove deletes it.

map \$http_upgrade \$opentalk_connection_upgrade {
    default upgrade;
    '' close;
}
EOF
  while read -r domain port; do
    cat <<EOF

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
    [ -n "$cert" ] || continue
    cat <<EOF

server {
    listen 443 ssl${h2old:+ http2};
${v6:+    listen [::]:443 ssl${h2old:+ http2};
}${h2:+    http2 on;
}    server_name $domain;
    ssl_certificate $cert;
    ssl_certificate_key $key;
    add_header Strict-Transport-Security "max-age=31536000" always;
    client_max_body_size 100m;

    location / {
        proxy_pass http://127.0.0.1:$port;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$opentalk_connection_upgrade;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
    }
}
EOF
  done < <(routes)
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
    die "Nginx does not accept the OpenTalk config (messages above). Nginx was not changed."
  fi
  nginx_reload || die "Reloading Nginx failed. Check: nginx -t; systemctl status nginx"
}

# Let's Encrypt certificate for the OpenTalk domains, renewed by certbot. Prints nothing; sets CERT
# and KEY.
nginx_certificate() {
  local domain args=() issue=''
  if [ -n "${OPENTALK_NGINX_CERT:-}" ]; then
    CERT=$OPENTALK_NGINX_CERT KEY=${OPENTALK_NGINX_KEY:?OPENTALK_NGINX_KEY is missing}
    return 0
  fi
  CERT=/etc/letsencrypt/live/opentalk/fullchain.pem KEY=/etc/letsencrypt/live/opentalk/privkey.pem
  while read -r domain _; do
    args+=(-d "$domain")
    [ -f "$CERT" ] && grep -qE "DNS:$domain(,|\$)" < <(openssl x509 -noout -ext subjectAltName -in "$CERT" 2>/dev/null) ||
      issue=1
  done < <(routes)
  [ -n "$issue" ] || return 0

  say "Getting certificates for the OpenTalk domains (Let's Encrypt)"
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
    certbot certonly --webroot -w "$NGINX_ACME" --cert-name opentalk "${args[@]}" \
      --keep-until-expiring --deploy-hook 'nginx -s reload' </dev/tty >&2
  else
    certbot certonly --non-interactive --webroot -w "$NGINX_ACME" --cert-name opentalk "${args[@]}" \
      --keep-until-expiring --deploy-hook 'nginx -s reload' </dev/null >&2
  fi
}

# "domain file" for each OpenTalk domain that another Nginx config file serves
nginx_taken() {
  nginx -T 2>/dev/null | awk -v own="$NGINX_SITE" -v link="$NGINX_LINK" \
    -v domains="$(routes | awk '{ print $1 }' | paste -sd' ' -)" '
    BEGIN { n = split(domains, d, " ") }
    /^# configuration file / { file = $4; sub(/:$/, "", file); next }
    file != own && file != link && $1 == "server_name" {
      for (i = 2; i <= NF && $i !~ /^#/; i++) {
        name = $i; sub(/;.*/, "", name)
        for (j = 1; j <= n; j++) if (name == d[j]) print d[j], file
      }
    }' | sort -u
}

setup_nginx() {
  local taken domain file
  nginx_paths
  if [ -f "$NGINX_SITE" ] && ! grep -qF "$NGINX_MARKER" "$NGINX_SITE"; then
    die "$NGINX_SITE exists and was not written by OpenTalk. Rename it, then run this again."
  fi
  taken=$(nginx_taken)
  if [ -n "$taken" ]; then
    cp -p "$ENV_BACKUP" .env
    warn "Other sites of your Nginx use domain names that OpenTalk needs:"
    while read -r domain file; do note "  $domain in $file"; done <<<"$taken"
    die "Disable those sites, or use other domain names for OpenTalk, then run this again. OpenCloud runs as before."
  fi
  say "Setting up Nginx for the OpenTalk domains ($NGINX_SITE)"
  if ! nginx_certificate; then
    cp -p "$ENV_BACKUP" .env
    warn "No certificates for the OpenTalk domains. Do their DNS records point to this server, and is"
    warn "port 80 open? OpenTalk was not started, OpenCloud runs as before."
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
  if command -v certbot >/dev/null 2>&1 && [ -d /etc/letsencrypt/live/opentalk ]; then
    certbot delete --non-interactive --cert-name opentalk >/dev/null 2>&1 || true
  fi
  note "Removed the Nginx config of OpenTalk and its certificate."
}

start() {
  say "Downloading and starting (the first time takes a few minutes)"
  compose pull --quiet --ignore-buildable 2>/dev/null || compose pull --quiet || true
  local running
  running=$(compose ps -q opencloud 2>/dev/null | head -n 1) || true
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
  # A new Meetings app needs a restart, unless OpenCloud was just started or recreated anyway.
  if [ -n "$running" ] && [ "$running" = "$(compose ps -q opencloud 2>/dev/null | head -n 1)" ] &&
    [ "$APPS_BEFORE" != "$(apps_state)" ]; then
    say "Restarting OpenCloud for the new Meetings app (about a minute)"
    compose restart opencloud || die "Restarting OpenCloud failed. Run: $ENGINE compose restart opencloud"
    for _ in $(seq 1 60); do
      compose exec -T opencloud opencloud proxy health >/dev/null 2>&1 && return
      sleep 2
    done
    warn "OpenCloud is still starting. See: $ENGINE compose logs opencloud"
  fi
}

remove() {
  local files
  files=$(env_get COMPOSE_FILE | tr ':' '\n' | grep -vE '^(opentalk/|(traefik|external-proxy)/opentalk)' | paste -sd: -)
  say "Removing OpenTalk"
  compose exec -T opencloud sh -c \
    'f=/etc/opencloud/idp.yaml; ! grep -q "^# Written by opentalk-idp-clients" "$f" 2>/dev/null || rm -f "$f"' || true
  cp -p .env ".env.backup-$(date +%Y%m%d-%H%M%S)"
  env_set COMPOSE_FILE "$files"
  compose up -d --remove-orphans
  [ "$PROXY" != nginx ] || remove_nginx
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

  ENV_BACKUP=".env.backup-$(date +%Y%m%d-%H%M%S)"
  cp -p .env "$ENV_BACKUP"
  APPS_BEFORE=$(apps_state)
  get_files
  configure
  check_ports
  check_dns
  admin_login
  [ "$PROXY" != nginx ] || setup_nginx
  start

  say "Done: OpenTalk is ready"
  local port domain
  port=$(env_get TRAEFIK_PORT_HTTPS)
  note "Open https://$(env_get OC_DOMAIN)${port:+:$port} and sign in: \"Meetings\" is in the app menu, and the"
  note "meeting button in the top bar starts a meeting."
  if [ "$PROXY" = other ]; then
    note "Route these domains in your reverse proxy to this server, with websockets:"
    while read -r domain port; do note "  https://$domain -> http://127.0.0.1:$port"; done < <(routes)
  fi
  note "Audio and video need $(media_ports) open to this server, besides 443: check the"
  note "firewall of your hosting provider or the port forwarding of your router."
  note "To update later, run the same command again."
}

main "$@"; exit $?
