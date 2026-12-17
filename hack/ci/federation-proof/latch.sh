#!/usr/bin/env bash
# Case latch-clear: can a declined create (the Pending latch) be cleared in place? Usage: latch.sh
# 1. The IdentityFederationProvider is reconciled while its domain does NOT exist (the domain POST is held at 503 by the
#    fault proxy, so the domain CR cannot create it either): the provider's create is declined (PendingReferent) and
#    the CR shows STALL-FINGERPRINT. 2. The domain is then created directly in Keystone. The provider must stay stalled for
#    4 minutes with zero provider writes at the vendor (control). 3. Clearing steps, in order, stopping at the first that
#    releases it: (a) remove only the external-create-not-requested annotation; (c) restart the provider controller pod; (b) patch the status
#    subresource so the Ready condition no longer has reason Pending (evidence of the mechanism, not an operator remedy); (d) delete and re-apply the CR.
# Each release must show exactly one provider write at the vendor (counted in the fault proxy's log). A group role
# assignment declared before its project is NOT covered by this case.
cd "$(dirname "$0")/../../.."
. hack/ci/federation-proof/lib.sh
FAILED=0
ATTRIBUTE=1
ks_install
trap 'rc=$?; dump_state || true; print_attributed || true; exit $rc' ERR

DOMAIN=keycloak
KIND=${LATCH_KIND:-provider}   # provider: a PUT-by-name kind; project: a POST kind whose domainId lookup declines the create
PROJECT=$(val openstack project)
P1="proof-pw-one-$RANDOM$RANDOM"
runner_load job-start
cluster_up
bridge_auth_watch_start
ks_init "$P1"; ks_start; keystone_endpoints; admin_secret "$P1"
TOK=$(ks_token "$P1")
get() { curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/$1"; }
post() { curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" -H 'Content-Type: application/json' -X POST "$KS_LOCAL/$1" -d "$2"; }

if [ "$KIND" = project ]; then proxy_arm before 1000 /v3/domains; log "armed: the first 1000 POSTs to /v3/domains answer 503 (projects are NOT held: the project create must reach Keystone)"
else proxy_arm before 1000; log "armed: the first 1000 POSTs to /v3/domains and /v3/projects answer 503 (the domain never gets created by its CR)"; fi
render "$CHART_DIR" 01-rbac-crd-reader.yaml | kubectl apply -f -
render "$CHART_DIR" 10-job-preflight-image-freshness.yaml | apply_job_no_wait
JOB=$(kubectl -n $NS get job -o name | grep csso-preflight)
until kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog >/dev/null 2>&1; do sleep 3; done
attr_install > "$KS_DIR/attr.log" 2>&1 & ATTR_PID=$!
kog_apply "$(kog_version)" openstack-keystone-kog
kubectl -n $NS wait --for=condition=complete "$JOB" --timeout=15m
assert_versions

if [ "$KIND" = project ]; then
  PR=identityprojects.identity.openstack.krateo.io/federation-project; DEPLOY_RE='project-controller'; WPAT='POST /projects'; CTLP='/projects'; CTLM=POST
else
  PR=identityfederationproviders.identity.openstack.krateo.io/keycloak; DEPLOY_RE='federation-provider\|identity-provider'; WPAT='(PUT|POST) /OS-FEDERATION/identity_providers/keycloak'; CTLP='/OS-FEDERATION/identity_providers/keycloak'; CTLM=PUT
fi
PROTO=identityfederationprotocols.identity.openstack.krateo.io/keycloak-openid
for i in $(seq 1 60); do
  PDEPLOY=$(kubectl -n $NS get deploy -o name 2>/dev/null | grep -i 'controller' | grep -i "$DEPLOY_RE" | head -1 || true)
  [ -n "$PDEPLOY" ] && break; sleep 5
done
[ -n "$PDEPLOY" ] || fail "latch: controller deployment not found for $KIND"
echo "LATCH-KIND $KIND"
echo "LATCH-PROVIDER-CONTROLLER $PDEPLOY"
ready_of() { kubectl -n $NS get "$1" -o json 2>/dev/null | jq -r '(.status.conditions//[])|map(select(.type=="Ready"))|.[0]|"\(.status)/\(.reason)"'; }
fp() { kubectl -n $NS get $PR -o json 2>/dev/null | jq -r "$STALL_JQ"; }
conds() { kubectl -n $NS get $PR -o json | jq -c '[(.status.conditions//[])[]|{type,status,reason,message}]'; }
annos() { kubectl -n $NS get $PR -o json | jq -c '.metadata.annotations//{}'; }
stall_planted_control || true
# Provider writes at the vendor, counted from the bridge's own access log captured ONCE at the end with timestamps:
# lines `<RFC3339 ts> ... "PUT|POST /OS-FEDERATION/identity_providers/keycloak HTTP/1.1" <code>` at or after <since epoch>.
count_writes() { # <file> <since epoch> [<until epoch>] -> total=N codes=201:1,409:2 success=S redundant=R
  python3 -I - "$1" "$2" "${3:-}" "$WPAT" <<'PY'
import sys,re,datetime,collections
f,since=sys.argv[1],float(sys.argv[2]); until=float(sys.argv[3]) if len(sys.argv)>3 and sys.argv[3] else 1e18; c=collections.Counter(); wpat=sys.argv[4]
for l in open(f,errors='replace'):
    m=re.match(r'(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?Z\s.*"(?:'+wpat+') HTTP/[0-9.]+" (?P<code>\d{3})',l)
    if not m: continue
    t=datetime.datetime.strptime(m.group(1),'%Y-%m-%dT%H:%M:%S').replace(tzinfo=datetime.timezone.utc).timestamp()
    if since<=t<until: c[m.group("code")]+=1
tot=sum(c.values()); ok=sum(v for k,v in c.items() if k.startswith('2'))
print("total=%d codes=%s success=%d redundant=%d"%(tot,",".join("%s:%d"%kv for kv in sorted(c.items())) or "none",ok,tot-ok))
PY
}
{ echo "2026-12-17T00:21:35.100000000Z [proxy] \"GET $CTLP HTTP/1.1\" 404 -"
  echo "2026-12-17T00:21:36.100000000Z [proxy] \"$CTLM $CTLP HTTP/1.1\" 201 -"
  echo "2026-12-17T00:21:36.400000000Z [proxy] \"$CTLM $CTLP HTTP/1.1\" 409 -"
  echo "2026-12-17T00:21:37.600000000Z [proxy] \"$CTLM $CTLP HTTP/1.1\" 409 -"
  echo "2026-12-17T00:21:37.700000000Z [proxy] \"$CTLM $CTLP/other HTTP/1.1\" 201 -"
  echo "2026-12-17T00:20:00.000000000Z [proxy] \"$CTLM $CTLP HTTP/1.1\" 201 -"; } > "$KS_DIR/counter-control.log"
CTLOUT=$(count_writes "$KS_DIR/counter-control.log" "$(python3 -c 'import datetime;print(datetime.datetime(2026,12,17,0,21,0,tzinfo=datetime.timezone.utc).timestamp())')")
echo "COUNTER-CONTROL (1x201 + 2x409 after the window, plus a sub-path write and an earlier write that must NOT count): $CTLOUT"
case "$CTLOUT" in "total=3 codes=201:1,409:2 "*) echo "COUNTER-CONTROL-OK total=3";; *) fail "counter control: expected total=3, got: $CTLOUT";; esac

