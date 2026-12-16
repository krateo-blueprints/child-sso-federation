#!/usr/bin/env bash
# Case (f): an ambiguous create recovers. Usage: ambiguous.sh before|after|control
#   before   Keystone answers the first 2 POSTs to /v3/domains and /v3/projects with 503 WITHOUT having done
#            them (a real Keystone behind a fault proxy: only the response is altered, Keystone is not stubbed).
#   after    Keystone commits the first 2 creates but the caller gets a 502 (response lost).
#   control  no fault; a project with the SAME NAME exists in ANOTHER domain beforehand and must not be adopted.
# Expected to FAIL on the keystone KOG 0.4.3 (the kinds have no findby): the baseline recorded in the PR.
cd "$(dirname "$0")/../../.."
. hack/ci/federation-proof/lib.sh
FAILED=0
V=${1:?variant}
ks_install
trap 'rc=$?; dump_state || true; echo "--- fault proxy: $(proxy_stats 2>&1)"; exit $rc' ERR

DOMAIN=keycloak
PROJECT=$(val openstack project)
ISSUER="https://keycloak.$(val baseHost)/realms/krateo"
P1="proof-pw-one-$RANDOM$RANDOM"
cluster_up
ks_init "$P1"; ks_start; keystone_endpoints; admin_secret "$P1"

TOK=$(ks_token "$P1")
post() { curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" -H 'Content-Type: application/json' -X POST "$KS_LOCAL/$1" -d "$2"; }
OTHER_PROJECT=
case $V in
  before|after) proxy_arm "$V" 2; log "armed: first 2 POSTs to /v3/domains and /v3/projects fail ($V)";;
  control)
    odom=$(post domains '{"domain":{"name":"other-domain"}}' | jq -r .domain.id)
    OTHER_PROJECT=$(post projects '{"project":{"name":"'"$PROJECT"'","domain_id":"'"$odom"'"}}' | jq -r .project.id)
    log "control: project $PROJECT already exists in another domain ($odom) with id $OTHER_PROJECT";;
esac

render "$CHART_DIR" 01-rbac-crd-reader.yaml | kubectl apply -f -
render "$CHART_DIR" 10-job-preflight-image-freshness.yaml | apply_job_no_wait
JOB=$(kubectl -n $NS get job -o name | grep csso-preflight)
until kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog >/dev/null 2>&1; do sleep 3; done
kog_apply "$(kog_version)" openstack-keystone-kog
kubectl -n $NS wait --for=condition=complete "$JOB" --timeout=15m

D0=
if [ "$V" = after ]; then
  log "waiting for the lost-response faults to be injected, then reading what Keystone committed"
  end=$(( $(date +%s) + 240 ))
  until [ "$(proxy_stats | jq .after)" -ge 2 ] || [ "$(date +%s)" -ge "$end" ]; do sleep 5; done
  D0=$(curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/domains?name=$DOMAIN" | jq -r '.domains[0].id // empty')
  log "after the lost response Keystone already holds domain id=${D0:-<none>}"
fi

log "waiting up to 5 minutes for the resources to recover"
if wait_ready 300; then pass "f1[$V]: all five resources Ready"; else fail "f1[$V]: resources did not become Ready"; fi
cr_states | sed "s/^/f-state[$V]: /"
STATS=$(proxy_stats); log "faults injected: $STATS"
case $V in
  before) [ "$(echo "$STATS" | jq .before)" -ge 2 ] && pass "f0[$V]: the fault was really injected: $STATS" || fail "f0[$V]: no fault injected: $STATS";;
  after)  [ "$(echo "$STATS" | jq .after)" -ge 2 ] && pass "f0[$V]: the fault was really injected: $STATS" || fail "f0[$V]: no fault injected: $STATS";;
esac

ndom=$(ks_count "$P1" domains "$DOMAIN")
did=$(curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/domains?name=$DOMAIN" | jq -r '.domains[0].id // empty')
nproj=$([ -n "$did" ] && ks_count "$P1" projects "$PROJECT" "$did" || echo 0)
[ "$ndom" = 1 ] && pass "f2[$V]: exactly one domain named $DOMAIN in Keystone" || fail "f2[$V]: $ndom domains named $DOMAIN"
[ "$nproj" = 1 ] && pass "f3[$V]: exactly one project named $PROJECT in domain $DOMAIN" || fail "f3[$V]: $nproj projects named $PROJECT in $DOMAIN"
sdom=$(kubectl -n $NS get identitydomains.identity.openstack.krateo.io federation-domain -o jsonpath='{.status.domain.id}' 2>/dev/null || true)
spro=$(kubectl -n $NS get identityprojects.identity.openstack.krateo.io federation-project -o jsonpath='{.status.project.id}' 2>/dev/null || true)
pid=$(curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/projects?name=$PROJECT&domain_id=${did:-none}" | jq -r '.projects[0].id // empty')
[ -n "$did" ] && [ "$sdom" = "$did" ] && [ -n "$pid" ] && [ "$spro" = "$pid" ] \
  && pass "f4[$V]: the resources' stored ids are Keystone's ids (domain $sdom, project $spro)" \
  || fail "f4[$V]: stored ids differ from Keystone: domain cr=[$sdom] ks=[$did]; project cr=[$spro] ks=[$pid]"
[ "$V" = after ] && { [ -n "$D0" ] && [ "$D0" = "$did" ] && pass "f5[after]: the domain Keystone committed was adopted (same id $D0), nothing deleted or recreated" || fail "f5[after]: domain committed=[$D0] final=[$did]"; }
if [ "$V" = control ]; then
  still=$(curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/projects/$OTHER_PROJECT" | jq -r '.project.id // empty')
  [ "$still" = "$OTHER_PROJECT" ] && [ "$spro" != "$OTHER_PROJECT" ] \
    && pass "f-control: the same-named project in another domain ($OTHER_PROJECT) was not adopted: the resource holds ${spro:-<none>}" \
    || fail "f-control: other-domain project=[$still] resource project id=[$spro]"
  tot=$(ks_count "$P1" projects "$PROJECT")
  [ "$tot" = 2 ] && pass "f-control: two projects of that name exist, one per domain, none deleted" || fail "f-control: $tot projects named $PROJECT"
fi
[ "$FAILED" = 0 ] || { echo "PROOF-RESULT ambiguous[$V]: FAILED"; exit 1; }
echo "PROOF-RESULT ambiguous[$V]: all checks passed"
