#!/usr/bin/env bash
# Spike: can a MutatingAdmissionPolicy set platform-owned values on an object, including below a field that
# preserves unknown fields? Runs against a cluster (kind in CI); prints one `CASE n ...` line per case.
set -uo pipefail
cd "$(dirname "$0")/../.."
W=widgets.v1.mapol.example.test
fails=0
res() { # <case> <PASS|FAIL> <detail>
  echo "CASE $1 $2 $3"; [ "$2" = PASS ] || fails=$((fails + 1))
}
get() { kubectl get "$W" "$1" -n default -o json; }
chk() { # <case> <object> <jq expression that must be true> <label>
  local o; o="$(get "$2" 2>&1)" || { res "$1" FAIL "$4: cannot read $2: $o"; return; }
  if echo "$o" | jq -e "$3" >/dev/null; then res "$1" PASS "$4"; else res "$1" FAIL "$4 :: spec=$(echo "$o" | jq -c .spec)"; fi
}
ALL='.spec.console == {url:"https://horizon.tenant.example.com"}
 and .spec.scheduling.controlPlaneNodeLabel == {key:"kubernetes.io/os",value:"linux"}
 and (.spec.componentValues.horizon.conf.horizon.local_settings.config
      | .use_ssl=="True" and .csrf_cookie_secure=="True" and .session_cookie_secure=="True" and .session_cookie_httponly=="True"
        and .secure_proxy_ssl_header==true and .csrf_trusted_origins==["https://horizon.tenant.example.com"])
 and .spec.componentValues.horizon.network.dashboard.service.type=="ClusterIP"
 and .spec.componentValues.horizon.network.node_port.enabled==false'
mk() { # <name> <apiVersion> <spec json>
  printf '{"apiVersion":"mapol.example.test/%s","kind":"Widget","metadata":{"name":"%s","namespace":"default"},"spec":%s}' "$2" "$1" "$3"
}
HOST=horizon.tenant.example.com
VALUES=hack/mapol/values.yaml
# the database image the chart requires comes from the chart's own CI values, not from this case file
PIN=$(sed -n 's/^  imageName: "\(.*\)"$/\1/p' helm/child-sso-federation/ci/render-values.yaml)
render() { # [python statement(s) mutating the values dict `v`] [extra helm args...]
  local py="${1:-pass}"; shift || true
  local d; d="$(mktemp -d)"; cp -R helm/child-sso-federation "$d/c"; sed -i "s/CHART_VERSION/0.0.0/g" "$d/c/Chart.yaml"
  python3 -c "
import sys,yaml
v=yaml.safe_load(open('$VALUES'))
exec(sys.argv[1])
yaml.safe_dump(v,open('$d/v.yaml','w'))" "$py"
  helm template t "$d/c" -f "$d/v.yaml" --set keycloak.source=installer --set keycloakDatabase.imageName="$PIN" --api-versions admissionregistration.k8s.io/v1/MutatingAdmissionPolicy "$@" --show-only templates/98-platform-defaults-policy.yaml
}
sets() { echo "next((s for s in v['platformDefaults']['sets'] if s['path']=='$1'))"; }
# poll: create objects until one satisfies a jq test; prints the seconds it took. $1=prefix $2=jq $3=max tries
until_seen() {
  local t0=$SECONDS i
  for i in $(seq 1 "${3:-30}"); do
    mk "$1-$i" v1 '{}' | kubectl create -f - >/dev/null 2>&1
    if get "$1-$i" 2>/dev/null | jq -e "$2" >/dev/null; then echo "seen after $((SECONDS - t0))s ($i object(s))"; LAST="$1-$i"; return 0; fi
    sleep 2
  done
  echo "NOT seen within $((SECONDS - t0))s"; LAST="$1-$i"; return 1
}
wait_active() { # <jq check on a probe object>: create probes until the policy has acted (it takes a few seconds to activate)
  local i
  for i in $(seq 1 30); do
    mk "probe-$i" v1 '{}' | kubectl create -f - >/dev/null 2>&1
    if get "probe-$i" 2>/dev/null | jq -e "$1" >/dev/null; then echo "policy active after $i probe(s)"; return 0; fi
    sleep 2
  done
  echo "policy never became active"; return 1
}


