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
P1="proof-pw-one-$RANDOM$RANDOM"
runner_load job-start
cluster_up
bridge_auth_watch_start
ks_init "$P1"; ks_start; keystone_endpoints; admin_secret "$P1"
TOK=$(ks_token "$P1")
get() { curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/$1"; }
post() { curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" -H 'Content-Type: application/json' -X POST "$KS_LOCAL/$1" -d "$2"; }

proxy_arm before 1000; log "armed: the first 1000 POSTs to /v3/domains and /v3/projects answer 503 (the domain never gets created by its CR)"
render "$CHART_DIR" 01-rbac-crd-reader.yaml | kubectl apply -f -
render "$CHART_DIR" 10-job-preflight-image-freshness.yaml | apply_job_no_wait
JOB=$(kubectl -n $NS get job -o name | grep csso-preflight)
until kubectl -n $NS get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog >/dev/null 2>&1; do sleep 3; done
attr_install > "$KS_DIR/attr.log" 2>&1 & ATTR_PID=$!
kog_apply "$(kog_version)" openstack-keystone-kog
kubectl -n $NS wait --for=condition=complete "$JOB" --timeout=15m
assert_versions

PK=identityfederationproviders.identity.openstack.krateo.io
PR=$PK/keycloak
PROTO=identityfederationprotocols.identity.openstack.krateo.io/keycloak-openid
for i in $(seq 1 60); do
  PDEPLOY=$(kubectl -n $NS get deploy -o name 2>/dev/null | grep -i 'controller' | grep -i 'federation-provider\|identity-provider' | head -1 || true)
  [ -n "$PDEPLOY" ] && break; sleep 5
done
[ -n "$PDEPLOY" ] || fail "latch: provider controller deployment not found"
echo "LATCH-PROVIDER-CONTROLLER $PDEPLOY"
provider_writes() { grep -cE 'REQ (POST|PUT|PATCH) [^ ]*identity_providers' "$KS_DIR/proxy.log" || true; }
ready_of() { kubectl -n $NS get "$1" -o json 2>/dev/null | jq -r '(.status.conditions//[])|map(select(.type=="Ready"))|.[0]|"\(.status)/\(.reason)"'; }
fp() { kubectl -n $NS get $PR -o json 2>/dev/null | jq -r "$STALL_JQ"; }
conds() { kubectl -n $NS get $PR -o json | jq -c '[(.status.conditions//[])[]|{type,status,reason,message}]'; }
annos() { kubectl -n $NS get $PR -o json | jq -c '.metadata.annotations//{}'; }
stall_planted_control || true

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
echo "LATCH-DOMAINS-AT-KEYSTONE before the harness creates one: $(get "domains?name=$DOMAIN" | jq '.domains|length'); provider writes at the vendor: $(provider_writes)"
if ! fp | grep -q '^STALL-FINGERPRINT'; then
  echo "LATCH-REPRODUCED no: no declined create after 5 minutes (provider Ready=$(ready_of $PR))"
  controller_logs_dump || true
  echo "PROOF-RESULT latch-clear: LATCH-REPRODUCED no"; exit 0
fi
did=$(post domains '{"domain":{"name":"'"$DOMAIN"'"}}' | jq -r .domain.id)
T_DOM=$(date +%s)
echo "LATCH-DOMAIN-CREATED directly in Keystone, id=$did at $(date -u +%T)"
W0=$(provider_writes)
log "holding 4 minutes: the provider must stay stalled with zero provider writes"
sleep 240
W1=$(provider_writes)
echo "LATCH-STATE-2 after 4 min with the domain present: $(fp) | provider writes since the domain was created: $((W1-W0)) | Ready=$(ready_of $PR)"
if fp | grep -q '^STALL-FINGERPRINT' && [ "$((W1-W0))" = 0 ]; then echo "LATCH-REPRODUCED yes"; else
  echo "LATCH-REPRODUCED no: the provider left the stall by itself or wrote (Ready=$(ready_of $PR), writes=$((W1-W0)))"
  controller_logs_dump || true
  echo "PROOF-RESULT latch-clear: LATCH-REPRODUCED no"; exit 0
fi
kubectl -n $NS get $PR -o json | jq '{apiVersion,kind,metadata:{name:.metadata.name,namespace:.metadata.namespace,labels:(.metadata.labels//{})},spec}' > "$KS_DIR/provider.json"

# release test after a clearing step: Ready=True within 7 minutes (two 180 s resyncs plus slack), exactly one provider write
try() { # <label> ; the action has already been performed; T0/W are set by the caller
  local label=$1 i ok=0 s0=$(date +%s)
  for i in $(seq 1 84); do
    [ "$(ready_of $PR)" = "True/Available" ] || kubectl -n $NS get $PR -o json 2>/dev/null | jq -e '(.status.conditions//[])|any(.type=="Ready" and .status=="True")' >/dev/null 2>&1 && { ok=1; break; }
    sleep 5
  done
  local posts=$(( $(provider_writes) - WB ))
  echo "LATCH-AFTER-$label t+$(( $(date +%s)-s0 ))s Ready=$(ready_of $PR) provider-writes=$posts annotations=$(annos) conditions=$(conds)"
  echo "LATCH-AFTER-$label provider controller log since the action (observe/create lines):"
  kubectl -n $NS logs ${PDEPLOY} --timestamps --since=$(( $(date +%s)-AT+5 ))s 2>&1 | grep -E 'observe|create|Create|Pending|PendingReferent|resolving|dependent' | tail -30 | sed 's/^/LATCH-CLOG /' | cut -c1-400 || true
  echo "LATCH-AFTER-$label protocol Ready=$(ready_of $PROTO) (waiting up to 60 s)"; for i in $(seq 1 12); do [ "$(ready_of $PROTO | cut -d/ -f1)" = True ] && break; sleep 5; done
  echo "LATCH-AFTER-$label protocol Ready=$(ready_of $PROTO)"
  if [ $ok = 1 ] && [ "$posts" = 1 ]; then echo "CLEARED-BY-$label exactly one provider write at the vendor, provider Ready=True"; RELEASED=$label; relatch_hold; return 0; fi
  if [ $ok = 1 ]; then echo "CLEARED-BY-$label-WITH-$posts-WRITES (expected exactly one)"; RELEASED=$label; relatch_hold; return 0; fi
  echo "NOT-CLEARED-BY-$label provider Ready=$(ready_of $PR) writes=$posts"; return 1
}
relatch_hold() { # after a release: >= 5 Observe cycles (100 s sampled every 5 s): Ready stays True, reason never Pending, no further provider writes
  local w0 i bad=0 n=0
  w0=$(provider_writes)
  for i in $(seq 1 20); do
    n=$((n+1)); r=$(ready_of $PR)
    [ "$r" = "True/Available" ] || kubectl -n $NS get $PR -o json | jq -e '(.status.conditions//[])|any(.type=="Ready" and .status=="True")' >/dev/null 2>&1 || bad=1
    case "$r" in */Pending) bad=1;; esac
    sleep 5
  done
  local w1; w1=$(provider_writes)
  [ "$w1" != "$w0" ] && bad=1
  echo "LATCH-HOLD $n samples over 100 s: Ready=$(ready_of $PR) extra-provider-writes=$((w1-w0)) conditions=$(conds)"
  if [ $bad = 1 ]; then echo "RE-LATCH yes"; else echo "RE-LATCH no"; fi
}
RELEASED=

# ---- (a) remove only krateo.io/external-create-not-requested
echo "LATCH-STEP-a before: annotations=$(annos) conditions=$(conds)"
WB=$(provider_writes); AT=$(date +%s)
kubectl -n $NS annotate $PR krateo.io/external-create-not-requested-
try a || true

# ---- (c) controller pod restart alone
if [ -z "$RELEASED" ]; then
  echo "LATCH-STEP-c restarting $PDEPLOY"
  WB=$(provider_writes); AT=$(date +%s)
  kubectl -n $NS rollout restart $PDEPLOY || true; kubectl -n $NS rollout status $PDEPLOY --timeout=180s || true
  try c || true
fi

# ---- (b) status subresource: the Ready condition no longer has reason Pending
if [ -z "$RELEASED" ]; then
  echo "LATCH-STEP-b before: conditions=$(conds)"
  NEW=$(kubectl -n $NS get $PR -o json | jq -c '[(.status.conditions//[])[]|if .type=="Ready" then .reason="Unavailable" else . end]')
  WB=$(provider_writes); AT=$(date +%s)
  kubectl -n $NS patch $PR --subresource=status --type=json -p "[{\"op\":\"replace\",\"path\":\"/status/conditions\",\"value\":$NEW}]" 2>&1 | sed 's/^/LATCH-PATCH /'
  echo "LATCH-STEP-b right after the patch: conditions=$(conds)"
  try b || true
fi

# ---- (d) delete and re-apply the CR
if [ -z "$RELEASED" ]; then
  echo "LATCH-STEP-d deleting $PR"
  WB=$(provider_writes); AT=$(date +%s)
  kubectl -n $NS delete $PR --wait=false
  gone=0; for i in $(seq 1 60); do kubectl -n $NS get $PR >/dev/null 2>&1 || { gone=1; break; }; sleep 5; done
  echo "LATCH-STEP-d delete completed=$gone"
  [ $gone = 1 ] || wedge_dump "$PR"
  if [ $gone = 1 ]; then kubectl apply -f "$KS_DIR/provider.json"; try d || true; fi
fi

kubectl get pods -A -o json | jq -r '.items[]|select(.status.podIP)|"\(.status.podIP) \(.metadata.name)"' > "$KS_DIR/ip-name.map"
echo "LATCH-DOMAINS-AT-KEYSTONE end: $(get "domains?name=$DOMAIN" | jq '.domains|length'); identity providers at Keystone: $(get "OS-FEDERATION/identity_providers" | jq '.identity_providers|length')"
cr_states | sed 's/^/latch-state: /'
print_requests
wait "$ATTR_PID" || true
controller_logs_dump || true
echo "PROOF-RESULT latch-clear: LATCH-REPRODUCED yes, released-by=${RELEASED:-none}"
