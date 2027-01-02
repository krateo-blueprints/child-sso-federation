#!/usr/bin/env bash
# Group control: a domain-scoped IdentityGroup is declared while a same-named group already exists in ANOTHER
# domain (planted directly in the real Keystone). The resource must create its own group in the declared
# domain and must not adopt the other one. `group` is enabled in this job only; group_role_assignment stays off.
cd "$(dirname "$0")/../../.."
. hack/ci/federation-proof/lib.sh
FAILED=0
V=group
ATTRIBUTE=1
ks_install
trap 'rc=$?; dump_state || true; print_attributed || true; echo "--- fault proxy: $(proxy_stats 2>&1)"; exit $rc' ERR

DOMAIN=keycloak
PROJECT=$(val openstack project)
ISSUER="https://keycloak.$(val baseHost)/realms/krateo"
P1="proof-pw-one-$RANDOM$RANDOM"
runner_load job-start
cluster_up
bridge_auth_watch_start
ks_init "$P1"; ks_start; keystone_endpoints; admin_secret "$P1"

TOK=$(ks_token "$P1")
post() { curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" -H 'Content-Type: application/json' -X POST "$KS_LOCAL/$1" -d "$2"; }
GROUP=csso-group
ARM=${GROUP_ARM:-before}   # before: only the decoy exists when the resource reconciles; after: the declared-domain group exists first, the decoy is planted after it
ATTR_PATHS='groups|domains'
post() { curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" -H 'Content-Type: application/json' -X POST "$KS_LOCAL/$1" -d "$2"; }
get() { curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/$1"; }

render "$CHART_DIR" 01-rbac-crd-reader.yaml | kubectl apply -f -
render "$CHART_DIR" 05-account-id-state.yaml | kubectl apply -f -
render "$CHART_DIR" 10-job-preflight-image-freshness.yaml | apply_job_no_wait
JOB=$(kubectl -n $NS get job -o name | grep csso-preflight)
until kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog >/dev/null 2>&1; do sleep 3; done
# group on, group_role_assignment off, in this job only
kubectl -n $NS patch openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog --type=merge -p '{"spec":{"restdefinitions":{"group":{"enabled":true},"group_role_assignment":{"enabled":false}}}}'
attr_install > "$KS_DIR/attr.log" 2>&1 & ATTR_PID=$!
kog_apply "$(kog_version)" openstack-keystone-kog
helm get values "$KOG_RELEASE" -n "$NS" -a -o json | jq -e '.restdefinitions.group.enabled==true and .restdefinitions.group_role_assignment.enabled==false' >/dev/null \
  && pass "g0: group enabled, group_role_assignment off in the installed release" || fail "g0: group/group_role_assignment settings not as required"
kubectl -n $NS wait --for=condition=complete "$JOB" --timeout=15m
assert_versions
log "waiting for the five federation resources (the declared domain must exist first)"
wait_ready 300 || fail "g1: the five federation resources did not become Ready"
did=$(get "domains?name=$DOMAIN" | jq -r '.domains[0].id // empty')
[ -n "$did" ] || fail "g1: declared domain $DOMAIN missing in Keystone"

# plant the decoy: a same-named group in ANOTHER domain. Arm `before`: nothing else exists, the decoy is the only
# group of that name when the resource reconciles. Arm `after`: the group in the declared domain is created
# first and the decoy second, so a lookup without a domain filter lists the declared-domain group first.
TRUE_G=
if [ "$ARM" = after ]; then
  TRUE_G=$(post groups '{"group":{"name":"'"$GROUP"'","domain_id":"'"$did"'"}}' | jq -r .group.id)
  log "arm after: group $GROUP created first in the declared domain ($did) with id $TRUE_G"
fi
odom=$(post domains '{"domain":{"name":"other-domain"}}' | jq -r .domain.id)
OG=$(post groups '{"group":{"name":"'"$GROUP"'","domain_id":"'"$odom"'"}}' | jq -r .group.id)
log "decoy: group $GROUP in another domain ($odom) with id $OG; declared domain is $did; arm=$ARM"

end=$(( $(date +%s) + 300 ))
until kubectl -n $NS get crd identitygroups.identity.openstack.krateo.io identitygroupconfigurations.identity.openstack.krateo.io >/dev/null 2>&1 || [ "$(date +%s)" -ge "$end" ]; do sleep 5; done
GV=$(VALUES_FILE=$SRC_CHART_DIR/values.yaml val compositionApiVersions keystoneIdentity); GCV=$(VALUES_FILE=$SRC_CHART_DIR/values.yaml val compositionApiVersions keystoneIdentityConfiguration)
for i in $(seq 1 30); do
kubectl apply -f - <<EOG && break || sleep 10
apiVersion: $GCV
kind: IdentityGroupConfiguration
metadata: {name: keystone-config, namespace: $NS}
spec:
  authentication:
    bearer:
      tokenRef: {name: keystone-keystone-admin-caller-token, namespace: $NS, key: token}
---
apiVersion: $GV
kind: IdentityGroup
metadata: {name: federation-group, namespace: $NS}
spec:
  configurationRef: {name: keystone-config, namespace: $NS}
  name: $GROUP
  domain: $DOMAIN
EOG
done
log "waiting up to 5 minutes for the IdentityGroup to settle"
end=$(( $(date +%s) + 300 ))
until [ "$(kubectl -n $NS get identitygroups.identity.openstack.krateo.io federation-group -o jsonpath='{.status.id}' 2>/dev/null)" != "" ] || [ "$(date +%s)" -ge "$end" ]; do sleep 5; done
sleep 20
kubectl -n $NS get identitygroups.identity.openstack.krateo.io federation-group -o json | jq -r '"g-state: Ready=\((.status.conditions//[])|map(select(.type=="Ready"))|.[0].status//"-") stored id=[\(.status.id//"")] \((.status.conditions//[])|map(select(.status!="True"))|.[0].message//"")"'
sid=$(kubectl -n $NS get identitygroups.identity.openstack.krateo.io federation-group -o jsonpath='{.status.id}' 2>/dev/null || true)
n=$(get "groups?name=$GROUP&domain_id=$did" | jq '.groups|length'); gid=$(get "groups?name=$GROUP&domain_id=$did" | jq -r '.groups[0].id // empty')
echo "PROOF-GROUP-IDS arm=$ARM declared-domain=$did decoy-domain=$odom decoy-group=$OG preexisting-declared-domain-group=${TRUE_G:-<none>} stored=[$sid] declared-domain-group-now=[$gid]"
if [ "$sid" = "$OG" ]; then OUT=ADOPTED-OTHER-DOMAIN
elif [ -n "$TRUE_G" ] && [ "$sid" = "$TRUE_G" ]; then OUT=CORRECT-DOMAIN
elif [ -n "$sid" ] && [ "$sid" = "$gid" ]; then OUT=CREATED-NEW
else OUT="UNCLASSIFIED(stored=$sid)"; fi
echo "GROUP-OUTCOME[$ARM]: $OUT"
# the wire, independent of the outcome: every GET /v3/groups?... the controller sent, with its caller
GW=$(kubectl -n $NS logs attr-logger 2>/dev/null | grep '^CALL ' | grep ' GET /groups?' || true)
echo "$GW" | sed 's/^/PROOF-GROUPS-WIRE /'
if [ -n "$GW" ] && ! echo "$GW" | grep -qv 'domain_id='; then echo "WIRE-HAS-DOMAIN-FILTER"; else echo "WIRE-NO-DOMAIN-FILTER"; fi
if [ "$OUT" = CORRECT-DOMAIN ] && ! echo "$GW" | grep -q 'domain_id='; then echo "SAVED-BY-ORDERING, NOT BY THE FILTER: the declared-domain group was listed first"; fi
[ "$n" = 1 ] && pass "g2: exactly one group named $GROUP in the declared domain ($gid), counted in Keystone by name" || fail "g2: $n groups named $GROUP in the declared domain"
[ -n "$gid" ] && [ "$sid" = "$gid" ] && pass "g3: the resource's stored id equals that group's id ($sid)" || fail "g3: stored id=[$sid] vs the declared-domain group=[$gid]"
[ "$sid" != "$OG" ] && pass "g4: the other-domain group ($OG) was NOT adopted" || fail "g4: the resource adopted the other-domain group $OG (wrong-domain adoption)"
still=$(get "groups/$OG" | jq -r '.group.id // empty'); [ "$still" = "$OG" ] && pass "g5: the other-domain group still exists, untouched" || fail "g5: other-domain group gone or changed"
tot=$(get "groups?name=$GROUP" | jq '.groups|length'); [ "$tot" = 2 ] && pass "g6: two groups of that name exist overall, one per domain" || fail "g6: $tot groups named $GROUP"
print_requests
wait "$ATTR_PID" || true; cat "$KS_DIR/attr.log"; print_attributed
controller_logs_dump || true
[ "$FAILED" = 0 ] || { echo "PROOF-RESULT group: FAILED"; exit 1; }
echo "PROOF-RESULT group: all checks passed"
