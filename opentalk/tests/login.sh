#!/bin/sh
# Signs a user in at the built-in identity provider of OpenCloud without a browser and prints the
# token response (JSON with access_token). For the tests: usage: login.sh OC_URL USER PASSWORD [CLIENT]
set -eu
OC_URL=$1 USER=$2 PASS=$3 CLIENT=${4:-web}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
REDIRECT="$OC_URL/oidc-callback.html"
jq_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
printf '{"params":["%s","%s","1"],"hello":{"scope":"openid profile email","client_id":"%s","redirect_uri":"%s","flow":"oidc"},"state":"s"}' \
  "$(jq_escape "$USER")" "$(jq_escape "$PASS")" "$CLIENT" "$REDIRECT" > "$TMP/logon.json"
curl -fsSk -c "$TMP/jar" -o "$TMP/logon.out" -w 'logon %{http_code}\n' -X POST "$OC_URL/signin/v1/identifier/_/logon" \
  -H 'Content-Type: application/json' -H 'Kopano-Konnect-XSRF: 1' -H "Referer: $OC_URL/signin/v1/identifier" -H "Origin: $OC_URL" \
  --data-binary "@$TMP/logon.json" >&2
head -c 300 "$TMP/logon.out" >&2; echo >&2
loc=$(curl -fsSk -b "$TMP/jar" -o /dev/null -w '%{redirect_url}' -G "$OC_URL/signin/v1/identifier/_/authorize" \
  --data-urlencode "client_id=$CLIENT" --data-urlencode "redirect_uri=$REDIRECT" --data-urlencode response_type=code \
  --data-urlencode "scope=openid profile email" --data-urlencode state=s --data-urlencode prompt=none)
echo "authorize -> ${loc%%code=*}code=…" >&2
code=$(printf '%s' "$loc" | sed -n 's/.*[?&]code=\([^&]*\).*/\1/p')
curl -fsSk -X POST "$OC_URL/konnect/v1/token" --data-urlencode grant_type=authorization_code --data-urlencode "code=$code" \
  --data-urlencode "redirect_uri=$REDIRECT" --data-urlencode "client_id=$CLIENT"
