# Used by the Job csso-tenant-kogs around its apply of the two provider Compositions. A switch that went off and on again can find the removal
# (remove.sh) stopped half way: a Composition that is being deleted, or one told to put nothing back. On a first installation it finds neither.
# A provider definition that an order still holds needs nothing here: its kind, its Configuration and its controller stay, and the platform makes
# a new definition once the order is gone. The Configuration outlives the definition.
csso_tenant_sleep() { sleep "${CSSO_POLL_SECONDS:-15}"; }
CSSO_TENANT_AGAIN="The Job tries again some times by itself. If it has failed for good: once that is solved, delete the Job and upgrade the release."
# csso_tenant_stopped NS SECONDS: waits until the pod of a removal that is still running is gone; it would take away what is made here.
# Returns 1 after SECONDS, with the reason as the last line.
csso_tenant_stopped() {
  _csso_end=$(( $(date +%s) + $2 ))
  while :; do
    _csso_d=$(kubectl -n "$1" get pods -l csso.krateo.io/tenant-removal=true -o name) || _csso_d="(no answer from the cluster)"
    [ -n "$_csso_d" ] || return 0
    if [ "$(date +%s)" -ge "$_csso_end" ]; then
      echo "[tenant-kogs] TIMEOUT after $2 s: the removal's pod is not gone: $_csso_d. Nothing was applied. $CSSO_TENANT_AGAIN" >&2; return 1
    fi
    echo "[tenant-kogs] waiting for a running removal to stop"; csso_tenant_sleep
  done
}
# csso_tenant_settled NS RESOURCE NAME SECONDS: waits while that object is being deleted. An apply would go to the old object and vanish with it.
# Returns 1 after SECONDS, with the reason as the last line.
csso_tenant_settled() {
  _csso_end=$(( $(date +%s) + $4 ))
  while :; do
    _csso_d=$(kubectl -n "$1" get "$2" "$3" -o jsonpath='{.metadata.deletionTimestamp}' --ignore-not-found) || _csso_d="(no answer from the cluster)"
    [ -n "$_csso_d" ] || return 0
    if [ "$(date +%s)" -ge "$_csso_end" ]; then
      echo "[tenant-kogs] TIMEOUT after $4 s: $2 $3 is still being deleted, since $_csso_d. See its finalizers and its controller's log. $CSSO_TENANT_AGAIN" >&2; return 1
    fi
    echo "[tenant-kogs] waiting until $2 $3 of the removal before is gone"; csso_tenant_sleep
  done
}
# csso_tenant_resume NS RESOURCE NAME: takes back what remove.sh set, so that the platform puts missing provider definitions back
csso_tenant_resume() {
  _csso_p=$(kubectl -n "$1" get "$2" "$3" -o jsonpath='{.metadata.annotations.krateo\.io/management-policy}') || return 1
  [ "$_csso_p" = observe-delete ] || return 0
  kubectl -n "$1" annotate "$2" "$3" krateo.io/management-policy- >/dev/null || return 1
  echo "[tenant-kogs] $3: the removal had told the platform to put nothing back; taken back"
}