echo "== cluster"; kubectl version -o json | jq -c '.serverVersion|{gitVersion,major,minor}'
kubectl api-resources --api-group=admissionregistration.k8s.io | grep -i mutating
kubectl create namespace krateo-system >/dev/null 2>&1
kubectl apply -f hack/mapol/crd.yaml >/dev/null && kubectl wait --for=condition=Established crd/widgets.mapol.example.test crd/gadgets.mapol.example.test --timeout=60s

echo "== render checks (no cluster needed)"
d="$(mktemp -d)"; cp -R helm/child-sso-federation "$d/c"; sed -i "s/CHART_VERSION/0.0.0/g" "$d/c/Chart.yaml"
python3 -c "import yaml;yaml.safe_dump(yaml.safe_load(open('$VALUES')),open('$d/v.yaml','w'))"
out="$(helm template t "$d/c" -f "$d/v.yaml" --set keycloak.source=installer --set keycloakDatabase.imageName="$PIN" --show-only templates/98-platform-defaults-policy.yaml 2>&1)" \
  && res 16 FAIL "rendered on a cluster that does not serve MutatingAdmissionPolicy v1" \
  || { echo "$out" | grep -q "needs a cluster that serves admissionregistration.k8s.io/v1 MutatingAdmissionPolicy" && res 16 PASS "no MutatingAdmissionPolicy v1 in the API versions: the render fails with $(echo "$out" | grep -o 'platformDefaults.enabled needs[^.]*')" || res 16 FAIL "wrong message: $out"; }
out="$(render "$(sets spec.componentValues.horizon.conf.horizon.local_settings.config.csrf_trusted_origins)['value']=[]" 2>&1)" \
  && res 17 FAIL "a missing required value rendered" \
  || { echo "$out" | grep -q "csrf_trusted_origins has no value, and the platform must provide it. The public Horizon address comes from the platform base domain." && res 17 PASS "a required value that is missing stops the render, naming the path: $(echo "$out" | grep -o 'platformDefaults.sets: [^S]*')" || res 17 FAIL "wrong message: $out"; }
out="$(render "v['platformDefaults']['enabled']=False" 2>&1)"; echo "$out" | grep -q "MutatingAdmissionPolicy" && res 18 FAIL "disabled renders a policy" || res 18 PASS "off by default / disabled: nothing is rendered"
render "$(sets spec.console.url)['value']=''" | grep -q "console" && res 19 FAIL "an empty host still renders console.url" || res 19 PASS "no base domain: console.url is left out of the policy, the rest is rendered"

echo "== case 7: negative control, no policy"
mk neg v1 '{}' | kubectl create -f - >/dev/null
chk 7 neg '(.spec.scheduling==null) and (.spec.componentValues==null)' "without the policy the fields are empty"
echo "spec stored: $(get neg | jq -c .spec)"

echo "== ApplyConfiguration attempts (informational: the chart uses JSONPatch)"
kubectl apply -f hack/mapol/applyconfiguration-attempts.yaml
sleep 8
kubectl delete mutatingadmissionpolicybinding ac-typed ac-untyped --ignore-not-found >/dev/null 2>&1
kubectl apply -f - <<'B' >/dev/null
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicyBinding
metadata: {name: ac-typed}
spec:
  policyName: ac-typed
