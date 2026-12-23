#!/usr/bin/env bash
# A kind cluster with the REAL core-provider, which generates the Openstack composition CRD from the openstack chart exactly as on a platform.
# Used by proof.sh (owned fields) and by the late-arrival proof. Needs docker, kind, kubectl, helm. Prints the time the CRD took to appear.
#   CORE_PROVIDER_VERSION  chart and image version of core-provider (default: the one the OVH platform ran on 2026-12-22)
#   OPENSTACK_VERSION      chart version of the openstack blueprint whose CRD is generated (default 0.3.77)
#   KIND_NODE              node image
#   NO_CD=1                stop after core-provider is installed: no CompositionDefinition, so no CRD yet (the late-arrival proof applies it itself)
# After it returns, the CRD openstacks.composition.krateo.io serves v<X-Y-Z> and is Established, the core-provider and the composition
# controller are SCALED TO ZERO (nothing reconciles an Openstack CR in the tests that follow), and the CRD is saved to $OUT/openstack-crd.yaml.
set -Eeuo pipefail
CORE_PROVIDER_VERSION=${CORE_PROVIDER_VERSION:-2.13.184}
OPENSTACK_VERSION=${OPENSTACK_VERSION:-0.3.77}
KIND_NODE=${KIND_NODE:-mirror.gcr.io/kindest/node:v1.36.1@sha256:3489c7674813ba5d8b1a9977baea8a6e553784dab7b84759d1014dbd78f7ebd5}
OUT=${OUT:-./out}; mkdir -p "$OUT"
NS=krateo-system
VER="v$(echo "$OPENSTACK_VERSION" | tr . -)"
log() { printf '%s [kind] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
kind get clusters 2>/dev/null | grep -qx owned && kind delete cluster --name owned
kind create cluster --name owned --image "$KIND_NODE" --wait 120s
kubectl create namespace "$NS"
helm install core-provider-crds "oci://ghcr.io/krateo-platformops/charts/core-provider-crds" --version "$CORE_PROVIDER_VERSION" -n "$NS" --wait --timeout 5m
helm install core-provider "oci://ghcr.io/krateo-platformops/charts/core-provider" --version "$CORE_PROVIDER_VERSION" -n "$NS" --wait --timeout 8m
kubectl -n "$NS" get deploy -o wide
[ "${NO_CD:-}" = 1 ] && { log "core-provider is up, no CompositionDefinition applied (NO_CD=1)"; exit 0; }
T0=$(date +%s)
kubectl apply -f - <<YAML
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata:
  name: openstack
  namespace: $NS
spec:
  chart:
    url: oci://ghcr.io/krateo-blueprints/charts/openstack
    version: "$OPENSTACK_VERSION"
YAML
for i in $(seq 1 120); do
  s=$(kubectl get crd openstacks.composition.krateo.io -o jsonpath="{.spec.versions[?(@.name==\"$VER\")].served}" 2>/dev/null || true)
  e=$(kubectl get crd openstacks.composition.krateo.io -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null || true)
  [ "$s" = true ] && [ "$e" = True ] && break
  sleep 5
done
[ "$s" = true ] && [ "$e" = True ] || { log "the CRD never served $VER and Established"; kubectl -n "$NS" get compositiondefinition openstack -o yaml | tail -40; kubectl -n "$NS" logs deploy/core-provider --tail=60; exit 1; }
log "openstacks.composition.krateo.io serves $VER and is Established $(( $(date +%s) - T0 )) s after the CompositionDefinition was applied"
kubectl get crd openstacks.composition.krateo.io -o yaml > "$OUT/openstack-crd.yaml"
kubectl -n "$NS" scale deploy --all --replicas=0 >/dev/null
for i in $(seq 1 30); do [ -z "$(kubectl -n "$NS" get pods -o name 2>/dev/null)" ] && break; sleep 2; done
log "core-provider and the composition controller are scaled to zero: $(kubectl -n "$NS" get deploy -o name | tr '\n' ' ')"
