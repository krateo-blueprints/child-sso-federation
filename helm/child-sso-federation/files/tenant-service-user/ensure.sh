set -eu
# Tenant OpenStack service user. Runs in-cluster with the Keystone admin credential and:
#   1. GET-or-creates the user <SVC_NAME> in <DOMAIN> and the Secret <PW_SECRET> that holds its password
#      (generated here from /dev/urandom on first run, never overwritten, never printed);
#   2. refuses to continue if the user has any role assignment other than `member` on <PROJECT>, or any group;
#   3. assigns `member` on <PROJECT> (idempotent);
#   4. keeps the Keystone password and the project-scoped clouds Secret <CLOUDS_SECRET> equal to <PW_SECRET>.
# Order on a password change (documented in the README): Keystone first, then the clouds Secret, then a
# check that the new credential gets a project-scoped token, then the auth bridges restart. Keystone revokes every
# token of a user the moment its password is set, so from the first step until a bridge has the new clouds file the
# tenant's network and volume requests are refused; the providers repeat them.
# No command below echoes the password; curl bodies and the clouds file go through files in a private dir.
# A removal that is still running (the switch went off and on again) would take away what is made here: wait until its pod is gone,
# WAIT_SECONDS at most.
END=$(( $(date +%s) + WAIT_SECONDS ))
while :; do
  P=$(kubectl -n "$NS" get pods -l csso.krateo.io/tenant-removal=true -o name) || P="(no answer from the cluster)"
  [ -n "$P" ] || break
  if [ "$(date +%s)" -ge "$END" ]; then
    echo "[tenant-service-user] TIMEOUT after $WAIT_SECONDS s: the removal's pod is not gone: $P. Nothing was changed. The Job tries again some times by itself. If it has failed for good: once that is solved, delete the Job and upgrade the release." >&2; exit 1
  fi
  echo "[tenant-service-user] waiting for a running removal to stop"; sleep "${CSSO_POLL_SECONDS:-5}"
done
umask 077
W=$(mktemp -d)
log() { echo "[tenant-service-user] $*"; }
get() { kubectl -n "$NS" get secret "$ADMIN_SECRET" -o jsonpath="{.data.$1}" 2>/dev/null | base64 -d || true; }
OS_USER=$(get "$K_USER"); OS_USER=${OS_USER:-admin}
OS_PASS=$(get "$K_PASS")
OS_PROJ=$(get "$K_PROJ"); OS_PROJ=${OS_PROJ:-admin}
OS_UDOM=$(get "$K_UDOM"); OS_UDOM=${OS_UDOM:-Default}
OS_PDOM=$(get "$K_PDOM"); OS_PDOM=${OS_PDOM:-Default}
[ -n "$OS_PASS" ] || { echo "no admin password in $ADMIN_SECRET" >&2; exit 1; }

# token request bodies are built by jq from --arg values, so no shell quoting touches a password
jq -n --arg u "$OS_USER" --arg d "$OS_UDOM" --arg p "$OS_PASS" --arg pr "$OS_PROJ" --arg pd "$OS_PDOM" \
  '{auth:{identity:{methods:["password"],password:{user:{name:$u,domain:{name:$d},password:$p}}},scope:{project:{name:$pr,domain:{name:$pd}}}}}' > "$W/admin-req.json"
TOKEN=$(curl -fsS --retry 5 --retry-connrefused --retry-delay 3 -D - -o /dev/null -X POST "$KS/auth/tokens" -H 'Content-Type: application/json' -d @"$W/admin-req.json" | tr -d '\r' | awk 'tolower($1)=="x-subject-token:"{print $2}')
[ -n "$TOKEN" ] || { echo "no admin token" >&2; exit 1; }
rm -f "$W/admin-req.json"
AUTH="X-Auth-Token: $TOKEN"
api() { m=$1; p=$2; shift 2; curl -fsS -H "$AUTH" -H 'Content-Type: application/json' -X "$m" "$KS$p" "$@"; }

DID=$(api GET "/domains?name=$DOMAIN" | jq -r '.domains[0].id // empty')
[ -n "$DID" ] || { echo "domain $DOMAIN does not exist yet" >&2; exit 1; }
PID=$(api GET "/projects?name=$PROJECT&domain_id=$DID" | jq -r '.projects[0].id // empty')
[ -n "$PID" ] || { echo "project $PROJECT does not exist yet" >&2; exit 1; }
MID=$(api GET "/roles?name=member" | jq -r '.roles[0].id // empty')
[ -n "$MID" ] || { echo "role member does not exist" >&2; exit 1; }

# 1. the password Secret: create once, never overwrite
if ! kubectl -n "$NS" get secret "$PW_SECRET" >/dev/null 2>&1; then
  log "generating the password Secret $PW_SECRET"
  tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32 > "$W/pw"
  kubectl -n "$NS" create secret generic "$PW_SECRET" --from-file=password="$W/pw" >/dev/null