B
sleep 8
for i in 1 2 3; do out="$(mk ac-typed-$i v1 '{}' | kubectl create -f - 2>&1)"; echo "ac-typed try $i: $out"; sleep 3; done
echo "ac-typed stored: $(get ac-typed-3 2>&1 | jq -c .spec 2>/dev/null)"
kubectl delete mutatingadmissionpolicybinding ac-typed >/dev/null
kubectl delete mutatingadmissionpolicy ac-typed ac-untyped --ignore-not-found >/dev/null
kubectl delete widgets.mapol.example.test --all -n default >/dev/null

echo "== the policy from the chart"
render | kubectl apply -f -
wait_active '.spec.componentValues.horizon.network.node_port.enabled==false' || res 0 FAIL "policy not active"

echo "== case 14a: the policy matches only the target resources"
rules="$(kubectl get mutatingadmissionpolicy platform-defaults -o json | jq -c '[.spec.matchConstraints.resourceRules[]|{apiGroups,resources,operations}]')"
echo "resourceRules: $rules; namespaceSelector/objectSelector: $(kubectl get mutatingadmissionpolicy platform-defaults -o json | jq -c '[.spec.matchConstraints.namespaceSelector,.spec.matchConstraints.objectSelector]')"
[ "$rules" = '[{"apiGroups":["mapol.example.test"],"resources":["widgets","gadgets"],"operations":["CREATE","UPDATE"]}]' ] && res 14 PASS "resourceRules cover only the target group and resources" || res 14 FAIL "unexpected resourceRules"
echo "failurePolicy: $(kubectl get mutatingadmissionpolicy platform-defaults -o jsonpath='{.spec.failurePolicy}')"

echo "== case 1: object without componentValues"
mk c1 v1 '{}' | kubectl create -f -
chk 1 c1 "$ALL" "all fields set"

echo "== case 2: other components and an existing auth block"
mk c2 v1 '{"componentValues":{"keystone":{"conf":{"keep":1}},"horizon":{"labels":{"dashboard":{"node":"mine"}},"conf":{"horizon":{"local_settings":{"config":{"auth":{"sso":{"enabled":true}},"debug":"x"}},"other":"y"}},"images":{"tag":"t"}}}}' | kubectl create -f -
chk 2 c2 "$ALL" "platform fields set"
chk 2 c2 '.spec.componentValues.keystone.conf.keep==1 and .spec.componentValues.horizon.conf.horizon.local_settings.config.auth.sso.enabled==true and .spec.componentValues.horizon.conf.horizon.local_settings.config.debug=="x" and .spec.componentValues.horizon.conf.horizon.other=="y" and .spec.componentValues.horizon.images.tag=="t" and .spec.componentValues.horizon.labels=={dashboard:{node:"mine"}}' "merged, nothing lost (a tenant's own labels too)"

echo "== case 3: opposite values sent"
mk c3 v1 '{"scheduling":{"controlPlaneNodeLabel":{"key":"x","value":"y"}},"componentValues":{"horizon":{"network":{"node_port":{"enabled":true},"dashboard":{"service":{"type":"NodePort"}}},"conf":{"horizon":{"local_settings":{"config":{"use_ssl":"False","csrf_trusted_origins":["http://evil"]}}}}}}}' | kubectl create -f -
chk 3 c3 "$ALL" "overwritten"

echo "== case 4: UPDATE by full replace, then a second identical apply"
mk c4 v1 '{}' | kubectl create -f - >/dev/null
echo "before replace: generation=$(get c4 | jq .metadata.generation) rv=$(get c4 | jq -r .metadata.resourceVersion)"
mk c4 v1 '{}' | kubectl replace -f -
chk 4 c4 "$ALL" "replace without the fields sets them again"
echo "after replace: generation=$(get c4 | jq .metadata.generation) rv=$(get c4 | jq -r .metadata.resourceVersion)"
mk c4b v1 '{}' | kubectl apply -f -
g1="$(get c4b | jq .metadata.generation)"; r1="$(get c4b | jq -r .metadata.resourceVersion)"
mk c4b v1 '{}' | kubectl apply -f -
g2="$(get c4b | jq .metadata.generation)"; r2="$(get c4b | jq -r .metadata.resourceVersion)"
echo "apply twice: generation $g1 -> $g2, resourceVersion $r1 -> $r2"
[ "$g1" = "$g2" ] && res 4 PASS "second identical apply leaves metadata.generation at $g1" || res 4 FAIL "generation moved $g1 -> $g2"
chk 4 c4b "$ALL" "fields still set after the second apply"

