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
render() { # extra helm args
  local d; d="$(mktemp -d)"; cp -R helm/child-sso-federation "$d/c"; sed -i "s/CHART_VERSION/0.0.0/g" "$d/c/Chart.yaml"
  helm template t "$d/c" -f hack/mapol/values.yaml "$@" --show-only templates/98-platform-defaults-policy.yaml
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


probe_mode() {
echo "== isolated parameter probe (first policy in the cluster): does a policy see a changed or deleted parameter?"
kubectl create configmap probe-params -n krateo-system --from-literal=v=one >/dev/null
kubectl apply -f - >/dev/null <<'P'
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicy
metadata: {name: param-probe}
spec:
  failurePolicy: Fail
  reinvocationPolicy: Never
  paramKind: {apiVersion: v1, kind: ConfigMap}
  matchConstraints:
    resourceRules:
      - {apiGroups: [mapol.example.test], apiVersions: [v1], operations: [CREATE, UPDATE], resources: [widgets]}
  mutations:
    - patchType: JSONPatch
      jsonPatch:
        expression: '[JSONPatch{op: "add", path: "/spec/componentValues/keystone/probe", value: params.data.v}]'
---
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicyBinding
metadata: {name: param-probe}
spec:
  policyName: param-probe
  paramRef: {name: probe-params, namespace: krateo-system, parameterNotFoundAction: Deny}
P
probe() { mk "$1" v1 '{"componentValues":{"keystone":{}}}' | kubectl create -f - 2>&1 | tail -1; get "$1" 2>/dev/null | jq -c '.spec.componentValues.keystone'; }
for i in 1 2 3 4 5 6 7 8 9 10; do o="$(probe "pp-$i")"; case "$o" in *one*) break;; esac; sleep 2; done
echo "probe, parameter v=one: $o"
kubectl patch configmap probe-params -n krateo-system --type merge -p '{"data":{"v":"two"}}' >/dev/null
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do o="$(probe "pq-$i")"; case "$o" in *two*) break;; esac; sleep 2; done
echo "probe after the parameter changed to two (attempt $i): $o"
kubectl delete configmap probe-params -n krateo-system >/dev/null
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do o="$(probe "pr-$i")"; case "$o" in *created*) sleep 2;; *) break;; esac; done
echo "probe after the parameter was deleted (attempt $i): $o"
  echo "== the same policy deleted and created again, with the parameter back in place"
  kubectl delete mutatingadmissionpolicybinding param-probe >/dev/null; kubectl delete mutatingadmissionpolicy param-probe >/dev/null
  kubectl create configmap probe-params -n krateo-system --from-literal=v=three >/dev/null
  sleep 5
  kubectl apply -f - >/dev/null <<'P'
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicy
metadata: {name: param-probe}
spec:
  failurePolicy: Fail
  reinvocationPolicy: Never
  paramKind: {apiVersion: v1, kind: ConfigMap}
  matchConstraints:
    resourceRules:
      - {apiGroups: [mapol.example.test], apiVersions: [v1], operations: [CREATE, UPDATE], resources: [widgets]}
  mutations:
    - patchType: JSONPatch
      jsonPatch:
        expression: '[JSONPatch{op: "add", path: "/spec/componentValues/keystone/probe", value: params.data.v}]'
---
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicyBinding
metadata: {name: param-probe}
spec:
  policyName: param-probe
  paramRef: {name: probe-params, namespace: krateo-system, parameterNotFoundAction: Deny}
P
  for i in $(seq 1 15); do o="$(probe "ps-$i")"; case "$o" in *three*) break;; esac; sleep 2; done
  echo "probe after delete and re-create of the policy (attempt $i): $o"
}

echo "== cluster"; kubectl version -o json | jq -c '.serverVersion|{gitVersion,major,minor}'
kubectl api-resources --api-group=admissionregistration.k8s.io | grep -i mutating
kubectl create namespace krateo-system >/dev/null 2>&1
kubectl apply -f hack/mapol/crd.yaml >/dev/null && kubectl wait --for=condition=Established crd/widgets.mapol.example.test crd/gadgets.mapol.example.test --timeout=60s

