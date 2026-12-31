#!/usr/bin/env bash
# Case (g2): delete-and-recreate after a 503, create outcome UNKNOWN. A MEASUREMENT, not a recovery procedure and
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
MODE=${1:?domain|set}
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

ARM=${G2_ARM:-before}   # before: the 503 never reaches Keystone; after: Keystone commits the create, the answer (502) is lost
proxy_arm "$ARM" 1; log "armed ($ARM): the first POST /v3/domains $([ "$ARM" = before ] && echo 'answers 503 and never reaches Keystone' || echo 'is forwarded and committed, then answered 502')"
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
echo "G2-STUCK annotations=$(kubectl -n $NS get $R -o json | jq -c '.metadata.annotations//{}') ready=$(cond) faults=$(proxy_stats)"
echo "G2-STUCK project: $(kubectl -n $NS get identityprojects.identity.openstack.krateo.io/federation-project -o json | jq -c '{annotations:(.metadata.annotations//{}),ready:((.status.conditions//[])|map(select(.type=="Ready"))|.[0]|{status,reason})}')"

wedge_reads() { # <label>: Ready reason, annotations and events, with the time and the seconds since the delete
  echo "G2-READ $1 at=$(date -u +%H:%M:%S) since-delete=$(( $(date +%s) - ${D0:-$(date +%s)} ))s ready=$(cond)"
  wedge_dump "$R"
}
wedge_reads "before-delete (stuck, not yet deleted)"
RDCPOD=$(kubectl -n $NS get pods -o name | grep domain-controller | head -1)
RESYNC=$(kubectl -n $NS logs "$RDCPOD" 2>/dev/null | grep -a -i 'resyncInterval' | head -1)
echo "G2-RESYNC startup log line: $RESYNC"
RS=$(echo "$RESYNC" | grep -a -o -i 'resyncInterval[^0-9]*[0-9.]*[a-z]*' | head -1 | grep -o '[0-9.]*[a-z]*$')
echo "G2-RESYNC parsed interval: [$RS] (empty = not found in the log; falls back to the documented default 180s)"
RSEC=$(python3 - "$RS" <<'PY'
import re,sys
v=sys.argv[1] or "180s"
m=re.fullmatch(r"([0-9.]+)(ms|s|m|h)?",v); n=float(m.group(1)); u=m.group(2)
# the startup log prints a Go time.Duration as an integer count of nanoseconds
print(int(n/1e9) if u is None else int(n*{"ms":0.001,"s":1,"m":60,"h":3600}[u]))
PY
)
WATCH=$(( RSEC * 3 + 60 )); echo "G2-WATCH-PLAN resync=${RSEC}s watch=${WATCH}s (3 intervals + 60s)"

# keep the manifests: spec, labels and non-controller annotations only
mkdir -p "$KS_DIR/man"
for r in $RES; do
  kubectl -n $NS get ${r%%/*}.identity.openstack.krateo.io/${r#*/} -o json | jq '{apiVersion,kind,metadata:{name:.metadata.name,namespace:.metadata.namespace,labels:(.metadata.labels//{})},spec}' > "$KS_DIR/man/${r%%/*}.json"
done
case $MODE in domain) DEL="$R";; set) DEL="";; esac
[ "$MODE" = set ] && DEL=$(for r in $RES; do echo -n "${r%%/*}.identity.openstack.krateo.io/${r#*/} "; done)

# ---- step 1: delete
T_DEL=$(python3 -c 'import time;print(time.time())'); ATTR_SINCE=$T_DEL; D0=$(date +%s)
echo "G2-DELETE mode=$MODE finalizers-before=$(kubectl -n $NS get $R -o json | jq -c '.metadata.finalizers//[]')"
kubectl -n $NS delete $DEL --wait=false
gone=0; last=''; READ1=0
echo "G2-T delete-issued=$(date -u +%H:%M:%S)"
for i in $(seq 1 $(( WATCH / 10 + 1 ))); do
  if ! kubectl -n $NS get $R >/dev/null 2>&1; then gone=1; break; fi
  nd=$(grep -a -c '^REQ DELETE /v3/domains' "$KS_DIR/proxy.log" || true)
  c="finalizer-held ready=$(cond) DELETEs-sent=$nd domains-at-keystone=$(get "domains?name=$DOMAIN" 2>/dev/null | jq '.domains|length' 2>/dev/null || echo unreadable)"
  [ "$c" != "$last" ] && { echo "G2-WATCH $(date -u +%H:%M:%S) t+$(( $(date +%s) - D0 ))s $c"; last=$c; }
  [ $READ1 = 0 ] && [ $(( $(date +%s) - D0 )) -ge 30 ] && { READ1=1; wedge_reads "30s-after-delete"; }
  sleep 10
done
D1=$(date +%s)
if [ $gone = 1 ]; then echo "G2-DELETE-RESULT completed in $((D1-D0))s"; else
  echo "G2-DELETE-RESULT NOT-COMPLETED after $((D1-D0))s; object: $(kubectl -n $NS get $R -o json | jq -c '{deletionTimestamp:.metadata.deletionTimestamp,finalizers:.metadata.finalizers,annotations:.metadata.annotations}')"
