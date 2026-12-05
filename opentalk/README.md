# OpenTalk in OpenCloud

Video meetings by [OpenTalk](https://opentalk.eu), built into OpenCloud Web: a Meetings app, a
meeting button in the top bar, meetings about a file or folder, a call that keeps running while you
work in your files, documents edited together next to the call, and meeting notes and whiteboards
saved to OpenCloud.

This guide adds OpenTalk to an **existing OpenCloud** that runs with opencloud-compose and its
**built-in identity provider** (the default). Users, files and settings stay as they are. Everybody
signs in to meetings with their OpenCloud account. For Keycloak, see [With Keycloak](#with-keycloak).

Tested by adding OpenTalk to a running OpenCloud 9.2.0 with existing users and files, and by removing
it again.

## What you need

- opencloud-compose with Traefik (`traefik/opencloud.yml`), on Docker with Compose v2. For another
  reverse proxy, see [Another reverse proxy](#another-reverse-proxy).
- Three more DNS names for the server, for example `talk.example.com` (meeting app),
  `talk-controller.example.com` (meeting server) and `livekit.example.com` (media server). Traefik
  gets their certificates from Let's Encrypt, as it does for OpenCloud.
- Open ports for the audio and video of calls: TCP 7881 and UDP 50000–50200, besides 443.
- About 200 MB of RAM when nobody is in a call. The media server needs more CPU and RAM for every
  participant.
- The password of the OpenCloud admin, for the first start.

## What changes in your OpenCloud

- New containers: `opentalk-controller`, `opentalk-frontend`, `opentalk-livekit`,
  `opentalk-postgres`, `opentalk-garage` (meeting files), `opentalk-oidc-adapter`, and the one-off
  `opentalk-idp-clients` and `opentalk-opencloud-init`.
- `idp.yaml` in the OpenCloud config directory registers the meeting app as client `OtFrontend` of
  the built-in identity provider, next to the default clients of OpenCloud (web, desktop, Android,
  iOS). If you already have an `idp.yaml`, it is kept. Then add the client `OtFrontend` from
  [`config/opentalk/idp-clients.yaml`](../config/opentalk/idp-clients.yaml) to it yourself.
- The OpenCloud account `opentalk` ("OpenTalk Meetings", no email address) owns the shared folders of
  meetings. The meeting server signs in to OpenCloud with an app token of this account, so app tokens
  are enabled (`PROXY_ENABLE_APP_AUTH`).
- `config/opencloud/csp.yaml` lets OpenCloud Web show the meeting app.
- Invitations in OpenCloud Web find all OpenCloud users. Users who have not used OpenTalk yet are
  invited by their email address, and the invitation becomes theirs when they first sign in. For
  this, OpenTalk accepts invitations to any email address. If guests are allowed in a meeting, such
  an invitation lets the recipient join it as a guest.

## 1. Back up

Stop OpenCloud and back up its config and data. These are the volumes `opencloud-config` and
`opencloud-data`, or the directories in `OC_CONFIG_DIR` and `OC_DATA_DIR` of your `.env`. Named
volumes are prefixed with the project name: `docker volume ls | grep opencloud` lists them.

```bash
docker compose stop
for volume in opencloud-compose_opencloud-config opencloud-compose_opencloud-data; do
  docker run --rm -v "$volume":/volume:ro -v "$PWD":/backup alpine tar czf "/backup/$volume.tar.gz" -C /volume .
done
docker compose start
```

## 2. Get the files

From the branch `opentalk-integration`, if your opencloud-compose is a git checkout:

```bash
git remote add opentalk <URL of the repository with the opentalk-integration branch>
git fetch opentalk
git merge opentalk/opentalk-integration
```

Otherwise, copy these files into your opencloud-compose directory:

| File | |
| --- | --- |
| `opentalk/opentalk.yml`, `opentalk/builtin-idp.yml`, `opentalk/frontend-source.yml` | the meeting containers |
| `traefik/opentalk.yml` | their routes |
| `config/opentalk/` | their settings and scripts |
| `config/opencloud/csp.yaml` | one more line under `frame-src`; merge it if you changed the file |
| `docker-compose.yml` | `TRAEFIK_PORT_HTTPS` for `csp.yaml`; merge it if you changed the file |

Not for servers: `opentalk/dev-ca.yml` and `opentalk/dev-certs.sh` (local testing only),
`opentalk/keycloak.yml` (Keycloak only).

### The Meetings app of OpenCloud Web

Build it from the branch `opentalk-integration` of web-extensions and copy it to the apps directory
of OpenCloud (`config/opencloud/apps`, or `OC_APPS_DIR` in your `.env`):

```bash
cd web-extensions
pnpm install
pnpm --filter opentalk build
cp -r packages/web-app-opentalk/dist <opencloud-compose>/config/opencloud/apps/opentalk
```

### The meeting app

`opentalk/frontend-source.yml` builds the OpenTalk web frontend from the branch
`opentalk-integration` of its fork. This version signs users in to meetings that are shown inside
OpenCloud, and tells OpenCloud when they leave. The official image would show a guest lobby with a
"Sign in" link instead.

`docker compose up` builds it from `OPENTALK_FRONTEND_SOURCE` (step 3), a checkout or a git URL.
The build takes a few minutes. On a small server, build it elsewhere and copy the image:

```bash
docker compose build opentalk-frontend
docker save localhost/opentalk-web-frontend:opencloud | ssh <server> docker load
```

## 3. Configure

Add the OpenTalk files to the end of `COMPOSE_FILE` in your `.env`, and add the settings below. Keep
your current files at the front. For example, with Euro-Office:

```bash
COMPOSE_FILE=docker-compose.yml:weboffice/euro-office.yml:traefik/opencloud.yml:traefik/euro-office.yml:opentalk/opentalk.yml:opentalk/builtin-idp.yml:opentalk/frontend-source.yml:traefik/opentalk.yml

OPENTALK_DOMAIN=talk.example.com
OPENTALK_CONTROLLER_DOMAIN=talk-controller.example.com
OPENTALK_LIVEKIT_DOMAIN=livekit.example.com
# the public IP address of the server, which clients send audio and video to
OPENTALK_LIVEKIT_NODE_IP=203.0.113.10
# checkout or git URL of the OpenTalk web frontend fork, branch opentalk-integration
OPENTALK_FRONTEND_SOURCE=../web-frontend
# only for the first start: creates the account "opentalk" in OpenCloud
OPENTALK_OPENCLOUD_ADMIN_PASSWORD=<password of the OpenCloud admin>
```

Then create the secrets. Set them all **before the first start**: the database and the meeting file
storage keep the first values.

```bash
cat >> .env <<EOF
OPENTALK_OPENCLOUD_PASSWORD=Ot-$(openssl rand -hex 16)-x1A
OPENTALK_OIDC_ADAPTER_SECRET=$(openssl rand -hex 32)
OPENTALK_DB_PASSWORD=$(openssl rand -hex 24)
OPENTALK_SIGNALING_SALT=$(openssl rand -hex 32)
OPENTALK_SERVICE_API_SECRET=$(openssl rand -hex 32)
OPENTALK_LIVEKIT_API_SECRET=$(openssl rand -hex 32)
OPENTALK_GARAGE_RPC_SECRET=$(openssl rand -hex 32)
OPENTALK_S3_ACCESS_KEY=GK$(openssl rand -hex 12)
OPENTALK_S3_SECRET_KEY=$(openssl rand -hex 32)
EOF
```

`OPENTALK_OPENCLOUD_PASSWORD` must meet the password policy of OpenCloud. By default this means
upper and lower case letters, a digit and a special character, which the pattern above has.

If the admin account of OpenCloud is not called `admin`, set `OPENTALK_OPENCLOUD_ADMIN_USER`.

If the meeting app's domain is not your OpenCloud domain with `talk` as its first label (as
`talk.example.com` is for `cloud.example.com`), tell the Meetings app in
`config/opencloud/apps.yaml`:

```yaml
opentalk:
  config:
    frontendUrl: https://meet.example.com
```

## 4. Start

```bash
docker compose up -d
docker compose logs opentalk-idp-clients opentalk-opencloud-init
```

OpenCloud restarts once. The log shows `registered OpenTalk (...) in /etc/opencloud/idp.yaml` and
`app token of opentalk stored`. Sign in to OpenCloud: the app switcher has a **Meetings** app and the
top bar has a meeting button. Start a meeting, then invite somebody from the meeting.

Then remove `OPENTALK_OPENCLOUD_ADMIN_PASSWORD` from `.env`. The app token of the account `opentalk`
lasts a year (`OPENTALK_OPENCLOUD_TOKEN_EXPIRY`), and `opentalk-opencloud-init` renews it with the
password of that account.

## Optional

**Meeting notes**: an Etherpad that everybody in the meeting writes in, and that can be saved as PDF.
Add `opentalk/meeting-notes.yml:traefik/opentalk-meeting-notes.yml` to `COMPOSE_FILE`, a DNS name
`OPENTALK_PAD_DOMAIN` (for example `pad.example.com`) and `OPENTALK_PAD_API_KEY=$(openssl rand -hex 32)`.
The image is 1.6 GB, as it converts notes with LibreOffice.

**Documents in meetings**: the Documents pane of a meeting opens files in the office app of your
OpenCloud. Tested with Euro-Office (`weboffice/euro-office.yml`).

## Updating

Update OpenCloud as before: `docker compose pull && docker compose up -d`. The OpenTalk files leave
the OpenCloud image alone. The Meetings app is built for OpenCloud 9.2.0. After an OpenCloud update,
check that it still appears, and rebuild it if needed.

The OpenTalk images are pinned in `opentalk/opentalk.yml` (`OPENTALK_*_DOCKER_TAG`).

## Removing

Remove the OpenTalk files from `COMPOSE_FILE`, then:

```bash
docker compose up -d --remove-orphans
```

OpenCloud keeps working with its users and files. Left over:

- `idp.yaml`, which does no harm. To delete it:

  ```bash
  docker compose exec opencloud rm /etc/opencloud/idp.yaml && docker compose restart opencloud
  ```

- the account `opentalk` and its meeting folders;
- the volumes `opentalk-postgres-data`, `opentalk-garage-data` and `opentalk-secrets`.

## Another reverse proxy

The files set up Traefik. With another proxy, it needs these routes, with websockets:

| Domain | Target |
| --- | --- |
| `OPENTALK_DOMAIN` | `opentalk-frontend:8080` |
| `OPENTALK_CONTROLLER_DOMAIN` | `opentalk-controller:11311` |
| `OPENTALK_LIVEKIT_DOMAIN` | `opentalk-livekit:7880` |
| OpenCloud domain, path `/opentalk-api/` | `opentalk-controller:11311`, without the `/opentalk-api` prefix |

## With Keycloak

With Keycloak as identity provider (`idm/ldap-keycloak.yml`), use `opentalk/keycloak.yml` instead of
`opentalk/builtin-idp.yml`. `opentalk-keycloak-init` then registers OpenTalk in the `openCloud`
realm, and invitations find all users of the realm.

## How it works

OpenTalk and OpenCloud share the built-in identity provider of OpenCloud. A user who is signed in to
OpenCloud is also signed in to the meeting app. The meeting server accepts the tokens of OpenCloud
Web, so the Meetings app calls the OpenTalk API with the user's OpenCloud session. Traefik serves
that API under `/opentalk-api/` of the OpenCloud domain.

The OpenTalk meeting server checks tokens by token introspection, which the built-in identity
provider does not offer. `opentalk-oidc-adapter`
([`config/opentalk/oidc-adapter.mjs`](../config/opentalk/oidc-adapter.mjs)) fills this gap. It serves
the identity provider's settings with an introspection endpoint added, and checks each token by
asking the identity provider for the user it belongs to. The adapter is reachable only on the
container network and answers only the meeting server. The OpenTalk images stay the official ones.
