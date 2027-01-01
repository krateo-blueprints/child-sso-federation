#!/usr/bin/env bash
# Cases (g3)/(g4): measurement of deleting an IdentityDomain. Usage: delete.sh healthy|cleared
#   healthy (g3): a normally created, Ready domain (status.domain.id set, no create-pending) is deleted.
#   cleared (g4): the wedged delete of (g2) on a stuck domain; then ONLY krateo.io/external-create-pending is removed.
# (older header follows) delete-and-recreate after a 503, create outcome UNKNOWN. A MEASUREMENT, not a recovery procedure and
# not a claim that delete-and-recreate is safe. NOT covered: the sibling where the create SUCCEEDED but no id reached
# status (a widened findby could then delete another scope's object): a different precondition.
# Readiness/create claims come from the IdentityDomain CR's own conditions only; mode `set` is for the
# finalizer/teardown claim only. Usage: recreate.sh domain|set
# Start from case (g)'s stuck state (the first POST /v3/domains answered 503 without reaching Keystone, the
# IdentityDomain sits in the unknown-outcome state). Then delete the stuck object (`domain`: the IdentityDomain
# only; `set`: all five federation resources; the parent composition itself is a stub in CI), re-apply it
# unchanged, and record what happens. Every Keystone call is attributed to the controller pod that sent it.
cd "$(dirname "$0")/../../.."
. hack/ci/federation-proof/lib.sh
FAILED=0
MODE=${1:?healthy|disable-via-cr|cleared}
ATTRIBUTE=1
ks_install
if git merge-base --is-ancestor 756b8be HEAD 2>/dev/null; then MIRROR=post-mirror-fix; else MIRROR=PRE-mirror-fix; fi
echo "PROOF-BUILD sha=$(git rev-parse --short HEAD) $MIRROR (ancestry of 756b8be, the commit where pulls became mirror.gcr.io@digest)"
trap 'rc=$?; dump_state || true; [ -f "$KS_DIR/calls.log" ] || true; print_attributed || true; exit $rc' ERR

