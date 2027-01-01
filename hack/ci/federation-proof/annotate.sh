#!/usr/bin/env bash
# Case (h): remove only krateo.io/external-create-pending from the stuck IdentityDomain and watch. Usage: annotate.sh
# Start from case (g)'s stuck state (the first POST /v3/domains answered 503 without reaching Keystone, the
# IdentityDomain sits in the unknown-outcome state). Then delete the stuck object (`domain`: the IdentityDomain
# only; `set`: all five federation resources; the parent composition itself is a stub in CI), re-apply it
# unchanged, and record what happens. Every Keystone call is attributed to the controller pod that sent it.
cd "$(dirname "$0")/../../.."
. hack/ci/federation-proof/lib.sh
FAILED=0
ATTRIBUTE=1
ks_install
trap 'rc=$?; dump_state || true; [ -f "$KS_DIR/calls.log" ] || true; print_attributed || true; exit $rc' ERR

DOMAIN=keycloak
PROJECT=$(val openstack project)
P1="proof-pw-one-$RANDOM$RANDOM"
cluster_up
ks_init "$P1"; ks_start; keystone_endpoints; admin_secret "$P1"
TOK=$(ks_token "$P1")
get() { curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/$1"; }

proxy_arm before 1; log "armed: the first POST /v3/domains answers 503 and never reaches Keystone"
render "$CHART_DIR" 01-rbac-crd-reader.yaml | kubectl apply -f -
render "$CHART_DIR" 05-account-id-state.yaml | kubectl apply -f -
render "$CHART_DIR" 10-job-preflight-image-freshness.yaml | apply_job_no_wait
JOB=$(kubectl -n $NS get job -o name | grep csso-preflight)
until kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog >/dev/null 2>&1; do sleep 3; done
attr_install > "$KS_DIR/attr.log" 2>&1 & ATTR_PID=$!
kog_apply "$(kog_version)" openstack-keystone-kog
kubectl -n $NS wait --for=condition=complete "$JOB" --timeout=15m
assert_versions

GK=identitydomains.identity.openstack.krateo.io
RES="identitydomains/federation-domain identityprojects/federation-project identityfederationproviders/keycloak identitymappings/keycloak-mapping identityfederationprotocols/keycloak-openid"
R=$GK/federation-domain
cond() { kubectl -n $NS get $R -o json 2>/dev/null | jq -r '(.status.conditions//[])|map(select(.type=="Ready"))|.[0]|"\(.status)/\(.reason)"'; }
log "waiting up to 5 minutes for the stuck state (unknown outcome on the IdentityDomain)"
end=$(( $(date +%s) + 300 ))
until kubectl -n $NS get $R -o json 2>/dev/null | jq -e '.metadata.annotations|has("krateo.io/external-create-pending")' >/dev/null || [ "$(date +%s)" -ge "$end" ]; do sleep 5; done
sleep 20
echo "H-STUCK annotations=$(kubectl -n $NS get $R -o json | jq -c '.metadata.annotations//{}') ready=$(cond) faults=$(proxy_stats)"
echo "H-STUCK project: $(kubectl -n $NS get identityprojects.identity.openstack.krateo.io/federation-project -o json | jq -c '{annotations:(.metadata.annotations//{}),ready:((.status.conditions//[])|map(select(.type=="Ready"))|.[0]|{status,reason})}')"


# ---- step 1: is there a domain at Keystone? (credentials stay in the runner)
ND=$(get "domains?name=$DOMAIN" | jq '.domains|length')
echo "H-QUERY domains named $DOMAIN at Keystone: $ND"
if [ "$ND" != 0 ]; then echo "H-CREATE-LANDED: a domain named $DOMAIN exists; stopping, not clearing (it would create a duplicate)"; echo "PROOF-RESULT annotate: STOPPED"; exit 1; fi
# ---- step 2: remove that one annotation and nothing else
T0=$(python3 -c 'import time;print(time.time())'); ATTR_SINCE=$T0; S0=$(date +%s)
POST0=$(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true)
kubectl -n $NS annotate $R krateo.io/external-create-pending-
echo "H-ANNOTATED removed only krateo.io/external-create-pending; annotations now: $(kubectl -n $NS get $R -o json | jq -c '.metadata.annotations//{}'); conditions: $(kubectl -n $NS get $R -o json | jq -c '[(.status.conditions//[])[]|{type,status,reason}]')"
# ---- step 3: watch 10 minutes
ready=0; RS=; last=
for i in $(seq 1 120); do
  c="$(cond) posts=$(( $(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true) - POST0 )) domains=$(get "domains?name=$DOMAIN" | jq '.domains|length') pending-annotation=$(kubectl -n $NS get $R -o json | jq -r '.metadata.annotations|has("krateo.io/external-create-pending")')"
  [ "$c" != "$last" ] && { echo "H-WATCH t+$(( $(date +%s) - S0 ))s $c"; last=$c; }
  if kubectl -n $NS get $R -o json | jq -e '(.status.conditions//[])|any(.type=="Ready" and .status=="True")' >/dev/null 2>&1; then [ -z "$RS" ] && RS=$(( $(date +%s) - S0 )); ready=1; [ $(( $(date +%s) - S0 - RS )) -ge 60 ] && break; fi
  sleep 5
done
POST1=$(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true); POSTS=$((POST1-POST0))
ND=$(get "domains?name=$DOMAIN" | jq '.domains|length')
echo "H-RESULT domain Ready=$ready seconds-to-Ready=${RS:-never}; POST /v3/domains at the proxy since the annotation was removed: $POSTS; domains named $DOMAIN at Keystone: $ND; final condition: $(cond)"
kubectl -n $NS get $R -o json | jq -r '(.status.conditions//[])|map(select(.status!="True"))|.[0].message//""' | cut -c1-300 | sed 's/^/H-MESSAGE /'
if [ "$ND" -gt 1 ]; then echo "H-DUPLICATE: $ND domains at Keystone"; fi
if [ -n "${KOG_REF:-}" ]; then
  [ "$POSTS" = 1 ] && [ $ready = 1 ] && echo "H-PREDICTION-HOLDS (c542c2a: exactly 1 POST, then Ready)" || echo "H-PREDICTION-FAILS (c542c2a expected exactly 1 POST then Ready; saw posts=$POSTS ready=$ready)"
else
  [ "$POSTS" = 0 ] && [ "$ND" = 0 ] && echo "H-PREDICTION-HOLDS (0.4.3: zero POSTs, converged with no domain: Ready=$ready)" || echo "H-PREDICTION-FAILS (0.4.3 expected zero POSTs and no domain; saw posts=$POSTS domains=$ND ready=$ready)"
fi
# the latched project: does it recover on its own?
pready=0; for i in $(seq 1 60); do kubectl -n $NS get identityprojects.identity.openstack.krateo.io/federation-project -o json 2>/dev/null | jq -e '(.status.conditions//[])|any(.type=="Ready" and .status=="True")' >/dev/null && { pready=1; break; }; sleep 5; done
echo "H-PROJECT Ready=$pready; annotations: $(kubectl -n $NS get identityprojects.identity.openstack.krateo.io/federation-project -o json | jq -c '.metadata.annotations//{}'); projects named $PROJECT at Keystone: $(get "projects?name=$PROJECT" | jq '.projects|length')"
cr_states | sed 's/^/h-state: /'
wait "$ATTR_PID" || true; cat "$KS_DIR/attr.log"; print_attributed
echo "H-POSTS-ATTRIBUTED $(kubectl -n $NS logs attr-logger 2>/dev/null | grep '^CALL ' | awk -v s="$T0" '$2>=s && $5=="POST" && $6=="/domains"' | wc -l | tr -d ' ')"
print_requests
echo "PROOF-RESULT annotate: done"
