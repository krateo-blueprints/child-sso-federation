# realm-apply gate: waits for the KeycloakClient CRD and for the Secret keycloak-admin-token (made by the KeycloakConfigKog composition),
# and says WHY it stopped instead of waiting silently.
#   A missing CompositionDefinition keycloak-config-kog or a missing KeycloakConfigKog instance fails after GRACE seconds of being
#   missing without a break (the instance is applied by another Job of the same release and can come later on a first install).
#   Everything else (CRD, token) is waited for up to TIMEOUT seconds, then the gate fails naming what is missing.
# The reason goes to the container's termination message and to an Event in this namespace.
# Environment: NS, GRACE, TIMEOUT, POD_NAME (optional, for the Event), INTERVAL (default 5), KUBECTL (default kubectl; the test replaces it).
set -eu
K="${KUBECTL:-kubectl}"
INTERVAL="${INTERVAL:-5}"
TERM_FILE="${TERM_FILE:-/dev/termination-log}"
CRD=keycloakclients.keycloak.ogen.krateo.io

now() { date +%s; }

# present | missing | unreadable. A resource type that the server does not serve counts as missing; any other error is unreadable and
# never starts the grace period (a gate that cannot read says so at the deadline, it does not blame an object).
state() {
  out=$("$K" "$@" -o name 2>&1) && { echo present; return; }
  case "$out" in
    *NotFound*|*"not found"*|*"doesn't have a resource type"*|*"no matches for kind"*) echo missing ;;
    *) echo unreadable ;;
  esac
}

event() {
  [ -n "${POD_NAME:-}" ] || return 0
  "$K" -n "$NS" create -f - >/dev/null 2>&1 <<EOF || true
apiVersion: v1
kind: Event
metadata:
  generateName: csso-realm-apply-
  namespace: ${NS}
type: Warning
reason: RealmApplyBlocked
message: "$1"
source:
  component: csso-realm-apply
involvedObject:
  apiVersion: v1
  kind: Pod
  name: ${POD_NAME}
  namespace: ${NS}
EOF
}

fail() {
  echo "[realm-gate] $1" >&2
  printf '%s' "$1" > "$TERM_FILE" 2>/dev/null || true
  event "$1"
  exit 1
}

start=$(now)
deadline=$((start + TIMEOUT))
def_since=""
inst_since=""
echo "[realm-gate] waiting for the KeycloakClient CRD and the token (grace ${GRACE}s for the definition and the instance, ${TIMEOUT}s in all)"
while :; do
  t=$(now)
  crd=$(state -n "$NS" get crd "$CRD")
  token=$("$K" -n "$NS" get secret keycloak-admin-token -o jsonpath='{.data.token}' 2>/dev/null || true)
  if [ "$crd" = present ] && [ -n "$token" ]; then
    echo "[realm-gate] ready: KeycloakClient CRD and keycloak-admin-token"
    exit 0
  fi
  def=$(state -n "$NS" get compositiondefinition keycloak-config-kog)
  inst=$(state -n "$NS" get keycloakconfigkogs.composition.krateo.io keycloak-config-kog)
  if [ "$def" = missing ]; then [ -n "$def_since" ] || def_since=$t; else def_since=""; fi
  if [ "$inst" = missing ]; then [ -n "$inst_since" ] || inst_since=$t; else inst_since=""; fi
  if [ -z "$token" ]; then
    if [ -n "$def_since" ] && [ $((t - def_since)) -ge "$GRACE" ]; then
      fail "the CompositionDefinition keycloak-config-kog is missing in namespace ${NS} for ${GRACE}s, so the Secret keycloak-admin-token cannot be produced; it comes with the release that applies the definition"
    fi
    if [ -n "$inst_since" ] && [ $((t - inst_since)) -ge "$GRACE" ]; then
      fail "the KeycloakConfigKog keycloak-config-kog is missing in namespace ${NS} for ${GRACE}s, so the Secret keycloak-admin-token cannot be produced; the preflight Job applies it"
    fi
  fi
  if [ "$t" -ge "$deadline" ]; then
    if [ "$crd" != present ]; then
      fail "CRD ${CRD} is ${crd} after ${TIMEOUT}s: the Keycloak config provider has not generated it"
    fi
    fail "the Secret keycloak-admin-token in namespace ${NS} has no token after ${TIMEOUT}s although keycloak-config-kog exists: read the status of the KeycloakConfigKog keycloak-config-kog"
  fi
  echo "[realm-gate] not ready (crd ${crd}, definition ${def}, instance ${inst}, token $([ -n "$token" ] && echo present || echo missing)); retrying in ${INTERVAL}s"
  sleep "$INTERVAL"
done