# ---- 1. reproduce: the provider declines its create while the domain does not exist
log "waiting up to 5 minutes for the provider's declined create"
end=$(( $(date +%s) + 300 ))
until fp | grep -q '^STALL-FINGERPRINT' || [ "$(date +%s)" -ge "$end" ]; do sleep 5; done
echo "LATCH-STATE-1 $(fp) | annotations=$(annos) | conditions=$(conds)"
# did the provider's Observe look the domain up before its first Create? (counts and lines from its own timestamped log)
PL="$KS_DIR/provider.log"; kubectl -n $NS logs $PDEPLOY --timestamps --all-containers=true --tail=-1 > "$PL" 2>&1 || true
FC=$(grep -n '"event":"create"' "$PL" | head -1 | cut -d: -f1 || true); FC=${FC:-0}
if [ "$FC" = 0 ]; then B="$PL"; else head -n $((FC-1)) "$PL" > "$KS_DIR/provider.before-create.log"; B="$KS_DIR/provider.before-create.log"; fi
RB=$(grep -c 'resolving request fields for' "$B" || true); DB=$(grep -c 'running dependent lookups:' "$B" || true)
echo "LATCH-LOOKUP first create event at log line $FC; before it: resolving-request-fields-for=$RB running-dependent-lookups=$DB"
grep -nE '"event":"(observe|create)"|resolving request fields for|running dependent lookups:|PendingReferent' "$PL" | head -14 | cut -c1-420 | sed 's/^/LATCH-LOOKUP-LINE /'
if [ "$RB" -gt 0 ] || [ "$DB" -gt 0 ]; then echo "LOOKUP-AT-OBSERVE-FIRST"; else echo "LOOKUP-AT-CREATE-ONLY"; fi
echo "LATCH-LOOKUP provider GETs on domains (from the attributed proxy requests; times are the request times):"
kubectl -n $NS logs attr-logger 2>/dev/null | grep '^CALL ' | grep -E ' GET /domains' | sed 's/^/LATCH-ATTR /' | head -20 | cut -c1-300 || true
echo "LATCH-DOMAINS-AT-KEYSTONE before the harness creates one: $(get "domains?name=$DOMAIN" | jq '.domains|length')"
if ! fp | grep -q '^STALL-FINGERPRINT'; then
  echo "LATCH-REPRODUCED no: no declined create after 5 minutes (provider Ready=$(ready_of $PR))"
  controller_logs_dump || true
  echo "PROOF-RESULT latch-clear[$KIND]: LATCH-REPRODUCED no"; exit 0