[ "${1:-}" = probe ] && { probe_mode; exit 0; }

echo "== case 7: negative control, no policy"
mk neg v1 '{}' | kubectl create -f - >/dev/null
chk 7 neg '(.spec.scheduling==null) and (.spec.componentValues==null)' "without the policy the fields are empty"
echo "spec stored: $(get neg | jq -c .spec)"

render | kubectl apply -f - --dry-run=server >/dev/null 2>&1 && echo "(policy objects accepted by the server dry-run)"
render --show-only templates/98-platform-defaults-policy.yaml | yq_unused=1 awk 'BEGIN{p=1} /^kind: MutatingAdmissionPolicy/{p=0} {print}' >/dev/null
# the parameter ConfigMap first
render | python3 -c '
import sys,yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"]=="ConfigMap": print(yaml.safe_dump(d))' | kubectl apply -f -

echo "== ApplyConfiguration attempts"
kubectl apply -f hack/mapol/applyconfiguration-attempts.yaml
sleep 8
for p in ac-typed ac-untyped; do
  echo "-- $p: type-checking status: $(kubectl get mutatingadmissionpolicy $p -o jsonpath='{.status}' 2>&1)"
  kubectl delete mutatingadmissionpolicybinding ac-typed ac-untyped --ignore-not-found >/dev/null 2>&1
done
# one policy at a time, so each result is that policy's own
kubectl apply -f - <<'B' >/dev/null
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicyBinding
metadata: {name: ac-typed}
spec:
  policyName: ac-typed
B
sleep 8
for i in 1 2 3 4; do
  out="$(mk ac-typed-$i v1 '{}' | kubectl create -f - 2>&1)"; echo "ac-typed try $i: $out"; sleep 3
done
echo "ac-typed stored: $(get ac-typed-4 2>&1 | jq -c .spec 2>/dev/null)"
kubectl delete mutatingadmissionpolicybinding ac-typed >/dev/null
kubectl apply -f - <<'B' >/dev/null
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicyBinding
metadata: {name: ac-untyped}
spec:
  policyName: ac-untyped
B
sleep 8
for i in 1 2 3 4; do
  out="$(mk ac-untyped-$i v1 '{}' | kubectl create -f - 2>&1)"; echo "ac-untyped try $i: $out"; sleep 3
done
echo "ac-untyped stored: $(get ac-untyped-4 2>&1 | jq -c .spec 2>/dev/null)"
kubectl delete mutatingadmissionpolicybinding ac-untyped --ignore-not-found >/dev/null
kubectl delete mutatingadmissionpolicy ac-typed ac-untyped >/dev/null
kubectl delete widgets.mapol.example.test --all -n default >/dev/null

echo "== JSONPatch policy from the chart"
render | kubectl apply -f -
wait_active '.spec.componentValues.horizon.network.node_port.enabled==false' || res 0 FAIL "policy not active"
kubectl delete "$W" -n default -l '!x' --all >/dev/null 2>&1

echo "== case 1: object without componentValues"
mk c1 v1 '{}' | kubectl create -f -
chk 1 c1 "$ALL" "all fields set"

echo "== case 2: other components and an existing auth block"
mk c2 v1 '{"componentValues":{"keystone":{"conf":{"keep":1}},"horizon":{"labels":{"dashboard":{"node":"mine"}},"conf":{"horizon":{"local_settings":{"config":{"auth":{"sso":{"enabled":true}},"debug":"x"}},"other":"y"}},"images":{"tag":"t"}}}}' | kubectl create -f -
chk 2 c2 "$ALL" "platform fields set"
chk 2 c2 '.spec.componentValues.keystone.conf.keep==1 and .spec.componentValues.horizon.conf.horizon.local_settings.config.auth.sso.enabled==true and .spec.componentValues.horizon.conf.horizon.local_settings.config.debug=="x" and .spec.componentValues.horizon.conf.horizon.other=="y" and .spec.componentValues.horizon.images.tag=="t" and .spec.componentValues.horizon.labels=={dashboard:{node:"mine"}}' "merged, nothing lost"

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
[ "$r1" = "$r2" ] && echo "(resourceVersion unchanged too)" || echo "(resourceVersion changed $r1 -> $r2)"
chk 4 c4b "$ALL" "fields still set after the second apply"