echo "== case 5: a served version whose schema has no scheduling or console (policy matches v1 and v2)"
mk c5 v2 '{"componentValues":{"keystone":{"conf":{"keep":1}}}}' | kubectl create -f - && res 5 PASS "v2 object accepted" || res 5 FAIL "v2 object rejected"
echo "stored, read as v1: $(get c5 | jq -c .spec)"
echo "read as v2: $(kubectl get widgets.v2.mapol.example.test c5 -n default -o json | jq -c .spec)"

echo "== case 9: a schema WITHOUT scheduling and console (an older blueprint version), same policy"
mkg() { printf '{"apiVersion":"mapol.example.test/v1","kind":"Gadget","metadata":{"name":"%s","namespace":"default"},"spec":%s}' "$1" "$2"; }
mkg g1 '{"componentValues":{"keystone":{"conf":{"keep":1}}}}' | kubectl create -f - && res 9 PASS "object of a schema without the fields is accepted" || res 9 FAIL "object of a schema without the fields is rejected"
echo "stored: $(kubectl get gadgets.v1.mapol.example.test g1 -o json | jq -c .spec)"
kubectl get gadgets.v1.mapol.example.test g1 -o json | jq -e '(.spec.scheduling==null) and (.spec.console==null) and (.spec.componentValues.keystone.conf.keep==1) and (.spec.componentValues.horizon.network.node_port.enabled==false)' >/dev/null && res 9 PASS "scheduling and console are not stored (the schema prunes them); the rest of the object is set and intact" || res 9 FAIL "unexpected stored shape"

echo "== case 6: opt-out, a platform whose nodes carry the label (render-time: the value is left empty)"
render "$(sets spec.scheduling.controlPlaneNodeLabel)['value']=''" | kubectl apply -f - >/dev/null
until_seen c6 '.spec.scheduling==null' 30 && res 6 PASS "after the upgrade the next write has no scheduling" || res 6 FAIL "scheduling still set"
chk 6 "$LAST" '(.spec.scheduling==null) and (.spec.componentValues.horizon.network.node_port.enabled==false) and (.spec.componentValues.horizon.conf.horizon.local_settings.config.use_ssl=="True")' "scheduling not set, the rest is"

echo "== case 10: no base domain: console.url is left out, not built from nothing"
render "$(sets spec.scheduling.controlPlaneNodeLabel)['value']={'key':'kubernetes.io/os','value':'linux'}; $(sets spec.console.url)['value']=''" | kubectl apply -f - >/dev/null
until_seen c10b '.spec.scheduling!=null' 30 || true
chk 10 "$LAST" '(.spec.console==null) and (.spec.scheduling.controlPlaneNodeLabel.key=="kubernetes.io/os") and (.spec.componentValues.horizon.network.node_port.enabled==false)' "no console at all without a host; scheduling and the rest still set"

echo "== case 11: a label is set when the platform provides one"
render "$(sets spec.console.label)['value']='Open the lab'" | kubectl apply -f - >/dev/null
until_seen c11 '.spec.console.label!=null' 30 || true
chk 11 "$LAST" '.spec.console=={url:"https://horizon.tenant.example.com",label:"Open the lab"}' "console.url and console.label set"

