#!/bin/sh
# identityProvider.mode own: who may sign in to OpenStack is decided by the groups claim (README, "Roles").
# 1. the `keystone` client carries the groups claim (mapper "groups"); an existing mapper with another full.path (or claim name) is UPDATED, and the change is said;
# 2. the groups named in keystone.groups exist in the realm: a missing one is created, one that exists (409) is left alone.
# The group names arrive as a JSON array in a file, never through the shell: any name Keycloak allows (spaces, $, backticks, *, umlauts) is requested as
# exactly one group with exactly that name.
# env: KC (Keycloak base URL), REALM, TOKEN (admin bearer), FULL_PATH (true|false), GROUPS_FILE (JSON array of top-level group names)
set -eu
: "${KC:?}" "${REALM:?}" "${TOKEN:?}" "${FULL_PATH:?}" "${GROUPS_FILE:?}"
AUTH="Authorization: Bearer $TOKEN"
API="$KC/admin/realms/$REALM"

KUUID=$(curl -fsS -H "$AUTH" "$API/clients?clientId=keystone" | jq -r '.[0].id // empty')
[ -n "$KUUID" ] || { echo "[realm-groups] keystone client not found in realm $REALM" >&2; exit 1; }
MAPPERS=$(curl -fsS -H "$AUTH" "$API/clients/$KUUID/protocol-mappers/models")
WANT=$(jq -n --arg fp "$FULL_PATH" '{name:"groups",protocol:"openid-connect",protocolMapper:"oidc-group-membership-mapper",config:{"claim.name":"groups","full.path":$fp,"id.token.claim":"true","access.token.claim":"true","userinfo.token.claim":"true"}}')
MID=$(printf '%s' "$MAPPERS" | jq -r '[.[] | select(.name=="groups")][0].id // empty')
if [ -z "$MID" ]; then
  curl -fsS -o /dev/null -H "$AUTH" -H "Content-Type: application/json" -X POST "$API/clients/$KUUID/protocol-mappers/models" --data-binary "$WANT"
  echo "[realm-groups] groups mapper added to the keystone client (full.path=$FULL_PATH)"
else
  HAVE_FP=$(printf '%s' "$MAPPERS" | jq -r '[.[] | select(.name=="groups")][0].config["full.path"] // ""')
  HAVE_CLAIM=$(printf '%s' "$MAPPERS" | jq -r '[.[] | select(.name=="groups")][0].config["claim.name"] // ""')
  HAVE_TYPE=$(printf '%s' "$MAPPERS" | jq -r '[.[] | select(.name=="groups")][0].protocolMapper // ""')
  if [ "$HAVE_FP" != "$FULL_PATH" ] || [ "$HAVE_CLAIM" != "groups" ] || [ "$HAVE_TYPE" != "oidc-group-membership-mapper" ]; then
    echo "[realm-groups] the keystone client's mapper 'groups' differs (full.path '$HAVE_FP', claim.name '$HAVE_CLAIM', type '$HAVE_TYPE'); updating it to full.path '$FULL_PATH', claim.name 'groups'"
    BODY=$(printf '%s' "$WANT" | jq --arg id "$MID" '. + {id:$id}')
    curl -fsS -o /dev/null -H "$AUTH" -H "Content-Type: application/json" -X PUT "$API/clients/$KUUID/protocol-mappers/models/$MID" --data-binary "$BODY"
  else
    echo "[realm-groups] groups mapper already as wanted (full.path=$FULL_PATH)"
  fi
fi

LIST=$(mktemp)
jq -r '.[]' "$GROUPS_FILE" > "$LIST"
while IFS= read -r G; do
  BODY=$(jq -n --arg name "$G" '{name:$name}')
  CODE=$(curl -sS -o /dev/null -w '%{http_code}' -H "$AUTH" -H "Content-Type: application/json" -X POST "$API/groups" --data-binary "$BODY")
  case "$CODE" in
    201|409) echo "[realm-groups] group '$G' -> $CODE" ;;
    *) echo "[realm-groups] group '$G': HTTP $CODE" >&2; exit 1 ;;
  esac
done < "$LIST"
rm -f "$LIST"