echo "== case 5: a served version whose schema has no scheduling (policy matches v1 and v2)"
mk c5 v2 '{"componentValues":{"keystone":{"conf":{"keep":1}}}}' | kubectl create -f - && res 5 PASS "v2 object accepted" || res 5 FAIL "v2 object rejected"
echo "stored, read as v1: $(get c5 | jq -c .spec)"
echo "read as v2: $(kubectl get widgets.v2.mapol.example.test c5 -n default -o json | jq -c .spec)"
echo "-- policy matching v1 only (equivalent matching)"
render --set 'platformDefaults.target.versions={v1}' | kubectl apply -f -
sleep 6
mk c5b v2 '{"componentValues":{"keystone":{"conf":{"keep":1}}}}' | kubectl create -f - && res 5 PASS "v2 object accepted under a v1-only policy" || res 5 FAIL "v2 object rejected under a v1-only policy"
echo "stored (v1-only policy), read as v1: $(get c5b | jq -c .spec)"
render | kubectl apply -f -
sleep 6

echo "== case 9: a schema WITHOUT scheduling and console (an older blueprint version), same policy"
mkg() { printf '{"apiVersion":"mapol.example.test/v1","kind":"Gadget","metadata":{"name":"%s","namespace":"default"},"spec":%s}' "$1" "$2"; }
mkg g1 '{"componentValues":{"keystone":{"conf":{"keep":1}}}}' | kubectl create -f - && res 9 PASS "object of a schema without the fields is accepted" || res 9 FAIL "object of a schema without the fields is rejected"
echo "stored: $(kubectl get gadgets.v1.mapol.example.test g1 -o json | jq -c .spec)"
kubectl get gadgets.v1.mapol.example.test g1 -o json | jq -e '(.spec.scheduling==null) and (.spec.console==null) and (.spec.componentValues.keystone.conf.keep==1)' >/dev/null && res 9 PASS "scheduling and console are not stored (the schema prunes them); the rest of the object is intact" || res 9 FAIL "unexpected stored shape"
echo "== case 6: opt-out for a platform whose nodes carry the label"
kubectl patch configmap platform-defaults -n krateo-system --type merge -p '{"data":{"scheduling":"false"}}' >/dev/null
# The policy reads the parameter through an informer: poll until a new object shows the changed parameter.
t0=$SECONDS
for i in $(seq 1 30); do
  mk "c6-$i" v1 '{}' | kubectl create -f - >/dev/null 2>&1
  if get "c6-$i" | jq -e '.spec.scheduling==null' >/dev/null; then break; fi; sleep 2
done
echo "parameter ConfigMap data now: $(kubectl get cm platform-defaults -n krateo-system -o jsonpath='{.data}')"
echo "parameter change seen by the policy after $((SECONDS - t0))s ($i object(s))"
if get "c6-$i" | jq -e '.spec.scheduling!=null' >/dev/null; then
  echo "-- not seen: delete and recreate the policy, the binding and the ConfigMap (scheduling=false) and poll again"
  B="$(mktemp)"
  render | python3 -c '
import sys,yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"]=="MutatingAdmissionPolicyBinding": print(yaml.safe_dump(d))' > "$B"
  echo "-- policies and bindings now:"; kubectl get mutatingadmissionpolicy,mutatingadmissionpolicybinding
  kubectl get mutatingadmissionpolicybinding platform-defaults -o yaml | sed -n '/^spec:/,$p'
  render | kubectl delete -f - --ignore-not-found --wait=true >/dev/null 2>&1
  kubectl create configmap platform-defaults -n krateo-system --from-literal=horizonHost=horizon.tenant.example.com --from-literal=scheduling=false >/dev/null
  render | python3 -c '