fi
kubectl -n "$NS" get secret "$PW_SECRET" -o jsonpath='{.data.password}' | base64 -d > "$W/pw"
[ -s "$W/pw" ] || { echo "Secret $PW_SECRET has no password" >&2; exit 1; }

# 2. the user
UID_=$(api GET "/users?name=$SVC_NAME&domain_id=$DID" | jq -r '.users[0].id // empty')
CREATED=no
if [ -z "$UID_" ]; then
  log "creating user $SVC_NAME in domain $DOMAIN"
  jq -n --arg n "$SVC_NAME" --arg d "$DID" --rawfile p "$W/pw" \
    '{user:{name:$n,domain_id:$d,enabled:true,password:$p,description:"Tenant OpenStack service user (member on one project)"}}' > "$W/user.json"
  UID_=$(api POST /users -d @"$W/user.json" | jq -r .user.id)
  rm -f "$W/user.json"; CREATED=yes
fi
[ -n "$UID_" ] || { echo "could not resolve the user id" >&2; exit 1; }
log "user $SVC_NAME id=$UID_"

# 3. the user may hold only `member` on the tenant project, and no group
BAD=$(api GET "/role_assignments?user.id=$UID_" | jq -c --arg pid "$PID" --arg mid "$MID" -f /scripts/check-assignments.jq)
MEMBER_OF=$(api GET "/users/$UID_/groups" | jq '.groups | length')
if [ -n "$BAD" ] || [ "$MEMBER_OF" != "0" ]; then
  echo "[tenant-service-user] REFUSED: $SVC_NAME holds more than member on project $PROJECT" >&2
  [ -z "$BAD" ] || echo "$BAD" | sed 's/^/[tenant-service-user]   extra assignment: /' >&2
  [ "$MEMBER_OF" = "0" ] || echo "[tenant-service-user]   member of $MEMBER_OF group(s)" >&2
  exit 1
fi
api PUT "/projects/$PID/users/$UID_/roles/$MID" >/dev/null
log "member on $PROJECT assigned"

# 4. keystone password + clouds Secret
CUR=$(kubectl -n "$NS" get secret "$CLOUDS_SECRET" -o jsonpath='{.data.clouds\.yaml}' 2>/dev/null | base64 -d 2>/dev/null | sed -n 's/^ *password: "\(.*\)"$/\1/p' | head -n1 || true)
PW=$(cat "$W/pw")
CHANGED=no
if [ "$CREATED" = yes ] || [ "$CUR" != "$PW" ]; then
  CHANGED=yes
  if [ "$CREATED" = no ]; then
    log "password differs from the clouds Secret: setting it in Keystone first"
    jq -n --rawfile p "$W/pw" '{user:{password:$p}}' > "$W/patch.json"
    api PATCH "/users/$UID_" -d @"$W/patch.json" >/dev/null
    rm -f "$W/patch.json"
  fi
  printf 'clouds:\n  %s:\n    auth:\n      auth_url: %s\n      username: %s\n      password: "%s"\n      project_name: %s\n      user_domain_name: %s\n      project_domain_name: %s\n    region_name: %s\n    identity_api_version: 3\n' \
    "$CLOUD_NAME" "$KS" "$SVC_NAME" "$PW" "$PROJECT" "$DOMAIN" "$DOMAIN" "$REGION" > "$W/clouds.yaml"
  kubectl -n "$NS" create secret generic "$CLOUDS_SECRET" --from-file=clouds.yaml="$W/clouds.yaml" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  log "clouds Secret $CLOUDS_SECRET written"
fi

# 5. the credential must get a token scoped to the tenant project, with member and nothing else
jq -n --arg u "$SVC_NAME" --arg d "$DOMAIN" --rawfile p "$W/pw" --arg pr "$PROJECT" \
  '{auth:{identity:{methods:["password"],password:{user:{name:$u,domain:{name:$d},password:$p}}},scope:{project:{name:$pr,domain:{name:$d}}}}}' > "$W/svc-req.json"
ROLES=$(curl -fsS --retry 3 -X POST "$KS/auth/tokens" -H 'Content-Type: application/json' -d @"$W/svc-req.json" | jq -r '[.token.roles[].name] | sort | join(",")')
[ "$ROLES" = "member" ] || { echo "[tenant-service-user] the service credential's token carries roles [$ROLES], expected [member]" >&2; exit 1; }
log "verified: project-scoped token with roles [member]"

# 6. bridges hold the clouds file open from their start: roll them when it changed
if [ "$CHANGED" = yes ]; then
  for d in $(kubectl -n "$NS" get deploy -l 'app.kubernetes.io/component=auth-bridge' -o name 2>/dev/null); do
    kubectl -n "$NS" get "$d" -o jsonpath='{.spec.template.spec.volumes[*].secret.secretName}' | grep -qw "$CLOUDS_SECRET" && kubectl -n "$NS" rollout restart "$d" >/dev/null && log "restarted $d"
  done
fi
rm -rf "$W"
log "done"