fi
did=$(post domains '{"domain":{"name":"'"$DOMAIN"'"}}' | jq -r .domain.id)
T_DOM=$(date +%s)
echo "LATCH-DOMAIN-CREATED directly in Keystone, id=$did at $(date -u +%T)"
log "holding 4 minutes: the provider must stay stalled with zero provider writes"
sleep 240
echo "LATCH-STATE-2 after 4 min with the domain present: $(fp) | Ready=$(ready_of $PR)"
if fp | grep -q '^STALL-FINGERPRINT'; then echo "LATCH-REPRODUCED yes"; else
  echo "LATCH-REPRODUCED no: the provider left the stall by itself (Ready=$(ready_of $PR))"
  controller_logs_dump || true
  echo "PROOF-RESULT latch-clear[$KIND]: LATCH-REPRODUCED no"; exit 0
fi
kubectl -n $NS get $PR -o json | jq '{apiVersion,kind,metadata:{name:.metadata.name,namespace:.metadata.namespace,labels:(.metadata.labels//{})},spec}' > "$KS_DIR/provider.json"

# release test after a clearing step: Ready=True within 7 minutes (two 180 s resyncs plus slack), exactly one provider write
try() { # <label> ; the action has already been performed; T0/W are set by the caller
  local label=$1 i ok=0 s0=$(date +%s)
  for i in $(seq 1 84); do
    [ "$(ready_of $PR)" = "True/Available" ] || kubectl -n $NS get $PR -o json 2>/dev/null | jq -e '(.status.conditions//[])|any(.type=="Ready" and .status=="True")' >/dev/null 2>&1 && { ok=1; break; }
    sleep 5
  done
  echo "LATCH-AFTER-$label t+$(( $(date +%s)-s0 ))s Ready=$(ready_of $PR) annotations=$(annos) conditions=$(conds)"
  echo "LATCH-AFTER-$label provider controller log since the action (observe/create lines):"
  kubectl -n $NS logs ${PDEPLOY} --timestamps --since=$(( $(date +%s)-AT+5 ))s 2>&1 | grep -E 'observe|create|Create|Pending|PendingReferent|resolving|dependent' | tail -30 | sed 's/^/LATCH-CLOG /' | cut -c1-400 || true
  if [ "$KIND" = provider ]; then
    echo "LATCH-AFTER-$label protocol Ready=$(ready_of $PROTO) (waiting up to 60 s)"; for i in $(seq 1 12); do [ "$(ready_of $PROTO | cut -d/ -f1)" = True ] && break; sleep 5; done
    echo "LATCH-AFTER-$label protocol Ready=$(ready_of $PROTO)"
  fi
  if [ $ok = 1 ]; then echo "CLEARED-BY-$label provider Ready=True (write count is taken from the bridge log at the end of the job)"; RELEASED=$label; RELEASED_AT=$AT; relatch_hold; return 0; fi
  echo "NOT-CLEARED-BY-$label provider Ready=$(ready_of $PR)"; return 1
}
relatch_hold() { # after a release: >= 5 Observe cycles (100 s sampled every 5 s): Ready stays True and the reason never returns to Pending
  local i n=0 r; HOLD_AT=$(date +%s); RELATCH_BAD=0
  for i in $(seq 1 20); do
    n=$((n+1)); r=$(ready_of $PR)
    [ "$r" = "True/Available" ] || kubectl -n $NS get $PR -o json | jq -e '(.status.conditions//[])|any(.type=="Ready" and .status=="True")' >/dev/null 2>&1 || RELATCH_BAD=1
    case "$r" in */Pending) RELATCH_BAD=1;; esac
    sleep 5
  done
  echo "LATCH-HOLD $n samples over 100 s: Ready=$(ready_of $PR) conditions=$(conds)"
}
RELEASED=; RELEASED_AT=0; HOLD_AT=0; RELATCH_BAD=0

