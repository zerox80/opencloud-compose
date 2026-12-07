# Team chat for OpenCloud Web

Adds the Chat app to OpenCloud Web: chats between people and groups, and teams with channels, with
history, unread counters and presence, and a button that starts a meeting when OpenTalk is
installed. Users need no second login, and nobody is asked for a key or to verify a device.

## Install

In the opencloud-compose folder of your OpenCloud:

```
curl -fsSL https://raw.githubusercontent.com/zerox80/opencloud-compose/chat-integration/chat/install.sh | bash
```

The script asks for the domain of the chat and where the chats are kept (see below), adds the
settings to `.env`, sets up the reverse proxy (Traefik of opencloud-compose, or Nginx on the server
with a certificate of Let's Encrypt) and starts the chat. Run it again to update, and with
`--remove` to take the chat out. With another reverse proxy, route the chat domain to
`127.0.0.1:9320`.

The chat needs one domain, by default `chat.example.com` next to `cloud.example.com`, and no ports
besides 443.

The script works in the original opencloud-compose and in a changed one. It adds only the chat:
the folders `chat`, `config/chat` and `config/opencloud/apps/chat`, the files `traefik/chat.yml`
and `external-proxy/chat.yml`, and two entries in `config/opencloud/csp.yaml` that let the Chat
app reach the chat domain. Your folder stays on its git branch, so `git pull` keeps updating
OpenCloud as before. Should `git pull` ever stop because of `csp.yaml`, run `git stash`,
`git pull` and `git stash pop`.

## What runs

| Service         | What it does                                                                    |
| --------------- | ------------------------------------------------------------------------------- |
| `chat-bridge`   | Signs OpenCloud users in at the Matrix server and passes the requests of the Chat app on to it (`config/chat/bridge.mjs`). The only service that is reachable from outside. |
| `chat-synapse`  | The Matrix server that keeps the chats (`chat/matrix-server.yml`). Closed: no other Matrix servers, no registration, no sign-in with passwords. |
| `chat-postgres` | Its database (PostgreSQL 19), see [The database](#the-database).                 |

The Chat app itself is a web extension of OpenCloud Web (`config/opencloud/apps/chat`).

## A Matrix server of its own, or one you run already

By default the chat gets a new Matrix server that belongs to this OpenCloud only. Nothing else has
to be set up, and nothing outside can reach it.

The chat can also use a Synapse that you run already. Then OpenCloud users get accounts on that
server and can write with the people who are on it, from Element or any other Matrix app. What to
know before choosing this:

- The accounts of OpenCloud users are new ones, named after the id of the user in OpenCloud. An
  account that a person has on the server already is not connected to their OpenCloud account:
  its keys are protected by a recovery key that only the person has, and using it would mean asking
  for that key.
- The server needs a few settings, which you add yourself: the installer shows them and never
  changes that server. They let the bridge sign users in (`jwt_config`) and raise the limit for
  sign-ins (`rc_login`).
- The bridge needs the `registration_shared_secret` of the server, to manage the accounts of
  OpenCloud users, and it must reach `/_synapse/admin` there. Many setups block that path from
  outside: then give the bridge an address inside your network.

## By hand

1. Choose a domain for the chat and point it to the server. The Chat app expects `chat.` in place
   of the first part of the OpenCloud domain. For any other name, tell the app in
   `config/opencloud/apps.yaml`:

   ```yaml
   chat:
     config:
       url: https://messages.example.com
   ```

2. In `.env`:

   ```
   CHAT_DOMAIN=chat.example.com
   CHAT_SECRET=<openssl rand -hex 32>
   CHAT_DB_PASSWORD=<another random value>
   ```

   For a Matrix server of yours, instead of `CHAT_DB_PASSWORD`:

   ```
   CHAT_MATRIX_URL=https://matrix.example.com
   CHAT_MATRIX_REGISTRATION_SECRET=<registration_shared_secret of its homeserver.yaml>
   ```

3. Add the files to `COMPOSE_FILE`:

   - with Traefik: `chat/chat.yml:chat/matrix-server.yml:traefik/chat.yml`
   - behind your own reverse proxy: `chat/chat.yml:chat/matrix-server.yml:external-proxy/chat.yml`,
     and route `CHAT_DOMAIN` to `127.0.0.1:9320` (`CHAT_PORT`). Allow request bodies of 50 MB and
     requests that stay open for a minute (the app waits for news with long requests).
   - for a Matrix server of yours, leave out `chat/matrix-server.yml`.

4. Start: `docker compose up -d`. OpenCloud must be restarted once so that it loads the app and
   allows it to reach the chat domain (`config/opencloud/csp.yaml`).

5. For a Matrix server of yours, add the lines that this prints to its `homeserver.yaml` and
   restart it:

   ```
   docker compose exec chat-bridge node /opt/chat/bridge.mjs --matrix-config
   ```

`https://<CHAT_DOMAIN>/_chat/check` tells whether the Matrix server is ready for the chat.

## "The chat cannot be reached"

The Chat app says this when the browser gets no answer from the chat domain. Right after the
install the cause is often not the server: a network that looked the chat domain up before its DNS
record existed remembers for a while that the name does not exist, typically up to an hour. Then
`https://<CHAT_DOMAIN>/_chat/healthz` does not open in that browser either, while it does from
another network, for example a phone on mobile data. It goes away by itself.

## Teams

Every Space of OpenCloud is a team in the chat. Nothing has to be set up:

- The members of the Space are the members of the team, also those who get the Space through a
  group. Who is added to the Space gets the team, who is taken out loses it. The chat follows when
  a member opens the Chat app, so a change can take a few minutes to arrive.
- A team starts with the channel "General". Who can edit the Space can add channels; everybody in
  the team can read and write in all of them.
- The Space is the folder of the team: the Chat app links to it from the team and its channels.
- A Space that is disabled or deleted takes the team away from its members. The messages stay on
  the Matrix server and come back with a Space that is enabled again.

Channels are not encrypted like the chats between people, so that new members can read what was
written before they came.

On the Matrix server a team is a space with one room per channel. They belong to the account of
the bridge (`@opencloud-chat:…`), which alone puts people in and takes them out. In teams with
more than 500 members the bridge does not do that for everybody at once: there each member gets in
when they open the Chat app.

## Closing and deleting chats

The menu of a chat lets a user put it away. It changes nothing for the other people in the chat:

- **Close chat** takes the chat out of the user's list until somebody writes in it again. "Closed
  chats" at the end of the list puts it back with one click.
- **Delete chat**, for a chat with one person, removes its messages for that user in all their
  browsers. The other person keeps them. When one of the two writes again, the chat is back with
  the new messages only.
- **Leave group** takes the user out of a group chat. The other members keep it.

The channels of a team have no such menu: they come and go with the Space.

Deleting hides the messages from that user for good, but does not erase them: they stay on the
Matrix server, encrypted, because the chat is still the other person's. The Matrix
server keeps what a user has closed and deleted with their account (the account data
`eu.opencloud.chat.put_away` of the room).

## The database

The chats are in PostgreSQL 19 (`chat-postgres`, volume `chat-postgres-19-data`).

A new major version of PostgreSQL cannot read the files of an older one. When an update of the
chat brings one, `chat/install.sh` moves the chats: it stops the chat, starts the new database
next to the old one, copies everything over and checks that it arrived. Only then the chat uses
the new database. When something fails, the chat starts again with its old database, and the next
run of the script tries again.

The old database is only read and stays in its volume, so nothing is lost. A chat that was
installed with PostgreSQL 17 has it in the volume `chat-postgres-data`. When the chat has run well
for some days, you can remove it: `docker volume rm <project>_chat-postgres-data`.

Updating by hand (`git pull`, `docker compose up -d`) does not move the chats. The Matrix server
then finds an empty database, does not start, and says so in its log
(`docker compose logs chat-synapse`): run `chat/install.sh`, which moves them.

## Keep `CHAT_SECRET`

Chats between people are encrypted in the browser, and the Matrix server stores only the encrypted
form. Normally every user would have to keep a recovery key; here that key is derived from
`CHAT_SECRET` for each user, so the app can unlock the chats in every browser without asking. So
this is not end-to-end encryption in the strict sense. It means:

- Whoever has `CHAT_SECRET` and the database can read the chats. Protect it like the database.
- If `CHAT_SECRET` is lost or changed, the existing encrypted messages can no longer be read in
  new browsers. Back it up together with the volumes.
- `CHAT_DOMAIN` is also the name of the new Matrix server and cannot be changed once it has users.

## Sign-in

OpenCloud Web sends the access token of the user to the bridge. The bridge asks OpenCloud who the
user is, creates the chat account on first use and returns a login token that is valid for two
minutes. This works the same with the built-in IDP and with Keycloak, because OpenCloud checks the
token. Accounts are named after the id of the user in OpenCloud, which never changes.

Every chat account also has a password that is derived from `CHAT_SECRET` and that no user ever
sees. The Matrix server asks for it in one case only: when an account has to replace keys that
cannot be opened, for example after a first start that was interrupted. The Chat app gets it from
the bridge then.