echo "== case 12: a chart upgrade with a changed host takes effect on the next write"
render "$(sets spec.console.url)['value']='https://horizon.other.example.com'; $(sets spec.componentValues.horizon.conf.horizon.local_settings.config.csrf_trusted_origins)['value']=['https://horizon.other.example.com']" | kubectl apply -f - >/dev/null
until_seen c12 '.spec.console.url=="https://horizon.other.example.com"' 30 && res 12 PASS "the new host is on the next object" || res 12 FAIL "host not updated"
chk 12 "$LAST" '.spec.componentValues.horizon.conf.horizon.local_settings.config.csrf_trusted_origins==["https://horizon.other.example.com"]' "origin and url changed together"
echo "an existing object keeps its old values until its next write:"; echo "  c1 console.url: $(get c1 | jq -r .spec.console.url)"
mk c1 v1 '{}' | kubectl replace -f - >/dev/null; echo "  c1 after a write: $(get c1 | jq -r .spec.console.url)"

echo "== case 13: a foreign policy with a ConfigMap parameter is created and deleted: no effect on ours"
kubectl create configmap foreign-params -n krateo-system --from-literal=v=1 >/dev/null
for n in 1 2 3; do
kubectl apply -f - >/dev/null <<P
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicy
metadata: {name: foreign-$n}
spec:
  failurePolicy: Ignore
  reinvocationPolicy: Never
  paramKind: {apiVersion: v1, kind: ConfigMap}
  matchConstraints:
    resourceRules:
      - {apiGroups: [""], apiVersions: [v1], operations: [CREATE], resources: [configmaps]}
  mutations:
    - patchType: JSONPatch
      jsonPatch:
        expression: '[]'
---
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicyBinding
metadata: {name: foreign-$n}
spec:
  policyName: foreign-$n
  paramRef: {name: foreign-params, namespace: krateo-system, parameterNotFoundAction: Deny}
P
sleep 6
kubectl delete mutatingadmissionpolicybinding foreign-$n >/dev/null; kubectl delete mutatingadmissionpolicy foreign-$n >/dev/null
sleep 3
done
kubectl delete configmap foreign-params -n krateo-system >/dev/null
render "$(sets spec.console.url)['value']='https://horizon.third.example.com'; $(sets spec.componentValues.horizon.conf.horizon.local_settings.config.csrf_trusted_origins)['value']=['https://horizon.third.example.com']" | kubectl apply -f - >/dev/null
until_seen c13 '.spec.console.url=="https://horizon.third.example.com"' 30 && res 13 PASS "ours still applies, and a changed value still takes effect, after three foreign policies with a parameter were created and deleted" || res 13 FAIL "ours stopped working"
kubectl create configmap after-foreign -n default --from-literal=a=b >/dev/null && echo "(a ConfigMap is created normally too)"

echo "== case 14b: a policy that cannot be evaluated refuses OUR objects only"
render "v['platformDefaults']['sets'].append({'path':'spec.componentValues.keystone.conf.keep.deeper','value':1})" | kubectl apply -f - >/dev/null
sleep 8
out="$(mk bad1 v1 '{"componentValues":{"keystone":{"conf":{"keep":1}}}}' | kubectl create -f - 2>&1)"; echo "widget with a scalar where the policy needs an object: $out"
case "$out" in *created*) res 14 FAIL "broken policy did not refuse the object";; *) res 14 PASS "the object the policy cannot evaluate is refused (failurePolicy Fail)";; esac
kubectl create configmap other-kind -n default --from-literal=a=b >/dev/null 2>&1 && res 14 PASS "a ConfigMap is created while the policy is broken" || res 14 FAIL "a ConfigMap was refused"
kubectl create service clusterip other-svc -n default --tcp=80:80 >/dev/null 2>&1 && res 14 PASS "a Service is created while the policy is broken" || res 14 FAIL "a Service was refused"
kubectl create namespace other-ns >/dev/null 2>&1 && res 14 PASS "a Namespace is created while the policy is broken" || res 14 FAIL "a Namespace was refused"
render | kubectl apply -f - >/dev/null

echo "== summary: $fails failing case(s)"
[ "$fails" = 0 ]
