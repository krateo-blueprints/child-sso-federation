# Fixture for hack/check-preflight-leaves-core-provider.py --self-test: the block the preflight Job used to run against the
# child's core-provider (planted fault). The check must find it; it is not part of the chart.
CORE_DEPLOY="installer-core-provider"
CORE_IMAGE="ghcr.io/krateo-platformops/core-provider:2.13.4"
if kubectl -n "$NS" get deploy "$CORE_DEPLOY" >/dev/null 2>&1; then
  kubectl -n "$NS" set image "deploy/$CORE_DEPLOY" "*=$CORE_IMAGE" || true
  kubectl -n "$NS" patch deploy "$CORE_DEPLOY" --type=merge \
    -p '{"spec":{"template":{"metadata":{"annotations":{"krateo.io/restartedAt":"1"}}}}}' || true
  kubectl -n "$NS" rollout status "deploy/$CORE_DEPLOY" --timeout=300s || true
fi
