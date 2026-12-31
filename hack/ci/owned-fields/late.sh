#!/usr/bin/env bash
# The Openstack instantiate Job (61) started BEFORE the platform serves the Openstack kind, as on an upgrade or a fresh install where core-provider
# generates the CRD some time later. Real core-provider (kind-core-provider.sh with NO_CD=1 ran first): the Job's own run.sh is started with no
# CRD in the cluster, the CompositionDefinition is applied 45 s later, and the Job must wait, then create the CR and exit 0. A second case: one
# real refusal by the API server (an unknown field) ends at once, it is not repeated.
#   needs: kubectl, helm, jq, python3 with PyYAML, sudo.   Prints PASS/FAIL lines; exit status = number of FAIL lines.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../../.." && pwd)
PIN=$(sed -n 's/^  imageName: "\(.*\)"$/\1/p' "$ROOT/helm/child-sso-federation/ci/render-values.yaml")  # the one place the database image is written
OUT=${OUT:-./out}; mkdir -p "$OUT"; W=$(mktemp -d); NS=krateo-system; FAILS=0; VER=${OPENSTACK_VERSION:-0.3.77}
pass() { echo "PASS  $*"; }; fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
cp -R "$ROOT/helm/child-sso-federation" "$W/chart"; sed -i.bak 's/CHART_VERSION/0.0.0/' "$W/chart/Chart.yaml"; rm -f "$W/chart/Chart.yaml.bak"
helm template t "$W/chart" --set keycloakDatabase.imageName="$PIN" --set baseHost=tenant.example.com --set openstack.project=p --set mfa.username=u --set mfa.adminGroup=g \
  --set openstack.compositionVersion="$VER" --set openstack.osInterface=internal --set openstack.underlayMTU=1460 \
  --set openstack.auditNotifications.enabled=true --set openstack.reconcileOwnedFields=true -s templates/61-job-openstack-instantiate.yaml > "$W/r.yaml" || { fail "render"; exit 1; }
python3 - "$W" <<'PY'
import sys, yaml
d = sys.argv[1]
cm = next(x for x in yaml.safe_load_all(open(d + "/r.yaml")) if x and x["kind"] == "ConfigMap")
for k, v in cm["data"].items(): open(d + "/" + k, "w").write(v)
PY
kubectl get crd openstacks.composition.krateo.io >/dev/null 2>&1 && { fail "the CRD exists already: the late-arrival case needs a cluster without it"; exit 1; }
sudo rm -rf /manifests; sudo mkdir -p /manifests; sudo cp "$W/openstack.yaml" "$W/owned-fields.json" /manifests/
# the preflight Job, not part of this proof, records how accounts are identified; the order Job reads it
kubectl -n $NS create configmap csso-account-id --from-literal=accountId=subject --dry-run=client -o yaml | kubectl apply -f - >/dev/null

echo "== 1. the Job starts with no Openstack CRD in the cluster; the CompositionDefinition arrives 45 s later"
T0=$(date +%s)
( CSSO_POLL_SECONDS=3 sh "$W/run.sh" > "$W/late.log" 2>&1; echo $? > "$W/late.rc" ) &
sleep 45
[ ! -f "$W/late.rc" ] && pass "after 45 s the Job is still waiting (it did not fail)" || fail "the Job ended before the definition arrived: rc $(cat "$W/late.rc")"
kubectl apply -f - <<YAML >/dev/null
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata: {name: openstack, namespace: $NS}
spec:
  chart: {url: oci://ghcr.io/krateo-blueprints/charts/openstack, version: "$VER"}
YAML
for i in $(seq 1 120); do [ -f "$W/late.rc" ] && break; sleep 3; done
sed 's/^/    | /' "$W/late.log" | cut -c1-200 | head -40
[ "$(cat "$W/late.rc" 2>/dev/null)" = 0 ] && pass "the Job waited for the CRD to be served and Established, created the CR and exited 0 ($(( $(date +%s) - T0 )) s in all)" || fail "the Job did not end well: rc $(cat "$W/late.rc" 2>/dev/null)"
grep -q "waiting for openstacks.composition.krateo.io to serve" "$W/late.log" && pass "the log shows the waiting" || fail "no waiting in the log"
grep -q "created the Openstack CR" "$W/late.log" && pass "the log says the CR was created" || fail "no creation in the log"
[ "$(kubectl -n $NS get openstack openstack -o jsonpath='{.metadata.labels.krateo\.io/created-by}')" = child-sso-federation ] && pass "the CR exists with the marker" || fail "the CR does not exist"

echo "== 2. one real refusal ends at once (an unknown field, refused by the API server)"
kubectl -n $NS delete openstack openstack --wait >/dev/null
sed 's/^  profile:/  bogusField: 1\n  profile:/' "$W/openstack.yaml" | sudo tee /manifests/openstack.yaml >/dev/null
grep -q bogusField /manifests/openstack.yaml || fail "test setup: the unknown field was not added"
S=$(date +%s); CSSO_POLL_SECONDS=3 CSSO_RETRY_SECONDS=60 sh "$W/run.sh" > "$W/refuse.log" 2>&1; RC=$?; E=$(( $(date +%s) - S ))
sed 's/^/    | /' "$W/refuse.log" | cut -c1-240 | head -8
[ "$RC" != 0 ] && pass "the Job fails (rc $RC)" || fail "the Job succeeded with an unknown field"
[ "$E" -lt 20 ] && pass "and at once: $E s, not the 60 s limit of the repeat" || fail "the refusal took $E s"
grep -q "create failed" "$W/refuse.log" && pass "the log carries the server's answer" || fail "the answer is not in the log"
! grep -q "does not know the type yet" "$W/refuse.log" && pass "the refusal was not repeated" || fail "the refusal was repeated"
echo "== done FAILS=$FAILS"; exit $FAILS
