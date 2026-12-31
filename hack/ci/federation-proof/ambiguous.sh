#!/usr/bin/env bash
# Case (f): an ambiguous create recovers. Usage: ambiguous.sh before|after|control
#   before   (dispatch-only measurement; the default run uses hold.sh, known defect oasgen-provider#901) Keystone answers the first 2 POSTs to /v3/domains and /v3/projects with 503 WITHOUT having done
#            them (a real Keystone behind a fault proxy: only the response is altered, Keystone is not stubbed).
#   after    Keystone commits the first 2 creates but the caller gets a 502 (response lost).
#   control  no fault; a project with the SAME NAME exists in ANOTHER domain beforehand and must not be adopted.
# Expected to FAIL on the keystone KOG 0.4.3 (the kinds have no findby): the baseline recorded in the PR.
cd "$(dirname "$0")/../../.."
. hack/ci/federation-proof/lib.sh
FAILED=0
V=${1:?variant}
[ "$V" = after ] && ATTRIBUTE=1   # attribute every Keystone request to the controller pod that sent it
ks_install
trap 'rc=$?; dump_state || true; [ "${ATTRIBUTE:-}" = 1 ] && { cat "$KS_DIR/attr.log" 2>/dev/null; print_attributed || true; check_prediction || true; }; echo "--- fault proxy: $(proxy_stats 2>&1)"; exit $rc' ERR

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
render "$CHART_DIR" 05-account-id-state.yaml | kubectl apply -f -
render "$CHART_DIR" 10-job-preflight-image-freshness.yaml | apply_job_no_wait
JOB=$(kubectl -n $NS get job -o name | grep csso-preflight)
until kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog >/dev/null 2>&1; do sleep 3; done
if [ "${ATTRIBUTE:-}" = 1 ]; then attr_install > "$KS_DIR/attr.log" 2>&1 & ATTR_PID=$!; fi
kog_apply "$(kog_version)" openstack-keystone-kog
IDP=identityfederationproviders.identity.openstack.krateo.io/keycloak
# the identity provider's own trail: annotations and Ready condition, one line per change
( last=; while :; do
    j=$(kubectl -n $NS get $IDP -o json 2>/dev/null) && c=$(echo "$j" | jq -c '{ann:((.metadata.annotations//{})|with_entries(select(.key|startswith("krateo.io/")))),ready:((.status.conditions//[])|map(select(.type=="Ready"))|.[0]|{reason,message:(.message//""|.[0:140])}),deleting:.metadata.deletionTimestamp}')
    [ -n "${c:-}" ] && [ "$c" != "$last" ] && { echo "IDP-TRAIL $(date -u +%H:%M:%S) $c"; last=$c; }
    sleep 3; done ) > "$KS_DIR/idp-trail.log" 2>&1 &
TRAIL_PID=$!
kubectl -n $NS wait --for=condition=complete "$JOB" --timeout=15m
assert_versions

D0=
if [ "$V" = after ]; then
  log "waiting for the lost-response faults to be injected, then reading what Keystone committed"
  end=$(( $(date +%s) + 240 ))
  until [ "$(proxy_stats | jq .after)" -ge 1 ] || [ "$(date +%s)" -ge "$end" ]; do sleep 5; done
  D0=$(curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/domains?name=$DOMAIN" | jq -r '.domains[0].id // empty')
  P0=
  for i in $(seq 1 24); do
    [ -n "$D0" ] && P0=$(curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/projects?name=$PROJECT&domain_id=$D0" | jq -r '.projects[0].id // empty')
    [ -n "$P0" ] && break; sleep 5
  done
  log "after the lost responses Keystone already holds domain id=${D0:-<none>} project id=${P0:-<none>}"
fi

log "waiting up to 10 minutes for the resources to recover"
if wait_ready 600; then pass "f1[$V]: all five resources Ready"; else fail "f1[$V]: resources did not become Ready"
  if [ "$V" = after ]; then
    # (a) the stuck identity provider: the four create markers, verbatim, and the evaluation of main's predicate lastCreatePassDeclined
    j=$(kubectl -n $NS get $IDP -o json)
    A=$(echo "$j" | jq -c '.metadata.annotations//{}')
    for k in pending not-requested succeeded failed; do echo "IDP-MARKER external-create-$k=[$(echo "$A" | jq -r --arg k "krateo.io/external-create-$k" '.[$k] // "absent"')]"; done
    echo "IDP-READY $(echo "$j" | jq -c '(.status.conditions//[])|map(select(.type=="Ready"))|.[0]|{status,reason,message}')"
    echo "$A" | python3 -c '
import sys,json,datetime as d
a=json.load(sys.stdin)
def t(k):
    v=a.get("krateo.io/external-create-"+k)
    return d.datetime.strptime(v.split(".")[0].rstrip("Z"),"%Y-%m-%dT%H:%M:%S") if v else None
p,n,s,f=t("pending"),t("not-requested"),t("succeeded"),t("failed")
c1=n is not None
c2=n is not None and (p is None or not n<p)
c3=n is not None and all(x is None or n>x for x in (s,f))
print("IDP-PREDICATE lastCreatePassDeclined: not-requested-set=%s not-earlier-than-pending(tie ok)=%s strictly-later-than-succeeded-and-failed(absent ok)=%s => %s"%(c1,c2,c3,c1 and c2 and c3))'
    # (b) remove ONLY external-create-not-requested and measure
    B0=$(date +%s); echo "IDP-RECOVERY removing only krateo.io/external-create-not-requested at $(date -u +%H:%M:%S)"
    kubectl -n $NS annotate $IDP krateo.io/external-create-not-requested-
    bd=0; for i in $(seq 1 120); do
      st=$(kubectl -n $NS get $IDP -o json | jq -r '(.status.conditions//[])|map(select(.type=="Ready"))|.[0].status // "-"')
      [ "$st" = True ] && { bd=1; break; }; sleep 5; done
    echo "IDP-RECOVERY identity provider Ready=$bd after $(( $(date +%s)-B0 ))s; annotations now: $(kubectl -n $NS get $IDP -o json | jq -c '.metadata.annotations//{}|with_entries(select(.key|startswith("krateo.io/external")))')"
    pr=0; for i in $(seq 1 120); do
      kubectl -n $NS get identityfederationprotocols.identity.openstack.krateo.io/keycloak-openid -o json 2>/dev/null | jq -e '(.status.conditions//[])|any(.type=="Ready" and .status=="True")' >/dev/null && { pr=1; break; }; sleep 5; done
    echo "IDP-RECOVERY protocol Ready=$pr after $(( $(date +%s)-B0 ))s total"
    cr_states | sed 's/^/idp-recovery-state: /'
  fi
fi
cr_states | sed "s/^/f-state[$V]: /"
STATS=$(proxy_stats); log "faults injected: $STATS"
case $V in
  before) [ "$(echo "$STATS" | jq .before)" -ge 1 ] && pass "f0[$V]: the fault was really injected: $STATS" || fail "f0[$V]: no fault injected: $STATS";;
  after)  [ "$(echo "$STATS" | jq .after)" -ge 1 ] && pass "f0[$V]: the fault was really injected: $STATS" || fail "f0[$V]: no fault injected: $STATS";;