DOMAIN=keycloak
PROJECT=$(val openstack project)
P1="proof-pw-one-$RANDOM$RANDOM"
cluster_up
ks_init "$P1"; ks_start; keystone_endpoints; admin_secret "$P1"
TOK=$(ks_token "$P1")
get() { curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/$1"; }

[ "$MODE" = cleared ] && { proxy_arm before 1; log "armed: the first POST /v3/domains answers 503 and never reaches Keystone"; }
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
if [ "$MODE" = cleared ]; then
  log "waiting up to 5 minutes for the stuck state (unknown outcome on the IdentityDomain)"
  end=$(( $(date +%s) + 300 ))
  until kubectl -n $NS get $R -o json 2>/dev/null | jq -e '.metadata.annotations|has("krateo.io/external-create-pending")' >/dev/null || [ "$(date +%s)" -ge "$end" ]; do sleep 5; done
  sleep 20
else
  log "waiting up to 5 minutes for the domain to be Ready with a stored id"
  end=$(( $(date +%s) + 300 ))
  until [ -n "$(kubectl -n $NS get $R -o jsonpath='{.status.domain.id}' 2>/dev/null)" ] && kubectl -n $NS get $R -o json | jq -e '(.status.conditions//[])|any(.type=="Ready" and .status=="True")' >/dev/null 2>&1 || [ "$(date +%s)" -ge "$end" ]; do sleep 5; done
fi
echo "G-STATE mode=$MODE annotations=$(kubectl -n $NS get $R -o json | jq -c '.metadata.annotations//{}') ready=$(cond) stored-id=[$(kubectl -n $NS get $R -o jsonpath='{.status.domain.id}' 2>/dev/null)] domains-at-keystone=$(get "domains?name=$DOMAIN" | jq '.domains|length') faults=$(proxy_stats)"

ND0=$(get "domains?name=$DOMAIN" | jq '.domains|length')
if [ "$MODE" = disable-via-cr ]; then
  # The operator route the KOG offers: set enabled=false in the CR spec, wait for it to reach Keystone, then delete.
  CRD=$(kubectl get crd -o name | grep -i 'identitydomains' | head -1)
  EPATH=$(kubectl get "$CRD" -o json | jq -r '[.spec.versions[]|select(.served)|.schema.openAPIV3Schema|paths(type=="object" and has("type"))|select(.[-1]=="enabled")]|.[0]//empty|map(select(.!="properties" and .!="items"))|join(".")')
  echo "G3-SCHEMA served schema of $CRD has property: [$EPATH] (empty = the published schema has no enabled)"
  if [ -z "$EPATH" ]; then echo "G3-NO-ENABLED-IN-SCHEMA"; print_requests; echo "PROOF-RESULT delete[disable-via-cr]: NO-ENABLED-IN-SCHEMA"; exit 0; fi
  PATCH=$(python3 -c 'import json,sys;d={};c=d
for k in sys.argv[1].split("."):
    c[k]={};p=c;c=c[k]
p[sys.argv[1].split(".")[-1]]=False
print(json.dumps(d))' "$EPATH")
  echo "G3-PATCH $PATCH (expected path: spec.domain.enabled; found in schema: $EPATH)"
  kubectl -n $NS patch $R --type merge -p "$PATCH"
  w=0; until [ "$(get "domains?name=$DOMAIN" | jq '.domains[0].enabled')" = false ] || [ $w -ge 40 ]; do sleep 3; w=$((w+1)); done
  echo "G3-ENABLED-AT-KEYSTONE after the CR patch: $(get "domains?name=$DOMAIN" | jq -c '.domains[0].enabled')"
fi
T_DEL=$(python3 -c 'import time;print(time.time())'); ATTR_SINCE=$T_DEL; D0=$(date +%s)
echo "G-DELETE finalizers-before=$(kubectl -n $NS get $R -o json | jq -c '.metadata.finalizers//[]')"
kubectl -n $NS delete $R --wait=false
gone=0
for i in $(seq 1 36); do if ! kubectl -n $NS get $R >/dev/null 2>&1; then gone=1; break; fi; sleep 5; done
D1=$(date +%s)
cnt() { kubectl -n $NS logs attr-logger 2>/dev/null | grep '^CALL ' | awk -v s="$1" -v m="$2" '$2>=s && $5==m && $6 ~ /^\/domains/' | wc -l | tr -d ' '; }
if [ "$MODE" != cleared ]; then
  echo "G3-RESULT delete $([ $gone = 1 ] && echo "completed in $((D1-D0))s" || echo "NOT-COMPLETED after $((D1-D0))s"); DELETE /domains/{id} requests: $(cnt $T_DEL DELETE); domains named $DOMAIN at Keystone: before=$ND0 after=$(get "domains?name=$DOMAIN" | jq '.domains|length')"
  wait "$ATTR_PID" || true; cat "$KS_DIR/attr.log"; print_attributed
  NDEL=$(grep -ac '^REQ DELETE /v3/domains' "$KS_DIR/proxy.log" || true); [ -n "$NDEL" ] || NDEL=0
  echo "G3-DELETE-STATUSES $(grep -a '^REQ DELETE /v3/domains' "$KS_DIR/proxy.log" | awk '{print $5}' | sort | uniq -c | tr '\n' ' ')"
  { grep -a '^RESP-BODY DELETE' "$KS_DIR/proxy.log" | head -1 | sed 's/^/G3-KEYSTONE-BODY /'; } || true
  if [ $gone = 1 ] && [ "$(get "domains?name=$DOMAIN" | jq '.domains|length')" = 0 ]; then echo "DELETE-OK"; OUT=OK
  elif [ "$NDEL" -ge 1 ] && grep -aq '^REQ DELETE /v3/domains.* -> 403' "$KS_DIR/proxy.log"; then echo "G3-KEYSTONE-REFUSES-ENABLED-DELETE: the DELETE was sent $NDEL time(s) and answered 403 (body above)"; OUT=REFUSED; echo "DELETE-WEDGED"
  elif [ "$NDEL" = 0 ]; then echo "H-SCOPE-BROADER: no DELETE was sent while the object was being deleted"; OUT=NO-DELETE-SENT; echo "DELETE-WEDGED"
  else echo "DELETE-WEDGED: DELETE sent $NDEL time(s), not answered 403; see statuses"; OUT=WEDGED; fi
  if [ "$MODE" = disable-via-cr ]; then
    echo "G3-ATTRIBUTED-PATCH $(kubectl -n $NS logs attr-logger 2>/dev/null | grep -a '^CALL ' | awk '$5=="PATCH"' | wc -l | tr -d ' ') PATCH /domains call(s) from the controller; Keystone enabled flag after the CR patch is in G3-ENABLED-AT-KEYSTONE above"
    if [ "$OUT" = OK ]; then echo "G3-TWO-STEP-OK: spec.domain.enabled=false reached Keystone, then the DELETE succeeded, the finalizer was released and 0 domains remain"; else echo "G3-TWO-STEP-FAILS: outcome $OUT, statuses and body above"; fi
  fi
  print_requests; echo "PROOF-RESULT delete[$MODE]: $OUT"; [ "$OUT" = OK ]; exit
fi
# ---- cleared (g4)
if [ $gone = 1 ]; then echo "G4-NOT-WEDGED: the delete completed in $((D1-D0))s before the annotation was touched (this is the 0.4.3 control behaviour)"; wait "$ATTR_PID" || true; cat "$KS_DIR/attr.log"; print_attributed; print_requests; echo "PROOF-RESULT delete[cleared]: NOT-WEDGED"; exit 0; fi
echo "G4-WEDGED deletionTimestamp=$(kubectl -n $NS get $R -o jsonpath='{.metadata.deletionTimestamp}') finalizers=$(kubectl -n $NS get $R -o json | jq -c '.metadata.finalizers') domains-at-keystone-before=$ND0"
wedge_dump "$R"
T_CLR=$(python3 -c 'import time;print(time.time())'); ATTR_SINCE=$T_CLR; C0=$(date +%s)
POSTC0=$(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true)
kubectl -n $NS annotate $R krateo.io/external-create-pending- || true
echo "G4-ANNOTATED removed only krateo.io/external-create-pending; object now: $(kubectl -n $NS get $R -o json 2>&1 | jq -c '.metadata.annotations//{}' 2>/dev/null || echo 'already gone')"
gone=0; last=''
for i in $(seq 1 120); do
  c="gone=$(kubectl -n $NS get $R >/dev/null 2>&1 && echo no || echo yes) posts=$(( $(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true) - POSTC0 )) domains=$(get "domains?name=$DOMAIN" | jq '.domains|length' || echo ?)"
  [ "$c" != "$last" ] && { echo "G4-WATCH t+$(( $(date +%s) - C0 ))s $c"; last=$c; }
  case "$c" in gone=yes*) gone=1; break;; esac
  sleep 5
done
C1=$(date +%s); ND1=$(get "domains?name=$DOMAIN" | jq '.domains|length'); POSTS=$(( $(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true) - POSTC0 )); DELS=$(cnt $T_CLR DELETE); PA=$(cnt $T_CLR POST)
echo "G4-RESULT delete $([ $gone = 1 ] && echo "completed $((C1-C0))s after the annotation was removed" || echo "STILL NOT COMPLETED after $((C1-C0))s"); POST /v3/domains at the proxy: $POSTS (attributed $PA); DELETE /domains requests: $DELS; domains named $DOMAIN at Keystone before=$ND0 after=$ND1"
wait "$ATTR_PID" || true; cat "$KS_DIR/attr.log"; print_attributed
if [ "$POSTS" -ge 1 ] || [ "$PA" -ge 1 ]; then
  echo "G4-CREATED-DURING-DELETE: a create was sent while the object was being deleted (FINDING)"; OUT=CREATED
  if [ $gone = 1 ] && [ "$ND1" -ge 1 ]; then echo "G4-ORPHAN-LEAK: attributed POST /v3/domains ($PA) and $ND1 domain(s) named $DOMAIN survive at Keystone after the CR is gone (counted after the CR disappeared)"; fi
elif [ $gone = 1 ]; then echo "G4-RELEASED"; OUT=RELEASED; else echo "G4-STILL-WEDGED"; OUT=WEDGED; fi
if [ $gone = 1 ]; then echo "H-LATCH-CONFIRMED: removing only external-create-pending released the delete"; else echo "H-LATCH-REFUTED: removing only external-create-pending did not release the delete"; fi
print_requests; echo "PROOF-RESULT delete[cleared]: $OUT"
