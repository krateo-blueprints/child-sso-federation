# realm-apply gate: waits for the KeycloakClient CRD and for the Secret keycloak-admin-token (made by the KeycloakConfigKog composition),
# and says WHY it stopped instead of waiting silently.
#   A missing CompositionDefinition keycloak-config-kog fails after GRACE seconds of being missing without a break (the platform installer brings it, with the Keycloak).
#   The KeycloakConfigKog instance is applied by the platform installer, not by this release. The preflight Job of this release (database image check,
#   Keystone objects) is still read: the instance counts as missing only once that Job has ENDED: Complete starts the grace period,
#   Failed stops at once and names the Job, active or not there yet or unreadable waits (up to TIMEOUT) and says so.
#   Everything else (CRD, token) is waited for up to TIMEOUT seconds, then the gate fails naming what is missing.
# The reason goes to the container's termination message and to an Event in this namespace.
# Environment: NS, GRACE, TIMEOUT, PREFLIGHT_SELECTOR (label selector of the preflight Job), POD_NAME (optional, for the Event), INTERVAL (default 5), KUBECTL (default kubectl; the test replaces it).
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

# the preflight Job of this release, the newest one: sets PRE_STATE (absent | active | complete | failed | unreadable) and PRE_NAME
preflight() {
  PRE_STATE=unreadable; PRE_NAME=""
  out=$("$K" -n "$NS" get jobs -l "$PREFLIGHT_SELECTOR" -o json 2>&1) || return 0
  row=$(printf '%s' "$out" | jq -r '[.items[]?] | sort_by(.metadata.creationTimestamp) | last | if . == null then "absent" else (.metadata.name + " " + (if ([.status.conditions[]? | select(.type=="Complete" and .status=="True")] | length) > 0 then "complete" elif ([.status.conditions[]? | select(.type=="Failed" and .status=="True")] | length) > 0 then "failed" else "active" end)) end' 2>/dev/null) || return 0
  [ -n "$row" ] || return 0
  if [ "$row" = absent ]; then PRE_STATE=absent; return 0; fi
  PRE_NAME="${row% *}"; PRE_STATE="${row##* }"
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
  def=$(state -n "$NS" get compositiondefinitions.core.krateo.io keycloak-config-kog)
  inst=$(state -n "$NS" get keycloakconfigkogs.composition.krateo.io keycloak-config-kog)
  if [ "$def" = missing ]; then [ -n "$def_since" ] || def_since=$t; else def_since=""; fi
  PRE_STATE=absent; PRE_NAME=""
  if [ "$inst" = missing ]; then
    preflight
    if [ "$PRE_STATE" = complete ]; then [ -n "$inst_since" ] || inst_since=$t; else inst_since=""; fi
  else
    inst_since=""
  fi
  if [ -z "$token" ] && [ "$inst" = missing ] && [ "$PRE_STATE" = failed ]; then
    fail "the preflight Job ${PRE_NAME} failed, and the KeycloakConfigKog keycloak-config-kog (the platform installer's) is not there, so the Secret keycloak-admin-token cannot be produced: read the log of that Job, and check that the installer's keycloak feature is on"
  fi
  if [ -z "$token" ]; then
    if [ -n "$def_since" ] && [ $((t - def_since)) -ge "$GRACE" ]; then
      fail "the CompositionDefinition keycloak-config-kog is missing in namespace ${NS} for ${GRACE}s, so the Secret keycloak-admin-token cannot be produced; the definition comes with the platform installer's keycloak feature"
    fi
    if [ -n "$inst_since" ] && [ $((t - inst_since)) -ge "$GRACE" ]; then
      fail "the KeycloakConfigKog keycloak-config-kog is still missing in namespace ${NS} ${GRACE}s after the preflight Job ${PRE_NAME} completed, so the Secret keycloak-admin-token cannot be produced: the platform installer applies the KeycloakConfigKog, check that its keycloak feature is on"
    fi
  fi
  if [ "$t" -ge "$deadline" ]; then
    if [ "$crd" = unreadable ]; then
      fail "CRD ${CRD} is unreadable after ${TIMEOUT}s: the account of this job cannot read it"
    fi
    if [ "$crd" != present ]; then
      fail "CRD ${CRD} is ${crd} after ${TIMEOUT}s: the Keycloak config provider has not generated it"
    fi
    if [ "$inst" = missing ]; then
      fail "the KeycloakConfigKog keycloak-config-kog is still missing after ${TIMEOUT}s and the preflight Job is ${PRE_STATE}${PRE_NAME:+ (${PRE_NAME})}: the Secret keycloak-admin-token cannot be produced"
    fi
    fail "the Secret keycloak-admin-token in namespace ${NS} has no token after ${TIMEOUT}s although keycloak-config-kog exists: read the status of the KeycloakConfigKog keycloak-config-kog"
  fi
  case "$inst:$PRE_STATE" in
    missing:absent|missing:active|missing:unreadable) why="; the instance comes from the platform installer (preflight Job ${PRE_STATE}${PRE_NAME:+: $PRE_NAME}), waiting for it, ${TIMEOUT}s in all" ;;
    *) why="" ;;
  esac
  echo "[realm-gate] not ready (crd ${crd}, definition ${def}, instance ${inst}${why}, token $([ -n "$token" ] && echo present || echo missing)); retrying in ${INTERVAL}s"
  sleep "$INTERVAL"
done