esac

BD=-; BP=-
[ "$V" = after ] && { BD=${D0:--}; BP=${P0:--}; }
assert_single "f[$V]" "$P1" "$DOMAIN" "$PROJECT" "$BD" "$BP"
did=$ASSERT_DID; spro=$(kubectl -n $NS get identityprojects.identity.openstack.krateo.io federation-project -o jsonpath='{.status.project.id}' 2>/dev/null || true)
if [ "$V" = control ]; then
  still=$(curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/projects/$OTHER_PROJECT" | jq -r '.project.id // empty')
  [ "$still" = "$OTHER_PROJECT" ] && [ "$spro" != "$OTHER_PROJECT" ] \
    && pass "f-control: the same-named project in another domain ($OTHER_PROJECT) was not adopted: the resource holds ${spro:-<none>}" \
    || fail "f-control: other-domain project=[$still] resource project id=[$spro]"
  tot=$(ks_count "$P1" projects "$PROJECT")
  [ "$tot" = 2 ] && pass "f-control: two projects of that name exist, one per domain, none deleted" || fail "f-control: $tot projects named $PROJECT"
fi
[ "$V" = control ] || count_control "f[$V]" "$P1" "$PROJECT" "$did"
for k in identitydomains/federation-domain identityprojects/federation-project; do
  echo "PROOF-META $k annotations: $(kubectl -n $NS get ${k%%/*}.identity.openstack.krateo.io/${k#*/} -o json 2>/dev/null | jq -c '.metadata.annotations//{}')"
  echo "PROOF-META $k conditions: $(kubectl -n $NS get ${k%%/*}.identity.openstack.krateo.io/${k#*/} -o json 2>/dev/null | jq -c '[.status.conditions[]?|{type,status,reason,message:(.message//""|.[0:160])}]')"
done
for k in identitydomains/federation-domain identityprojects/federation-project; do
  ann=$(kubectl -n $NS get ${k%%/*}.identity.openstack.krateo.io/${k#*/} -o json 2>/dev/null | jq -c '.metadata.annotations//{}')
  sig=$(echo "$ann" | jq -r '."krateo.io/latched-absence-signature" // empty'); rep=$(echo "$ann" | jq -r '."krateo.io/latched-absence-repeats" // empty'); pend=$(echo "$ann" | jq -r '."krateo.io/external-create-pending" // empty')
  echo "PROOF-LATCH $k latched-absence-signature=[$sig] latched-absence-repeats=[$rep] external-create-pending=[$pend]"
  if [ -n "$sig" ] && [ -n "$rep" ]; then echo "LATCH-CONFIRMED $k"; else echo "LATCH-NOT-FOUND $k; all annotations: $ann"; fi
done
kill "$TRAIL_PID" 2>/dev/null || true
sed 's/^/IDP-TRAIL-LINE /' "$KS_DIR/idp-trail.log"
kubectl -n $NS get events --field-selector "involvedObject.name=keycloak,involvedObject.kind=IdentityFederationProvider" --sort-by=.metadata.creationTimestamp -o json | jq -r '.items[]|"IDP-EVENT \(.firstTimestamp // .eventTime) x\(.count//1) \(.type) \(.reason) \((.message//"")[0:300])"'
IDPPOD=$(kubectl -n $NS get pods -o name | grep identity-provider-controller | head -1)
kubectl -n $NS logs "$IDPPOD" 2>/dev/null | grep -a -i -E 'not requested|create|lookup|keycloak' | cut -c1-420 | sed 's/^/IDP-LOG /' | head -60
print_requests
if [ "${ATTRIBUTE:-}" = 1 ]; then wait "$ATTR_PID" || true; cat "$KS_DIR/attr.log"; print_attributed; check_prediction; fi
[ "$FAILED" = 0 ] || { echo "PROOF-RESULT ambiguous[$V]: FAILED"; exit 1; }
echo "PROOF-RESULT ambiguous[$V]: all checks passed"
