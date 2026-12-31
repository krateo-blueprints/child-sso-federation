#!/usr/bin/env bash
# Known defect, oasgen-provider#901: an uncommitted ambiguous create is held, and nothing bounds the wait.
#
# What is held: Keystone answers the first POST to /v3/domains with a 503 WITHOUT having done it (a real Keystone
# behind a fault proxy; only the response is altered). The controller cannot tell whether the create happened, and
# a 5xx on a create is correctly never blindly retried, so the IdentityDomain stays Ready=False
# (CreateOutcomeUnknown) with the external-create-pending marker set, and no second create is sent. The kind's
# findby cannot help: the object was never created, so there is nothing to adopt. The wait has no bound; that is
# the defect. https://github.com/krateo-platformops/oasgen-provider/issues/901
#
# This script PASSES when it sees exactly that hold, so CI states the current behaviour. It FAILS when the hold is
# gone (the create is retried, or the domain appears): oasgen-provider#901 may then be fixed, and the assertion
# below must be changed to prove recovery (all five resources Ready, one domain, one project) instead.
cd "$(dirname "$0")/../../.."
. hack/ci/federation-proof/lib.sh
FAILED=0
ks_install
trap 'rc=$?; dump_state || true; echo "--- fault proxy: $(proxy_stats 2>&1)"; exit $rc' ERR

DOMAIN=keycloak
PROJECT=$(val openstack project)
P1="proof-pw-one-$RANDOM$RANDOM"
cluster_up
ks_init "$P1"; ks_start; keystone_endpoints; admin_secret "$P1"
TOK=$(ks_token "$P1")
proxy_arm before 2; log "armed: the first 2 POSTs to /v3/domains and /v3/projects answer 503 without reaching Keystone"

render "$CHART_DIR" 01-rbac-crd-reader.yaml | kubectl apply -f -
render "$CHART_DIR" 05-account-id-state.yaml | kubectl apply -f -
render "$CHART_DIR" 10-job-preflight-image-freshness.yaml | apply_job_no_wait
JOB=$(kubectl -n $NS get job -o name | grep csso-preflight)
until kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog >/dev/null 2>&1; do sleep 3; done
kog_apply "$(kog_version)" openstack-keystone-kog
kubectl -n $NS wait --for=condition=complete "$JOB" --timeout=15m
assert_versions

DOM=identitydomains.identity.openstack.krateo.io/federation-domain
dstate() { kubectl -n $NS get $DOM -o json 2>/dev/null | jq -c '{ready:((.status.conditions//[])|map(select(.type=="Ready"))|.[0]|{status,reason}),pending:(.metadata.annotations["krateo.io/external-create-pending"] // null)}'; }
kdomains() { curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/domains?name=$DOMAIN" | jq '.domains|length'; }
posts() { grep -c '^REQ POST /v3/domains' "$KS_DIR/proxy.log" 2>/dev/null || true; }
GONE="oasgen-provider#901 may be fixed: the held create is no longer held. Update this assertion to prove recovery (all five resources Ready, one domain, one project) and rename the job."

log "waiting up to 5 minutes for the 503 to be injected and the domain to report CreateOutcomeUnknown"
end=$(( $(date +%s) + 300 ))
until [ "$(proxy_stats | jq .before)" -ge 1 ] && dstate | jq -e '.ready.reason=="CreateOutcomeUnknown"' >/dev/null; do
  [ "$(date +%s)" -ge "$end" ] && break; sleep 5; done
S0=$(dstate); log "IdentityDomain after the fault: $S0"
# observation window: 7 minutes, longer than two resync intervals (180 s), sampled every 20 s
WIN=420; t0=$(date +%s); changed=
while [ $(( $(date +%s) - t0 )) -lt $WIN ]; do
  sleep 20
  s=$(dstate); [ "$s" = "$S0" ] || { changed="$s"; break; }
  [ "$(kdomains)" = 0 ] || { changed="the domain exists at Keystone"; break; }
done
STATS=$(proxy_stats); N=$(posts)
echo "HOLD-STATE start=$S0 end=$(dstate) window=$(( $(date +%s) - t0 ))s fault-counts=$STATS domain-POSTs=$N keystone-domains=$(kdomains)"
[ "$(echo "$STATS" | jq .before)" = 1 ] && [ "$(echo "$STATS" | jq .after)" = 0 ] \
  && pass "h0: the 503 was injected before Keystone and no response was lost after it: $STATS" || fail "h0: fault counts $STATS, want before=1 after=0"
[ "$(kdomains)" = 0 ] && pass "h1: Keystone has no domain named $DOMAIN" || fail "h1: Keystone holds a domain named $DOMAIN. $GONE"
echo "$S0" | jq -e '.ready.status=="False" and .ready.reason=="CreateOutcomeUnknown" and (.pending!=null)' >/dev/null \
  && pass "h2: IdentityDomain Ready=False, reason CreateOutcomeUnknown, external-create-pending set: $S0" || fail "h2: IdentityDomain is $S0. $GONE"
[ -z "$changed" ] && pass "h3: the state did not change during the $WIN s window" || fail "h3: the state changed during the window ($changed). $GONE"
[ "$N" = 1 ] && pass "h4: exactly one create was sent to /v3/domains; none was dispatched again in the window" || fail "h4: $N creates were sent to /v3/domains. $GONE"
print_requests
[ "$FAILED" = 0 ] || { echo "PROOF-RESULT hold: FAILED"; exit 1; }
echo "PROOF-RESULT hold: the known hold (oasgen-provider#901) is present, as asserted"
