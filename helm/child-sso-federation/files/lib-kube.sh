# Shared by the preflight Job (10) and the Openstack instantiate Job (61): one text, included by both (files/lib-kube.sh).
#
# csso_wait_crd CRD VERSION SECONDS
#   Waits until the CRD serves VERSION AND its Established condition is True. A CRD that exists is not one that serves the version applied
#   next: on an upgrade the old version is served until core-provider has regenerated the CRD for the new chart, and a CRD that is served
#   but not yet Established still answers "no matches for kind". Returns 1 after SECONDS.
csso_wait_crd() {
  _csso_end=$(( $(date +%s) + $3 ))
  while :; do
    _csso_served=$(kubectl get crd "$1" -o jsonpath="{.spec.versions[?(@.name==\"$2\")].served}" 2>/dev/null) || _csso_served=""
    _csso_est=$(kubectl get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null) || _csso_est=""
    [ "$_csso_served" = "true" ] && [ "$_csso_est" = "True" ] && return 0
    if [ "$(date +%s)" -ge "$_csso_end" ]; then
      [ "$_csso_served" = "true" ] || echo "[wait] TIMEOUT: $1 does not serve $2" >&2
      [ "$_csso_est" = "True" ] || echo "[wait] TIMEOUT: $1 is not Established" >&2
      return 1
    fi
    echo "[wait] waiting for $1 to serve $2 (now: ${_csso_served:-no}) and be Established (now: ${_csso_est:-no})"; sleep "${CSSO_POLL_SECONDS:-5}"
  done
}
# csso_wait_kind CRD SECONDS
#   Waits until the CRD exists, is Established, and serves at least one version other than the placeholder `vacuum` that core-provider adds
#   to a kind it generates (served false, storage true). Which version is served is not this release's business: it writes no object of the
#   kinds it waits for. Returns 1 after SECONDS and says which of the two is missing.
csso_wait_kind() {
  _csso_end=$(( $(date +%s) + $2 ))
  while :; do
    _csso_vers=$(kubectl get crd "$1" -o jsonpath='{range .spec.versions[?(@.served==true)]}{.name}{"\n"}{end}' 2>/dev/null | grep -v '^vacuum$' | head -1) || _csso_vers=""
    _csso_est=$(kubectl get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null) || _csso_est=""
    [ -n "$_csso_vers" ] && [ "$_csso_est" = "True" ] && return 0
    if [ "$(date +%s)" -ge "$_csso_end" ]; then
      [ -n "$_csso_vers" ] || echo "[wait] TIMEOUT: $1 serves no version (the platform installer's definition has not generated it)" >&2
      [ "$_csso_est" = "True" ] || echo "[wait] TIMEOUT: $1 is not Established" >&2
      return 1
    fi
    echo "[wait] waiting for $1 to serve a version (now: ${_csso_vers:-none}) and be Established (now: ${_csso_est:-no})"; sleep "${CSSO_POLL_SECONDS:-5}"
  done
}
# csso_first_apply COMMAND...
#   Runs the command (the FIRST apply or create of a kind). The output, stdout and stderr together, is left in CSSO_OUT and the command's
#   status is returned; nothing is printed. While, and only while, the answer says that the TYPE itself is unknown to the API server ("no
#   matches for kind", "the server doesn't have a resource type", "the server could not find the requested resource", "Resource kind ... not found": discovery has not
#   caught up with a CRD that was just served) the command is repeated every CSSO_POLL_SECONDS (default 3) for at most CSSO_RETRY_SECONDS
#   (default 60). Any other answer, whether an error or not, ends at once: a refusal is a refusal, not a delay.
csso_first_apply() {
  _csso_end=$(( $(date +%s) + ${CSSO_RETRY_SECONDS:-60} ))
  while :; do
    if CSSO_OUT=$("$@" 2>&1); then return 0; else _csso_rc=$?; fi
    case "$CSSO_OUT" in
      *"no matches for kind"*|*"doesn't have a resource type"*|*"could not find the requested resource"*) ;;
      # measured on a real API server just after the CRD became Established: ServiceUnavailable "Resource kind <group/version>, Kind=<K> not found"
      *"Resource kind "*"not found"*) ;;
      *) return "$_csso_rc" ;;
    esac
    if [ "$(date +%s)" -ge "$_csso_end" ]; then return "$_csso_rc"; fi
    echo "[apply] the API server does not know the type yet; repeating in ${CSSO_POLL_SECONDS:-3}s" >&2
    sleep "${CSSO_POLL_SECONDS:-3}"
  done
}
# csso_apply_or_die COMMAND...   csso_first_apply, then print the output; a failure prints it to stderr and exits 1.
csso_apply_or_die() {
  if csso_first_apply "$@"; then printf '%s\n' "$CSSO_OUT"; else printf '%s\n' "$CSSO_OUT" >&2; exit 1; fi
}