# ---- (a) remove only krateo.io/external-create-not-requested
FIRST_AT=$(date +%s)
echo "LATCH-STEP-a before: annotations=$(annos) conditions=$(conds)"
AT=$(date +%s)
kubectl -n $NS annotate $PR krateo.io/external-create-not-requested-
try a || true

# ---- (c) controller pod restart alone
if [ -z "$RELEASED" ]; then
  echo "LATCH-STEP-c restarting $PDEPLOY"
  AT=$(date +%s)
  kubectl -n $NS rollout restart $PDEPLOY || true; kubectl -n $NS rollout status $PDEPLOY --timeout=180s || true
  try c || true
fi

# ---- (b) status subresource: the Ready condition no longer has reason Pending
if [ -z "$RELEASED" ]; then
  echo "LATCH-STEP-b before: conditions=$(conds)"
  NEW=$(kubectl -n $NS get $PR -o json | jq -c '[(.status.conditions//[])[]|if .type=="Ready" then .reason="Unavailable" else . end]')
  AT=$(date +%s)
  kubectl -n $NS patch $PR --subresource=status --type=json -p "[{\"op\":\"replace\",\"path\":\"/status/conditions\",\"value\":$NEW}]" 2>&1 | sed 's/^/LATCH-PATCH /'
  echo "LATCH-STEP-b right after the patch: conditions=$(conds)"
  try b || true
fi

# ---- (e) the remedy the controller's own message gives: remove krateo.io/external-create-pending, only after verifying at the vendor that
# the object does NOT exist (removing it enqueues a create; if the object exists that creates a duplicate)
if [ -z "$RELEASED" ] && [ "$KIND" = project ]; then
  NV=$(get "projects?name=$PROJECT" | jq '.projects|length')
  echo "LATCH-STEP-e vendor check before removing external-create-pending: projects named $PROJECT (any domain) = $NV"
  if [ "$NV" = 0 ]; then
    AT=$(date +%s)
    kubectl -n $NS annotate $PR krateo.io/external-create-pending- || true
    try e || true
  else echo "LATCH-STEP-e skipped: the object exists at the vendor, removing the annotation would duplicate it"; fi
fi

# ---- (d) delete and re-apply the CR
if [ -z "$RELEASED" ]; then
  echo "LATCH-STEP-d deleting $PR"
  AT=$(date +%s)
  kubectl -n $NS delete $PR --wait=false
  gone=0; for i in $(seq 1 60); do kubectl -n $NS get $PR >/dev/null 2>&1 || { gone=1; break; }; sleep 5; done
  echo "LATCH-STEP-d delete completed=$gone"
  [ $gone = 1 ] || { wedge_dump "$PR" || true; }
  if [ $gone = 1 ]; then kubectl apply -f "$KS_DIR/provider.json"; try d || true; fi
fi

