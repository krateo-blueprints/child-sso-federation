#!/usr/bin/env bash
# Case (g): manual recovery after a 5xx before the create. Usage: recovery.sh
# The fault proxy answers the first POST /v3/domains with a 503 and never forwards it, so Keystone has no domain.
# The job waits for the latch to show, runs the RECOVERY_STEPS placeholder, then asserts the end state.
# RECOVERY_STEPS defaults to hack/ci/federation-proof/recovery-steps.sh (workflow_dispatch input recovery_steps
# names another file in the repository).
cd "$(dirname "$0")/../../.."
. hack/ci/federation-proof/lib.sh
FAILED=0
ks_install
trap 'rc=$?; dump_state || true; echo "--- fault proxy: $(proxy_stats 2>&1)"; exit $rc' ERR

DOMAIN=keycloak
PROJECT=$(val openstack project)
ISSUER="https://keycloak.$(val baseHost)/realms/krateo"
P1="proof-pw-one-$RANDOM$RANDOM"
STEPS=${RECOVERY_STEPS:-hack/ci/federation-proof/recovery-steps.sh}
cluster_up
ks_init "$P1"; ks_start; keystone_endpoints; admin_secret "$P1"
TOK=$(ks_token "$P1")

proxy_arm before 1; log "armed: the first POST /v3/domains answers 503 and never reaches Keystone"
render "$CHART_DIR" 01-rbac-crd-reader.yaml | kubectl apply -f -
render "$CHART_DIR" 05-account-id-state.yaml | kubectl apply -f -
render "$CHART_DIR" 10-job-preflight-image-freshness.yaml | apply_job_no_wait
JOB=$(kubectl -n $NS get job -o name | grep csso-preflight)
until kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog >/dev/null 2>&1; do sleep 3; done
kog_apply "$(kog_version)" openstack-keystone-kog
kubectl -n $NS wait --for=condition=complete "$JOB" --timeout=15m
assert_versions

DOM=identitydomains.identity.openstack.krateo.io/federation-domain
latch() { kubectl -n $NS get $DOM -o json 2>/dev/null | jq -c '.metadata.annotations//{}'; }
log "waiting up to 10 minutes for the latch annotations on the IdentityDomain"
end=$(( $(date +%s) + 600 )); sig=; rep=
until [ -n "$sig" ] && [ -n "$rep" ] || [ "$(date +%s)" -ge "$end" ]; do
  ann=$(latch); sig=$(echo "$ann" | jq -r '."krateo.io/latched-absence-signature" // empty'); rep=$(echo "$ann" | jq -r '."krateo.io/latched-absence-repeats" // empty'); sleep 10
done
echo "PROOF-LATCH $DOM latched-absence-signature=[$sig] latched-absence-repeats=[$rep] external-create-pending=[$(echo "$ann" | jq -r '."krateo.io/external-create-pending" // empty')]"
if [ -n "$sig" ] && [ -n "$rep" ]; then echo "LATCH-CONFIRMED"; else echo "LATCH-NOT-FOUND; all annotations: $ann"; fi
cr_states | sed 's/^/g-state-before-recovery: /'
log "faults injected: $(proxy_stats)"

# ---- RECOVERY_STEPS placeholder
if [ -f "$STEPS" ] && grep -qvE '^\s*(#|$)' "$STEPS"; then
  T0=$(date +%s); PRE=$(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true)
  echo "RECOVERY-START steps=$STEPS"
  . "$STEPS" || fail "g-recovery: the recovery steps stopped (see the lines above)"
else
  T0=$(date +%s); PRE=$(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true)
  echo "RECOVERY-NOT-PROVIDED: $STEPS holds no commands"
  fail "g-recovery: RECOVERY_STEPS not provided (the steps come from the rest-dynamic-controller owners)"
fi

# ---- assertions after the recovery
if wait_ready 600; then T1=$(date +%s); pass "g1: all five resources Ready, $((T1-T0)) seconds after recovery start"; else T1=$(date +%s); fail "g1: not Ready $((T1-T0)) seconds after recovery start"; fi
POST=$(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true)
echo "PROOF-TIMING recovery start to Ready: $((T1-T0))s; domain create attempts seen by Keystone's front since recovery start: $((POST-PRE))"
cr_states | sed 's/^/g-state: /'
assert_single "g" "$P1" "$DOMAIN" "$PROJECT" - -
[ "$(kubectl -n $NS get identityprojects.identity.openstack.krateo.io federation-project -o json | jq -r '(.status.conditions//[])|map(select(.type=="Ready"))|.[0].status//"-"')" = True ] \
  && pass "g2: the IdentityProject is Ready" || fail "g2: the IdentityProject is not Ready"
count_control "g" "$P1" "$PROJECT" "$ASSERT_DID"
print_requests
[ "$FAILED" = 0 ] || { echo "PROOF-RESULT recovery: FAILED"; exit 1; }
echo "PROOF-RESULT recovery: all checks passed"
