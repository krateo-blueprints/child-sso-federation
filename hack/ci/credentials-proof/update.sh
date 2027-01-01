#!/usr/bin/env bash
# What an update does to an Openstack object that exists, and what a new one gets (openstack.memberLastingCredentials and the sign-in methods). The Job's own run.sh, rendered
# by the published previous chart and by this one, runs unchanged against the REAL Openstack kind (../owned-fields/kind-core-provider.sh ran
# first; nothing reconciles the object, so what is read back is what the API server stored).
#   needs: kubectl, helm, jq, python3 with PyYAML, sudo.   Prints PASS/FAIL lines; exit status = number of FAIL lines.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../../.." && pwd)
PREVIOUS=${PREVIOUS:-0.5.9}; VER=${OPENSTACK_VERSION:-0.3.77}; NS=krateo-system; W=$(mktemp -d); FAILS=0
pass() { echo "PASS  $*"; }; fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
check() { local what=$1; shift; if "$@"; then pass "$what"; else fail "$what"; fi; }
PIN=$(sed -n 's/^  imageName: "\(.*\)"$/\1/p' "$ROOT/helm/child-sso-federation/ci/render-values.yaml")
cp -R "$ROOT/helm/child-sso-federation" "$W/chart-new"; sed -i.bak 's/CHART_VERSION/0.0.0/' "$W/chart-new/Chart.yaml"; rm -f "$W/chart-new/Chart.yaml.bak"
for i in 1 2 3; do helm pull oci://ghcr.io/krateo-blueprints/charts/child-sso-federation --version "$PREVIOUS" --untar -d "$W/pulled" && break; rm -rf "$W/pulled"; sleep 10; done
[ -d "$W/pulled/child-sso-federation" ] || { fail "could not pull the previous chart $PREVIOUS"; exit 1; }
mv "$W/pulled/child-sso-federation" "$W/chart-old"
render() { # render NAME CHART [--set ...]
  local n=$1 c=$2; shift 2; mkdir -p "$W/$n"
  helm template t "$W/chart-$c" --set keycloakDatabase.imageName="$PIN" --set baseHost=tenant.example.com --set openstack.project=p --set mfa.username=u --set mfa.adminGroup=g \
    --set openstack.compositionVersion="$VER" --set openstack.osInterface=internal --set openstack.underlayMTU=1460 "$@" \
    -s templates/61-job-openstack-instantiate.yaml > "$W/$n/r.yaml" || { fail "render $n"; exit 1; }
  python3 - "$W/$n" <<'PY'
import sys, yaml
d = sys.argv[1]
cm = next(x for x in yaml.safe_load_all(open(d + "/r.yaml")) if x and x["kind"] == "ConfigMap")
for k, v in cm["data"].items(): open(d + "/" + k, "w").write(v)
PY
}
job() { # job NAME: the Job's script with its files where the Job has them
  sudo rm -rf /manifests; sudo mkdir -p /manifests; sudo cp "$W/$1"/* /manifests/
  CSSO_POLL_SECONDS=2 CSSO_RETRY_SECONDS=20 sh "$W/$1/run.sh" > "$W/last.log" 2>&1; local rc=$?
  sed 's/^/    | /' "$W/last.log" | cut -c1-220; [ $rc = 0 ] || fail "the Job of $1 ended with $rc"
}
os() { kubectl -n $NS get openstack openstack -o json; }
policy() { os | jq -cS '.spec.componentValues.keystone.conf.policy // "none"'; }
methods() { os | jq -r .spec.componentValues.keystone.conf.keystone.auth.methods; }
rv() { os | jq -r .metadata.resourceVersion; }
spec() { os | jq -S '.spec | del(.componentValues.keystone.conf.keystone.auth.methods)'; }
reset() { kubectl -n $NS delete openstack openstack --ignore-not-found --wait >/dev/null; }
RULES='{"identity:create_application_credential":"rule:admin_required","identity:create_credential":"rule:admin_required","identity:ec2_create_credential":"rule:admin_required","identity:update_credential":"rule:admin_required"}'
kubectl -n $NS create configmap csso-account-id --from-literal=accountId=subject --dry-run=client -o yaml | kubectl apply -f - >/dev/null
render old old; render new new; render new-true new --set openstack.memberLastingCredentials=true
render new-fields new --set openstack.reconcileOwnedFields=true --set openstack.auditNotifications.enabled=true

echo "== 1. the object was created by $PREVIOUS, then the update"
reset; job old; check "created by $PREVIOUS: no credential rules ($(policy))" [ "$(policy)" = '"none"' ]
R=$(rv); job new; check "after the update the object is the same (resourceVersion $R)" [ "$(rv)" = "$R" ]
check "... with the sign-in methods it had ($(methods))" [ "$(methods)" = password,token,openid ]
job new-fields; check "with openstack.reconcileOwnedFields the audit fields are written (the object did change)" [ "$(rv)" != "$R" ]
check "... and still no credential rules, and the same sign-in methods" [ "$(policy) $(methods)" = '"none" password,token,openid' ]
echo "== 2. the four rules added by hand to the existing object, as the README says"
kubectl -n $NS patch openstack openstack --type=merge -p "{\"spec\":{\"componentValues\":{\"keystone\":{\"conf\":{\"policy\":$RULES}}}}}" >/dev/null
R=$(rv); check "the API server stores them" [ "$(policy)" = "$RULES" ]
job new; check "and the next run leaves them" [ "$(policy) $(rv)" = "$RULES $R" ]
echo "== 3. no object yet: the new default"
reset; job new; check "created with the four rules" [ "$(policy)" = "$RULES" ]
check "... and the sign-in method for application credentials ($(methods))" [ "$(methods)" = password,token,openid,application_credential ]
R=$(rv); job old; check "back to $PREVIOUS: the object is the same" [ "$(rv)" = "$R" ]
job new-true; check "the value true on an existing object changes nothing" [ "$(rv)" = "$R" ]
echo "== 4. control: no object yet, the setting true"
reset; job new-true; check "created without credential rules" [ "$(policy)" = '"none"' ]
check "and apart from the sign-in methods the whole object is what $PREVIOUS creates" [ "$(spec | sha256sum)" = "$(reset; job old >/dev/null; spec | sha256sum)" ]
echo "== 5. identityProvider.mode external: an object of $PREVIOUS keeps its four rules, a new one gets five"
EXT=(--set identityProvider.mode=external --set identityProvider.external.issuer=https://sso.example.test/realms/main --set identityProvider.external.clientId=child-example
     --set identityProvider.external.group=/example --set identityProvider.external.sessionSeconds=1800)
render old-ext old "${EXT[@]}"; render new-ext new "${EXT[@]}"
denied() { os | jq -r '.spec.componentValues.keystone.conf.policy | [to_entries[] | select(.value == "!")] | length'; }
reset; job old-ext; R=$(rv); check "created by $PREVIOUS: four rules ($(denied))" [ "$(denied)" = 4 ]
job new-ext; check "after the update the object is the same" [ "$(rv)" = "$R" ]
reset; job new-ext; check "created by this chart: five rules, update_credential among them" [ "$(denied) $(os | jq -r '.spec.componentValues.keystone.conf.policy["identity:update_credential"]')" = '5 !' ]
check "... and no sign-in method for credentials ($(methods))" [ "$(methods)" = password,token,openid ]
echo "== done FAILS=$FAILS"; exit $FAILS