kubectl get pods -A -o json | jq -r '.items[]|select(.status.podIP)|"\(.status.podIP) \(.metadata.name)"' > "$KS_DIR/ip-name.map"
echo "LATCH-DOMAINS-AT-KEYSTONE end: $(get "domains?name=$DOMAIN" | jq '.domains|length'); identity providers at Keystone: $(get "OS-FEDERATION/identity_providers" | jq '.identity_providers|length')"
cr_states | sed 's/^/latch-state: /'
print_requests
wait "$ATTR_PID" || true
controller_logs_dump || true
BR=$(kubectl -n $NS get pods -l app.kubernetes.io/component=auth-bridge -o name | head -1)
kubectl -n $NS logs $BR --all-containers=true --timestamps --tail=-1 > "$KS_DIR/bridge-final.log" 2>&1 || true
echo "BRIDGE-ACCESS-LOG captured once at $(date -u +%T): $(wc -l < "$KS_DIR/bridge-final.log") lines"
grep -E '"(PUT|POST) /OS-FEDERATION/identity_providers/keycloak HTTP' "$KS_DIR/bridge-final.log" | sed 's/^/PROVIDER-WRITE-LINE /' | cut -c1-200 || true
echo "PROVIDER-WRITES-BEFORE-CLEAR (job start to the first clearing action, includes the 4-minute hold; control, must be total=0): $(count_writes "$KS_DIR/bridge-final.log" 0 "${FIRST_AT:-99999999999}")"
if [ -n "$RELEASED" ]; then
  W=$(count_writes "$KS_DIR/bridge-final.log" "$RELEASED_AT"); echo "PROVIDER-WRITES-AFTER-CLEAR step=$RELEASED $W"
  WH=$(count_writes "$KS_DIR/bridge-final.log" "$HOLD_AT"); echo "PROVIDER-WRITES-AFTER-HOLD-START $WH"
  succ=$(echo "$W" | sed -E 's/.*success=([0-9]+).*/\1/'); red=$(echo "$W" | sed -E 's/.*redundant=([0-9]+).*/\1/')
  echo "REDUNDANT-CREATES=$red"
  [ "$succ" = 1 ] && echo "EXACTLY-ONE-STATE-CHANGING-WRITE yes" || echo "EXACTLY-ONE-STATE-CHANGING-WRITE no (2xx writes=$succ)"
  whtot=$(echo "$WH" | sed -E 's/.*total=([0-9]+).*/\1/')
  if [ "$RELATCH_BAD" = 1 ] || [ "$whtot" != 0 ]; then echo "RE-LATCH yes"; else echo "RE-LATCH no"; fi
fi
if [ "$KIND" = project ]; then
  # the count at the VENDOR, as unscoped as the endpoint allows: every project of that name in ANY domain (no domain_id filter)
  # a Keystone read can time out on a busy runner: read up to 6 times, 10 s apart, and print every attempt
  PJ=; READ_OK=0
  for i in 1 2 3 4 5 6; do
    if PJ=$(get "projects?name=$PROJECT" 2>"$KS_DIR/get.err") && echo "$PJ" | jq -e '.projects' >/dev/null 2>&1; then echo "POST-RELEASE-READ attempt $i ok"; READ_OK=1; break; fi
    echo "POST-RELEASE-READ attempt $i failed: $(head -c 200 "$KS_DIR/get.err")"; PJ=; sleep 10
  done
  [ -n "$PJ" ] || PJ='{"projects":[]}'
  PO=$(echo "$PJ" | jq '.projects|length'); [ "$READ_OK" = 1 ] || PO=UNREAD
  echo "$PJ" | jq -r '.projects[]|"name=\(.name) id=\(.id) domain_id=\(.domain_id)"' | sed 's/^/POST-RELEASE-OBJECT /'
  echo "POST-RELEASE-OBJECTS=$PO scope=name-only, all domains (list /v3/projects?name=$PROJECT, no domain_id) $([ "$PO" = 1 ] && echo clean || echo DUPLICATED-or-missing)"
  echo "POST-RELEASE-CREATE-LINES (bridge log, after the clearing action, by status code): $(count_writes "$KS_DIR/bridge-final.log" "${RELEASED_AT:-0}")"
  for pid in $(echo "$PJ" | jq -r '.projects[].id'); do echo "POST-RELEASE-CLEANUP project $pid delete=$(curl -s -o /dev/null -w '%{http_code}' -X DELETE -H "X-Auth-Token: $TOK" "$KS_LOCAL/projects/$pid")"; done
  echo "POST-RELEASE-CLEANUP domain $did disable=$(curl -s -o /dev/null -w '%{http_code}' -X PATCH -H "X-Auth-Token: $TOK" -H 'Content-Type: application/json' "$KS_LOCAL/domains/$did" -d '{"domain":{"enabled":false}}') delete=$(curl -s -o /dev/null -w '%{http_code}' -X DELETE -H "X-Auth-Token: $TOK" "$KS_LOCAL/domains/$did")"
fi
echo "PROOF-RESULT latch-clear[$KIND]: LATCH-REPRODUCED yes, released-by=${RELEASED:-none}"
