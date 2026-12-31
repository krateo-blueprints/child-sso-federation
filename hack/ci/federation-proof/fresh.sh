#!/usr/bin/env bash
# Proves, on a fresh cluster: (a) the federation objects are declared before Keystone exists and connect
# when it appears, (b) a Keystone wiped and recreated with a new admin password gets every object back
# with no manual step, including the domain and project whose ids the server generates, (d) a negative
# control for each.
cd "$(dirname "$0")/../../.."
. hack/ci/federation-proof/lib.sh
FAILED=0
ks_install
trap 'rc=$?; dump_state || true; exit $rc' ERR

DOMAIN=keycloak
PROJECT=$(val openstack project)
ISSUER="https://keycloak.$(val baseHost)/realms/krateo"
P1="proof-pw-one-$RANDOM$RANDOM"; P2="proof-pw-two-$RANDOM$RANDOM"
log "domain=$DOMAIN project=$PROJECT issuer=$ISSUER"

runner_load job-start
cluster_up
bridge_auth_watch_start

log "apply the chart's preflight Job (job 10) before Keystone exists"
render "$CHART_DIR" 01-rbac-crd-reader.yaml | kubectl apply -f -
render "$CHART_DIR" 05-account-id-state.yaml | kubectl apply -f -
render "$CHART_DIR" 10-job-preflight-image-freshness.yaml | apply_job_no_wait
JOB=$(kubectl -n $NS get job -o name | grep csso-preflight)
log "waiting for job 10 to apply the operator Composition CRs"
until kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog >/dev/null 2>&1; do sleep 3; done
kog_apply "$(kog_version)" openstack-keystone-kog
log "waiting for job 10 to declare the federation objects (needs the KOG's generated CRDs)"
kubectl -n $NS wait --for=condition=complete "$JOB" --timeout=15m
assert_versions

# ---- (a) declared before Keystone exists
n=$(for k in $IDENTITY_KINDS; do kubectl -n $NS get "$k.identity.openstack.krateo.io" -o name; done | wc -l)
[ "$n" = 5 ] && pass "a1: five federation objects exist as resources while Keystone does not exist yet" || fail "a1: expected 5 resources, found $n"
if curl -fsS --max-time 3 http://127.0.0.1:5000/v3 >/dev/null 2>&1; then fail "a1: Keystone answers; the premise (no Keystone yet) does not hold"; else pass "a1: premise holds, nothing answers on Keystone's port"; fi
if all_ready; then fail "a1: resources report Ready with no Keystone"; else pass "a1: resources are not Ready while Keystone does not exist"; fi
phase=$(kubectl -n $NS get pods -l app.kubernetes.io/component=auth-bridge -o jsonpath='{.items[0].status.phase}{" "}{.items[0].status.containerStatuses[0].state.waiting.reason}' || true)
log "auth bridge before the admin Secret exists: $phase"
# negative control for the Keystone-side check itself: against nothing it must fail
expect_fail "a-d: the Keystone-side check fails when Keystone is absent" ks_snapshot "$P1" "$DOMAIN" "$PROJECT" "$ISSUER"

log "Keystone appears (password 1) and the blueprint's admin Secret is created"
ks_init "$P1"; log "init done"; ks_start; log "keystone up"; keystone_endpoints; log "endpoints set"; admin_secret "$P1"; log "admin secret set"
if wait_ready 900; then pass "a2: all five resources Ready after Keystone appeared"; else fail "a2: resources did not become Ready"; fi
if wait_keystone_snapshot 120 "$P1" "$DOMAIN" "$PROJECT" "$ISSUER"; then
  pass "a3: Keystone holds domain/project/identity provider/mapping/protocol: $(jq -c . "$KS_DIR/snapshot.json")"
else fail "a3: Keystone does not hold the objects"; fi
cp "$KS_DIR/snapshot.json" "$KS_DIR/before.json"

