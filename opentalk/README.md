# OpenTalk in OpenCloud

Video meetings by [OpenTalk](https://opentalk.eu), built into OpenCloud Web. You get:
- a Meetings app, and a meeting button in the top bar;
- meetings about a file or folder;
- a call that keeps running while you work in your files;
- documents edited together next to the call;
- meeting notes saved to OpenCloud.

Everybody signs in with their OpenCloud account. Your files, users and shares stay as they are.

## Install

You need:

- **OpenCloud installed with opencloud-compose**, with its built-in sign-in (the default) or with
  Keycloak. It may run behind the Traefik of opencloud-compose or behind Nginx on the server, also
  with HTTP/3 ([opencloud-h3-setup](https://github.com/zerox80/opencloud-h3-setup)).
- **Three more domain names** pointing to your server, like the one of your OpenCloud. For
  `cloud.example.com` these are `talk.example.com`, `talk-controller.example.com` and
  `livekit.example.com`. The installer shows you the names before it changes anything.
- **Two ports open for audio and video**, besides 443: 7881/tcp and 50000–50200/udp. Open them in
  the firewall of your hosting provider, or in the port forwarding of your router.

Go to the folder of your OpenCloud, the one with `docker-compose.yml` and `.env`. For example:

```bash
cd /opt/opencloud-compose
```

Then run:

```bash
curl -fsSL https://raw.githubusercontent.com/zerox80/opencloud-compose/opentalk-integration/opentalk/install.sh | bash
```

It asks three things:
- whether the domain names are right;
- whether you also want shared meeting notes;
- the password of the OpenCloud admin. It needs the password once, to create the account
  `opentalk`, and does not save it.

Then it starts everything. OpenCloud restarts once, for about a minute. Then sign in to OpenCloud:
**Meetings** is in the app menu.

If you use `sudo` for docker commands, or OpenCloud runs behind Nginx, write `sudo bash` instead of
`bash` at the end.

**With Nginx** the installer also gets the certificates for the three domains from Let's Encrypt.
The first time, certbot may ask for your email address and to agree to the terms of Let's Encrypt.
Port 80 must be open for that, as for the certificate of your OpenCloud.

## Update

Run the same command again. It brings OpenCloud and OpenTalk up to the newest version that was
tested together, and keeps your settings. Your `.env` is copied to `.env.backup-<date>` first.

## Remove

```bash
bash opentalk/install.sh --remove
```

OpenCloud runs as before. The meetings data stays on disk, in case you add OpenTalk again. With
Nginx, use `sudo bash`: it also removes the Nginx config and the certificate of OpenTalk.

## What the installer changes

- **Files:** if your opencloud-compose folder is a git checkout, it switches it to the branch
  `opentalk-integration` of [zerox80/opencloud-compose](https://github.com/zerox80/opencloud-compose).
  That branch is opencloud-compose plus OpenTalk. Changes of your own to files of opencloud-compose
  are kept. Otherwise it copies the OpenTalk files into the folder.
- **`.env`:** it adds the OpenTalk files to `COMPOSE_FILE`, the domain names and random secrets.
- **Reverse proxy:** with the Traefik of opencloud-compose, nothing to do. With Nginx, it adds
  one file, `/etc/nginx/sites-available/opentalk.conf` (or `/etc/nginx/conf.d/opentalk.conf`), for
  the three domains, and a certificate `opentalk` that certbot renews. Your other Nginx sites and
  the HTTP/3 setup stay as they are. With another proxy, it shows what you need to route.
- **Containers:** it adds new ones next to OpenCloud: `opentalk-controller`, `opentalk-frontend`,
  `opentalk-livekit`, `opentalk-postgres`, `opentalk-garage` and `opentalk-oidc-adapter`.
- **Sign-in:** `idp.yaml` in the OpenCloud config registers the meeting app with the sign-in of
  OpenCloud.
- **OpenCloud account:** a new account `opentalk` ("OpenTalk Meetings") holds the shared folders of
  meetings.
- **Invitations:** invitations find all OpenCloud users. Users who have not used OpenTalk yet are
  invited by email address, and the invitation becomes theirs when they first sign in. With the
  built-in identity provider this needs the email addresses of the users, so
  `opentalk/builtin-idp.yml` sets `OC_SHOW_USER_EMAIL_IN_RESULTS`: the user search of OpenCloud
  then shows email addresses to all users, not only to admins.

## Setting it up by hand

What the installer does, for those who want to do it themselves. Start from the branch
`opentalk-integration` of [zerox80/opencloud-compose](https://github.com/zerox80/opencloud-compose).
It has everything, including the prebuilt Meetings app (`config/opencloud/apps/opentalk`).

1. Add the OpenTalk files to `COMPOSE_FILE` in `.env`:
   `opentalk/opentalk.yml:opentalk/builtin-idp.yml:traefik/opentalk.yml`. With Keycloak
   (`idm/ldap-keycloak.yml`), use `opentalk/keycloak.yml` instead of `opentalk/builtin-idp.yml`.
   With a reverse proxy of your own, use `external-proxy/opentalk.yml` instead of
   `traefik/opentalk.yml` (see below).
2. Set the domains: `OPENTALK_DOMAIN`, `OPENTALK_CONTROLLER_DOMAIN`, `OPENTALK_LIVEKIT_DOMAIN`.
3. Set the media address. Use `OPENTALK_LIVEKIT_NODE_IP`, the public IP address of the server, or
   `OPENTALK_LIVEKIT_USE_EXTERNAL_IP=true`.
4. Set the secrets before the first start, since the database and the storage keep the first values:
   - `OPENTALK_OPENCLOUD_PASSWORD`, which must meet the OpenCloud password policy;
   - `OPENTALK_DB_PASSWORD`, `OPENTALK_SIGNALING_SALT`, `OPENTALK_SERVICE_API_SECRET`,
     `OPENTALK_LIVEKIT_API_SECRET`, `OPENTALK_OIDC_ADAPTER_SECRET`, each `openssl rand -hex 32`;
   - `OPENTALK_GARAGE_RPC_SECRET` and `OPENTALK_S3_SECRET_KEY`, 64 hex characters each;
   - `OPENTALK_S3_ACCESS_KEY`, `GK` followed by 24 hex characters.
5. For the first start, set `OPENTALK_OPENCLOUD_ADMIN_PASSWORD` to the OpenCloud admin password,
   and `OPENTALK_OPENCLOUD_ADMIN_USER` if the admin is not `admin`. Then run
   `docker compose up -d`, and remove the password afterwards.

Meeting notes are `opentalk/meeting-notes.yml:traefik/opentalk-meeting-notes.yml` (or
`external-proxy/opentalk-meeting-notes.yml`), with `OPENTALK_PAD_DOMAIN` and `OPENTALK_PAD_API_KEY`.

If the meeting domains are not `talk.` and `talk-controller.` plus your OpenCloud domain without its
first label, tell the Meetings app in `config/opencloud/apps.yaml`:

```yaml
opentalk:
  config:
    frontendUrl: https://meet.example.com
    apiUrl: https://meet-api.example.com
```

### Another reverse proxy

The installer sets up the Traefik of opencloud-compose or Nginx on the server. With another proxy,
add `external-proxy/opentalk.yml` to `COMPOSE_FILE` and route these domains, with websockets:

| Domain | Target |
| --- | --- |
| `OPENTALK_DOMAIN` | `127.0.0.1:9310` (`OPENTALK_FRONTEND_PORT`) |
| `OPENTALK_CONTROLLER_DOMAIN` | `127.0.0.1:9311` (`OPENTALK_CONTROLLER_PORT`) |
| `OPENTALK_LIVEKIT_DOMAIN` | `127.0.0.1:9312` (`OPENTALK_LIVEKIT_PORT`) |
| `OPENTALK_PAD_DOMAIN`, for meeting notes | `127.0.0.1:9313` (`OPENTALK_PAD_PORT`) |

The OpenCloud domain needs nothing new.

## How it works

OpenTalk uses the sign-in of OpenCloud, so a user signed in to OpenCloud is signed in to meetings
too. The Meetings app calls the OpenTalk API on its own domain (`OPENTALK_CONTROLLER_DOMAIN`) with the
user's OpenCloud session; the OpenTalk server allows that for the OpenCloud domain. So the OpenCloud
domain itself is not changed, and HTTP/3 setups for it keep working.

The OpenTalk server checks sign-ins by token introspection, which the built-in sign-in of OpenCloud
does not offer. `opentalk-oidc-adapter` ([`config/opentalk/oidc-adapter.mjs`](../config/opentalk/oidc-adapter.mjs))
adds it: it asks OpenCloud which user a token belongs to. It is reachable only inside the container
network.

The meeting app is the OpenTalk web frontend with two changes for OpenCloud, from
[zerox80/opentalk-web-frontend](https://github.com/zerox80/opentalk-web-frontend). It signs the
OpenCloud user in without the guest lobby, and it tells OpenCloud when the user leaves. All other
images are the official OpenTalk ones.