import sys,yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"]!="ConfigMap": print("---"); print(yaml.safe_dump(d))' | kubectl apply -f - >/dev/null
  for j in $(seq 1 20); do
    mk "c6b-$j" v1 '{}' | kubectl create -f - >/dev/null 2>&1
    if get "c6b-$j" | jq -e '.spec.scheduling==null' >/dev/null; then echo "seen after the binding was recreated (object $j)"; i="b-$j"; break; fi; sleep 2
  done
fi
c6name="c6-$i"; [ "${i#b-}" != "$i" ] && c6name="c6b-${i#b-}"
chk 6 "$c6name" '(.spec.scheduling==null) and (.spec.componentValues.horizon.network.node_port.enabled==false) and (.spec.componentValues.horizon.conf.horizon.local_settings.config.use_ssl=="True") and (.spec.console.url=="https://horizon.tenant.example.com")' "scheduling not set, the rest is"
kubectl patch configmap platform-defaults -n krateo-system --type merge -p '{"data":{"scheduling":"true"}}' >/dev/null

echo "== case 10: the platform has no base domain: console.url is left out, not built from nothing"
kubectl patch configmap platform-defaults -n krateo-system --type merge -p '{"data":{"horizonHost":""}}' >/dev/null
for i in $(seq 1 20); do
  mk "c10-$i" v1 '{}' | kubectl create -f - >/dev/null 2>&1
  if get "c10-$i" | jq -e '.spec.console==null' >/dev/null; then break; fi; sleep 2
done
chk 10 "c10-$i" '(.spec.console==null) and (.spec.componentValues.horizon.network.node_port.enabled==false)' "no console.url (and no label) without a host, the rest still set"
kubectl patch configmap platform-defaults -n krateo-system --type merge -p '{"data":{"horizonHost":"horizon.tenant.example.com","consoleLabel":"Open the lab"}}' >/dev/null
for i in $(seq 1 20); do
  mk "c11-$i" v1 '{}' | kubectl create -f - >/dev/null 2>&1
  if get "c11-$i" | jq -e '.spec.console.label!=null' >/dev/null; then break; fi; sleep 2
done
chk 11 "c11-$i" '.spec.console=={url:"https://horizon.tenant.example.com",label:"Open the lab"}' "a non-empty label parameter sets console.label"

echo "== failurePolicy Fail: parameter ConfigMap missing (poll: the policy reads the parameter through an informer)"
kubectl delete configmap platform-defaults -n krateo-system >/dev/null
for i in $(seq 1 30); do
  out="$(mk "c8-$i" v1 '{}' | kubectl create -f - 2>&1)"
  case "$out" in *created*) sleep 2;; *) break;; esac
done
echo "attempt $i: $out"
case "$out" in *created*)
  echo "-- not refused: recreate the binding and try again"
  B="$(mktemp)"; render | python3 -c '
import sys,yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"]=="MutatingAdmissionPolicyBinding": print(yaml.safe_dump(d))' > "$B"
  kubectl delete mutatingadmissionpolicybinding platform-defaults >/dev/null; kubectl apply -f "$B" >/dev/null
  for j in $(seq 1 20); do out="$(mk "c8b-$j" v1 '{}' | kubectl create -f - 2>&1)"; case "$out" in *created*) sleep 2;; *) break;; esac; done
  echo "after recreating the binding, attempt $j: $out"
  case "$out" in *created*) res 8 FAIL "creation was NOT refused with the parameter missing, even after the binding was recreated";; *) res 8 PASS "refused only after the binding was recreated (the parameter deletion alone was not noticed)";; esac;; *) res 8 PASS "creation refused with the parameter missing (failurePolicy Fail / parameterNotFoundAction Deny)";; esac
echo "== summary: $fails failing case(s)"
[ "$fails" = 0 ]