# ---- (e) kept data: the instance is deleted and recreated on the same database, key repositories and password
log "kept-data case: Keystone stopped and started again on the same database (same password)"
ids_before=$(for k in $IDENTITY_KINDS; do kubectl -n $NS get "$k.identity.openstack.krateo.io" -o json | jq -r '.items[]|"\(.kind)=\(.status.domain.id // .status.project.id // .status.identity_provider.id // .status.id // "-")"'; done | sort)
ks_stop
expect_fail "e-d: with Keystone stopped the Keystone-side check fails" ks_snapshot "$P1" "$DOMAIN" "$PROJECT" "$ISSUER"
ks_start
sleep 30
if wait_keystone_snapshot 300 "$P1" "$DOMAIN" "$PROJECT" "$ISSUER" && diff <(jq -S . "$KS_DIR/before.json") <(jq -S . "$KS_DIR/snapshot.json"); then
  pass "e1: kept data: Keystone holds the same objects with the same ids after the restart"
else fail "e1: kept-data restart changed or lost objects"; fi
if wait_ready 300; then pass "e2: kept data: all five resources Ready again with no manual step"; else fail "e2: resources not Ready after the kept-data restart"; fi
ids_after=$(for k in $IDENTITY_KINDS; do kubectl -n $NS get "$k.identity.openstack.krateo.io" -o json | jq -r '.items[]|"\(.kind)=\(.status.domain.id // .status.project.id // .status.identity_provider.id // .status.id // "-")"'; done | sort)
[ "$ids_before" = "$ids_after" ] && pass "e3: kept data: the resources' stored ids are unchanged ($(echo "$ids_after" | tr '\n' ' '))" || fail "e3: stored ids changed: before=[$ids_before] after=[$ids_after]"

# ---- (b) Keystone wiped and recreated with a new admin password
log "Keystone is wiped and recreated with a new admin password; the admin Secret follows (as the blueprint does)"
ks_wipe "$P2"
expect_fail "b-d: right after the wipe the check finds nothing (no stale pass)" ks_snapshot "$P2" "$DOMAIN" "$PROJECT" "$ISSUER"
admin_secret "$P2"
# the readiness contract of the bridge: wait until GET /_bridge/auth answers 200 (Keystone accepts the credentials)
if bridge_auth_wait 600; then pass "b0: GET /_bridge/auth answers 200 after the wipe"; else fail "b0: GET /_bridge/auth never answered 200"; fi
if wait_keystone_snapshot 900 "$P2" "$DOMAIN" "$PROJECT" "$ISSUER"; then
  pass "b1: after the wipe Keystone holds every object again with no manual step: $(jq -c . "$KS_DIR/snapshot.json")"
else fail "b1: objects did not come back after the wipe"; cr_states; fi
if [ "$(jq -r .domain "$KS_DIR/before.json")" != "$(jq -r .domain "$KS_DIR/snapshot.json")" ] && [ "$(jq -r .project "$KS_DIR/before.json")" != "$(jq -r .project "$KS_DIR/snapshot.json")" ]; then
  pass "b2: domain and project carry NEW server-generated ids (they were recreated, not found); the resources' stored ids: $(for k in $IDENTITY_KINDS; do kubectl -n $NS get "$k.identity.openstack.krateo.io" -o json | jq -r '.items[]|"\(.kind)=\(.status.domain.id // .status.project.id // .status.identity_provider.id // .status.id // "-")"'; done | tr '\n' ' ')"
else fail "b2: ids unchanged, so this was not a recreate"; fi
if wait_ready 300; then pass "b3: all five resources Ready again"; else fail "b3: resources not Ready after recovery"; fi
# d: the old admin password is rejected by the wiped Keystone, so b1 cannot have passed on stale credentials
expect_fail "b-d: the old admin password no longer works against the recreated Keystone" ks_token "$P1"

controller_logs_dump || true
[ "$FAILED" = 0 ] || { echo "PROOF-RESULT fresh: FAILED"; exit 1; }
echo "PROOF-RESULT fresh: all checks passed"