fi
sleep 5
[ $gone = 1 ] && echo "G2-T finalizer-removed=$(date -u +%H:%M:%S) after $((D1-D0))s" || { echo "G2-T still-held-at-end=$(date -u +%H:%M:%S) after $((D1-D0))s"; wedge_reads "end-of-watch"; }
echo "G2-DELETE-LEFT: arm=$ARM; domain CR present=$([ $gone = 1 ] && echo no || echo yes); domains at Keystone by name: $(get "domains?name=$DOMAIN" | jq '.domains|length')"
echo "--- Keystone requests the controllers sent since the delete started (attributed)"
wait "$ATTR_PID" || true; cat "$KS_DIR/attr.log"
print_attributed
# assert ZERO vendor requests from the domain controller while the unknown-outcome object is deleted
kubectl get pods -A -o json | jq -r '.items[]|select(.status.podIP)|"\(.status.podIP) \(.metadata.name)"' > "$KS_DIR/ip-name.map"
DOMCTL_IPS=$(awk '$2 ~ /-domain-controller-/{print $1}' "$KS_DIR/ip-name.map")
NREQ=$(kubectl -n $NS logs attr-logger 2>/dev/null | grep '^CALL ' | awk -v s="$T_DEL" -v ips="$DOMCTL_IPS" 'BEGIN{n=split(ips,a," ");for(i=1;i<=n;i++)m[a[i]]=1} $2>=s && ($4 in m)' | wc -l | tr -d ' ')
echo "G2-ZERO-CHECK requests sent by the domain controller since the delete started: $NREQ"
[ "$NREQ" = 0 ] && pass "g2-zero: the delete of an unknown-outcome IdentityDomain sent zero vendor requests from the domain controller" || fail "g2-zero: the domain controller sent $NREQ requests during the delete"
kubectl -n $NS logs attr-logger 2>/dev/null | grep '^CALL ' | awk -v s="$T_DEL" '$2>=s && $5=="DELETE"' | sed 's/^/G2-DELETE-REQUEST /' || true
echo "G2-DELETE-REQUESTS-COUNT $(kubectl -n $NS logs attr-logger 2>/dev/null | grep '^CALL ' | awk -v s="$T_DEL" '$2>=s && $5=="DELETE"' | wc -l | tr -d ' ')"

if [ $gone != 1 ]; then echo "RECREATE-WEDGED: the delete did not complete"; echo "PROOF-RESULT recreate[$MODE]: WEDGED"; exit 1; fi

# ---- step 2: re-apply unchanged
POST0=$(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true); A0=$(date +%s)
for r in $RES; do
  [ "$MODE" = domain ] && [ "${r%%/*}" != identitydomains ] && continue
  kubectl apply -f "$KS_DIR/man/${r%%/*}.json"
done
log "re-applied ($MODE); waiting up to 10 minutes for the domain"
ready=0; for i in $(seq 1 120); do [ "$(cond)" = "True/Available" ] || kubectl -n $NS get $R -o json 2>/dev/null | jq -e '(.status.conditions//[])|any(.type=="Ready" and .status=="True")' >/dev/null && { ready=1; break; }; sleep 5; done
A1=$(date +%s)
POST1=$(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true)
ND=$(get "domains?name=$DOMAIN" | jq '.domains|length')
PA=$(kubectl -n $NS logs attr-logger 2>/dev/null | grep '^CALL ' | awk -v s="$(python3 -c 'import time;print(time.time()-'"$((A1-A0))"'-5)')" '$2>=s && $5=="POST" && $6=="/domains"' | wc -l | tr -d ' ')
echo "G2-POSTS-ATTRIBUTED (window: since re-apply) $PA"
echo "G2-RECREATE (readiness from the IdentityDomain CR's own conditions only) domain Ready=$ready after $((A1-A0))s; POST /v3/domains seen at the proxy since re-apply: $((POST1-POST0)); domains named $DOMAIN at Keystone: $ND; condition now: $(cond)"
# the project on its own?
pready=0; for i in $(seq 1 60); do kubectl -n $NS get identityprojects.identity.openstack.krateo.io/federation-project -o json 2>/dev/null | jq -e '(.status.conditions//[])|any(.type=="Ready" and .status=="True")' >/dev/null && { pready=1; break; }; sleep 5; done
echo "G2-PROJECT Ready=$pready after $(( $(date +%s)-A1 ))s more; annotations now: $(kubectl -n $NS get identityprojects.identity.openstack.krateo.io/federation-project -o json | jq -c '.metadata.annotations//{}'); projects named $PROJECT at Keystone: $(get "projects?name=$PROJECT" | jq '.projects|length')"
cr_states | sed 's/^/g2-state: /'
if [ "$ND" -gt 1 ]; then echo "RECREATE-DUPLICATE: $ND domains named $DOMAIN at Keystone (the worst outcome)"; OUT=RECREATE-DUPLICATE
elif [ $ready = 1 ] && [ "$ND" = 1 ] && [ $((POST1-POST0)) = 1 ]; then echo "RECREATE-OK"; OUT=OK
else echo "RECREATE-WEDGED: domain Ready=$ready, domains at Keystone=$ND, creates=$((POST1-POST0))"; OUT=WEDGED; fi
# Keystone's own duplicate policy, readable later: a second same-named domain POSTed directly (nothing is created if it refuses)
DUP=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "X-Auth-Token: $TOK" -H 'Content-Type: application/json' "$KS_LOCAL/domains" -d '{"domain":{"name":"'"$DOMAIN"'"}}')
echo "G2-KEYSTONE-DUPLICATE-POLICY this is the REAL Keystone 29.1.0 (not a decoy); a second domain named $DOMAIN answers $DUP ($([ "$DUP" = 409 ] && echo refused || echo ACCEPTED, duplicates are possible))"
echo "G2-NOT-COVERED the sibling where the create succeeded but no id reached status (widened findby, possible delete of another scope's object)"
print_requests
echo "PROOF-RESULT recreate[$MODE]: $OUT"
[ "$OUT" = OK ]
