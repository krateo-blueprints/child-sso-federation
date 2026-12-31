#!/usr/bin/env bash
# Proves (c): a child set up by the RELEASED chart (whose job 70 created the domain, project, identity
# provider, mapping and protocol through the Keystone REST API, and whose keystone KOG is 0.2.3 on
# keystone-clouds) is upgraded to this chart. The objects are adopted without a 409 or a duplicate, and
# nothing in Keystone is deleted. Negative controls (d) show the detectors can trip.
cd "$(dirname "$0")/../../.."
. hack/ci/federation-proof/lib.sh
FAILED=0
ks_install
trap 'rc=$?; dump_state || true; exit $rc' ERR

DOMAIN=keycloak
PROJECT=$(val openstack project)
ISSUER="https://keycloak.$(val baseHost)/realms/krateo"
P1="proof-pw-one-$RANDOM$RANDOM"
REL="oci://ghcr.io/krateo-blueprints/charts/child-sso-federation"
OLD_KOG=0.2.3

cluster_up
ks_init "$P1"; ks_start; keystone_endpoints; admin_secret "$P1"

log "released chart $RELEASED_VERSION: run its job 70 (federation over the Keystone REST API)"
helm pull "$REL" --version "$RELEASED_VERSION" --untar --untardir "$KS_DIR/released"
OLD="$KS_DIR/released/child-sso-federation"
render "$OLD" 01-rbac-crd-reader.yaml | kubectl apply -f -
render "$OLD" 70-job-keystone-federation.yaml | apply_job_no_wait
kubectl -n $NS wait --for=condition=complete job -l app.kubernetes.io/name=child-sso-federation --timeout=5m \
  || { kubectl -n $NS logs -l app.kubernetes.io/name=child-sso-federation --tail=40; false; }
kubectl -n $NS get secret keystone-clouds -o name >/dev/null && pass "c0: released job 70 wrote keystone-clouds (the pre-state this PR removes)"
ks_snapshot "$P1" "$DOMAIN" "$PROJECT" "$ISSUER" > "$KS_DIR/pre.json" \
  && pass "c1: pre-state in Keystone created by the released chart: $(jq -c . "$KS_DIR/pre.json")" || fail "c1: the released chart did not create the objects"

log "released chart job 10 + KOG $OLD_KOG on keystone-clouds"
render "$OLD" 10-job-preflight-image-freshness.yaml | apply_job_no_wait
until kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog >/dev/null 2>&1; do sleep 3; done
kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog -o json | jq -c '.spec.authBridge'
kog_apply "$OLD_KOG" openstack-keystone-kog
kubectl -n $NS rollout status deploy -l app.kubernetes.io/component=auth-bridge --timeout=5m
pass "c2: released KOG $OLD_KOG running on keystone-clouds"
kubectl -n $NS delete job -l app.kubernetes.io/name=child-sso-federation --ignore-not-found >/dev/null
# the released job 10 is stuck waiting for the KOG's CRDs the released chart never needed: not part of the pre-state
kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog -o json | jq -c '.spec.restdefinitions|keys'

log "upgrade: this chart's job 10 (KOG $(kog_version)) over the same Keystone"
render "$CHART_DIR" 05-account-id-state.yaml | kubectl apply -f -
render "$CHART_DIR" 10-job-preflight-image-freshness.yaml | apply_job_no_wait
JOB=$(kubectl -n $NS get job -o name | grep csso-preflight | tail -1)
# the same Composition object, now at the new apiVersion with the new spec (the same object an upgrade patches)
until [ -n "$(kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog -o jsonpath='{.spec.authBridge.openrcSecret}' 2>/dev/null)" ]; do sleep 3; done
kog_apply "$(kog_version)" openstack-keystone-kog
kubectl -n $NS wait --for=condition=complete "$JOB" --timeout=15m
assert_versions
n=$(for k in $IDENTITY_KINDS; do kubectl -n $NS get "$k.identity.openstack.krateo.io" -o name; done | wc -l)
[ "$n" = 5 ] && pass "c3: this chart's job 10 declared the five federation resources over the live child" || fail "c3: expected 5 resources, found $n"

log "waiting up to 4 minutes for every resource to be Ready (adopted)"
if wait_ready 240; then pass "c4: all five resources Ready: adopted without a conflict"
else fail "c4: resources not Ready after the upgrade (see states above)"; cr_states; fi
cr_states | sed 's/^/c-state: /'

ks_snapshot "$P1" "$DOMAIN" "$PROJECT" "$ISSUER" > "$KS_DIR/post.json" || fail "c5: Keystone lost an object during the upgrade"
if diff <(jq -S . "$KS_DIR/pre.json") <(jq -S . "$KS_DIR/post.json"); then pass "c5: every object in Keystone is the same object after the upgrade (same ids): nothing deleted or recreated"
else fail "c5: Keystone's objects changed during the upgrade"; fi
ndom=$(curl -fsS -H "X-Auth-Token: $(ks_token "$P1")" "$KS_LOCAL/domains?name=$DOMAIN" | jq '.domains|length')
nproj=$(curl -fsS -H "X-Auth-Token: $(ks_token "$P1")" "$KS_LOCAL/projects?name=$PROJECT" | jq '.projects|length')
[ "$ndom" = 1 ] && [ "$nproj" = 1 ] && pass "c6: one domain and one project of those names (no duplicate)" || fail "c6: domains=$ndom projects=$nproj"

assert_single c-ids "$P1" "$DOMAIN" "$PROJECT" "$(jq -r .domain "$KS_DIR/pre.json")" "$(jq -r .project "$KS_DIR/pre.json")"
count_control c "$P1" "$PROJECT" "$ASSERT_DID"

# ---- (d) negative controls
log "negative controls"
# the premise of a conflict is real: creating the domain a second time IS refused by Keystone
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "X-Auth-Token: $(ks_token "$P1")" -H 'Content-Type: application/json' "$KS_LOCAL/domains" -d '{"domain":{"name":"'"$DOMAIN"'"}}')
[ "$code" = 409 ] && pass "c-d1: a second create of the domain is answered 409 by Keystone (the conflict this test is about is real)" || fail "c-d1: duplicate create answered $code, not 409"
# the 'nothing deleted' detector trips when an object is missing
jq 'del(.project)' "$KS_DIR/post.json" > "$KS_DIR/post-missing.json"
expect_fail "c-d2: the unchanged-ids comparison trips when an object is gone" diff <(jq -S . "$KS_DIR/pre.json") <(jq -S . "$KS_DIR/post-missing.json")
# the Keystone-side check trips when the identity provider points at another domain
curl -fsS -o /dev/null -X PATCH -H "X-Auth-Token: $(ks_token "$P1")" -H 'Content-Type: application/json' "$KS_LOCAL/projects/$(jq -r .project "$KS_DIR/post.json")" -d '{"project":{"name":"renamed-by-control"}}'
expect_fail "c-d3: the check trips when the project is not what the chart declares" ks_snapshot "$P1" "$DOMAIN" "$PROJECT" "$ISSUER"

print_requests
[ "$FAILED" = 0 ] || { echo "PROOF-RESULT upgrade: FAILED"; exit 1; }
echo "PROOF-RESULT upgrade: all checks passed"
