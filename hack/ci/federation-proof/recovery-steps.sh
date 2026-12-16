# RECOVERY_STEPS (sourced by recovery.sh): Case A of the manual recovery for a resource latched after an unknown
# create, exactly as written by the rest-dynamic-controller owners. Case A = the create never landed.
# Case B (the object exists) is deliberately not implemented. Available: NS, KS_DIR, KS_LOCAL, P1, TOK, DOMAIN,
# PROJECT and the lib.sh helpers. Keystone credentials stay inside the runner and are never printed.
#
# WHO needs what:
#   step 1 (confirm the latch): kubectl get on the resource in namespace $NS (cluster credentials of the cluster running the KOG)
#   step 2 (ask Keystone):      Keystone admin credentials (read access to domains/projects)
#   clearing:                   kubectl patch of the resource's status (conditions) and of its annotations in $NS
R=identitydomains.identity.openstack.krateo.io/federation-domain
conds() { kubectl -n $NS get $R -o json | jq -c '[(.status.conditions//[])[]|{type,status,reason}]'; }
anns()  { kubectl -n $NS get $R -o json | jq -c '(.metadata.annotations//{})|with_entries(select(.key|test("external-create|latched-absence|inferred-absence|create-last")))'; }

echo "RECOVERY-STEP1 annotations: $(anns)"; echo "RECOVERY-STEP1 conditions: $(conds)"
A=$(kubectl -n $NS get $R -o json | jq -c '.metadata.annotations//{}')
if echo "$A" | jq -e 'has("krateo.io/latched-absence-signature") and has("krateo.io/latched-absence-repeats") and has("krateo.io/external-create-pending")' >/dev/null \
 && kubectl -n $NS get $R -o json | jq -e '(.status.conditions//[])|any(.type=="Ready" and .status=="False" and .reason=="Pending")' >/dev/null; then
  echo "LATCH-CONFIRMED (step 1): latched-absence-* present and Ready/False/Pending"
else
  echo "LATCH-NOT-FOUND (step 1): the IdentityDomain does not carry latched-absence-* with Ready/False/Pending; all annotations (metadata only): $A"
  echo "RECOVERY-STEP1 conditions at that point: $(conds)"
  fail "g-step1: the IdentityDomain is not latched as the steps describe; not acting"
  return 1
fi

# step 2: Keystone directly, with the scope filter (domain by name; project by domain id + name)
DID=$(curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/domains?name=$DOMAIN" | jq -r '.domains[0].id // empty')
PID=
[ -n "$DID" ] && PID=$(curl -fsS --max-time 20 -H "X-Auth-Token: $TOK" "$KS_LOCAL/projects?domain_id=$DID&name=$PROJECT" | jq -r '.projects[0].id // empty')
if [ -z "$DID" ] && [ -z "$PID" ]; then echo "NOTHING-AT-VENDOR (step 2): no domain named $DOMAIN, and so no project in it"
else fail "g-step2: something exists at the vendor (domain=[$DID] project=[$PID]); Case A does not apply, not acting"; return 1; fi

# Case A clearing, both halves
NEWC=$(kubectl -n $NS get $R -o json | jq -c '{status:{conditions:[(.status.conditions//[])[]|select(.reason!="Pending")]}}')
if kubectl -n $NS patch $R --subresource=status --type=merge -p "$NEWC" 2>"$KS_DIR/patch.err"; then
  echo "STATUS-SUBRESOURCE-OK: patch --subresource=status accepted"
else
  echo "STATUS-SUBRESOURCE-MISSING: $(head -c 300 "$KS_DIR/patch.err"); retrying without --subresource"
  kubectl -n $NS patch $R --type=merge -p "$NEWC" && echo "STATUS-PATCH-WITHOUT-SUBRESOURCE: accepted" || echo "STATUS-PATCH-FAILED both ways"
fi
echo "RECOVERY-AFTER-STATUS-PATCH conditions: $(conds)"
kubectl -n $NS annotate $R krateo.io/external-create-pending- krateo.io/latched-absence-signature- krateo.io/latched-absence-repeats-
echo "RECOVERY-CLEARED annotations: $(anns); conditions: $(conds)"

# is Pending re-set before the next Observe? conditions every 5 s until Ready
PENDING_RESET=no; t0=$(date +%s); last=
while [ $(( $(date +%s) - t0 )) -lt 600 ]; do
  c=$(conds); [ "$c" != "$last" ] && { echo "RECOVERY-COND t+$(( $(date +%s) - t0 ))s $c posts-seen=$(grep -c 'REQ POST /v3/domains' "$KS_DIR/proxy.log" || true)"; last=$c; }
  echo "$c" | jq -e 'any(.[]; .reason=="Pending")' >/dev/null && PENDING_RESET=yes
  echo "$c" | jq -e 'any(.[]; .type=="Ready" and .status=="True")' >/dev/null && break
  sleep 5
done
echo "RECOVERY-PENDING-RESET-BEFORE-NEXT-OBSERVE: $PENDING_RESET"
