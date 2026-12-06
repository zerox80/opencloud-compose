#!/usr/bin/env python3
"""Writes the configuration of the Matrix server behind the Chat app of OpenCloud Web, then starts it.

Everything comes from the environment (see chat/chat.yml), so there is no configuration file to
edit. The secrets Synapse needs are derived from CHAT_SECRET; config/chat/bridge.mjs derives the
same ones.
"""
import hashlib
import hmac
import json
import os
import subprocess
import sys

DATA = "/data"
SYNAPSE_UID = 991


def derived(purpose: str) -> str:
    secret = os.environ["CHAT_SECRET"]
    if len(secret) < 32:
        sys.exit("CHAT_SECRET must have at least 32 characters")
    return hmac.new(secret.encode(), purpose.encode(), hashlib.sha256).hexdigest()


def write(name: str, content: dict) -> str:
    # YAML is a superset of JSON, so Synapse reads this as it is
    path = os.path.join(DATA, name)
    with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump(content, f, indent=2)
    os.chown(path, SYNAPSE_UID, SYNAPSE_UID)
    return path


# people behind one office address sign in and write together, so the limits per address are wide
wide = {"per_second": 20, "burst_count": 200}

log_config = write(
    "log.config",
    {
        "version": 1,
        "formatters": {"plain": {"format": "%(asctime)s %(levelname)s %(name)s: %(message)s"}},
        "handlers": {"console": {"class": "logging.StreamHandler", "formatter": "plain"}},
        "root": {"level": os.environ.get("CHAT_LOG_LEVEL", "WARNING").upper(), "handlers": ["console"]},
        "disable_existing_loggers": False,
    },
)

config = write(
    "homeserver.yaml",
    {
        "server_name": os.environ["CHAT_SERVER_NAME"],
        "public_baseurl": os.environ["CHAT_PUBLIC_URL"].rstrip("/") + "/",
        "report_stats": False,
        "listeners": [
            {
                "port": 8008,
                "type": "http",
                "tls": False,
                "x_forwarded": True,
                "bind_addresses": ["0.0.0.0"],
                "resources": [{"names": ["client"], "compress": False}],
            }
        ],
        "database": {
            "name": "psycopg2",
            "args": {
                "host": os.environ.get("CHAT_DB_HOST", "chat-postgres"),
                "user": "synapse",
                "password": os.environ["CHAT_DB_PASSWORD"],
                "database": "synapse",
                "cp_min": 5,
                "cp_max": 10,
            },
        },
        "log_config": log_config,
        "media_store_path": f"{DATA}/media_store",
        "signing_key_path": f"{DATA}/signing.key",
        "macaroon_secret_key": derived("macaroon"),
        "form_secret": derived("form"),
        # The chat belongs to this OpenCloud only: no other Matrix servers, no accounts of its own.
        "federation_domain_whitelist": [],
        "trusted_key_servers": [],
        "suppress_key_server_warning": True,
        "enable_registration": False,
        # Nobody signs in with a password. The accounts have one that the chat bridge keeps, which
        # the server asks for when an account replaces its keys.
        "password_config": {"enabled": "only_for_reauth"},
        # Users sign in with a short-lived token that the chat bridge issues for their OpenCloud
        # login. The bridge also creates the accounts, with the secret below.
        "jwt_config": {
            "enabled": True,
            "secret": derived("jwt"),
            "algorithm": "HS256",
            "issuer": "opencloud-chat",
            "audiences": ["opencloud-chat"],
        },
        "registration_shared_secret": derived("registration"),
        # a chat somebody starts with you is simply there, nobody has to accept an invitation
        "auto_accept_invites": {"enabled": True, "only_from_local_users": True},
        "presence": {"enabled": True},
        "user_directory": {"enabled": True, "search_all_users": True, "prefer_local_users": True},
        "rc_login": {"address": wide, "account": wide, "failed_attempts": wide},
        "rc_message": wide,
        "rc_joins": {"local": wide, "remote": wide},
        "rc_invites": {"per_room": wide, "per_user": wide, "per_issuer": wide},
        "max_upload_size": os.environ.get("CHAT_MAX_UPLOAD_SIZE", "50M"),
        # Lets the Chat app leave a sealed mailbox on the server that takes the keys of new messages
        # while none of the user's browsers is open (MSC3814, "dehydrated devices").
        "experimental_features": {"msc3814_enabled": True},
    },
)

os.chown(DATA, SYNAPSE_UID, SYNAPSE_UID)
if not os.path.exists(f"{DATA}/signing.key"):
    subprocess.run(
        ["gosu", f"{SYNAPSE_UID}:{SYNAPSE_UID}", sys.executable, "-m", "synapse.app.homeserver", "--config-path", config, "--generate-keys"],
        check=True,
    )

os.execv("/start.py", ["/start.py", "run"])
