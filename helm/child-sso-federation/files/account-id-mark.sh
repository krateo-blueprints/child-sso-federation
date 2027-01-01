# Used by the Openstack instantiate Job (identityProvider.mode own), after files/lib-kube.sh.
#
# csso_account_id_mark NAMESPACE RESOURCE FILE SECONDS
#   Sets CSSO_OS_FILE to the manifest to create. An Openstack object made while the installation identifies accounts by the subject carries the
#   annotation child-sso-federation.krateo.io/account-id: subject; one made while it uses the user name does not. The preflight Job records which
#   it is in the ConfigMap csso-account-id: this waits up to SECONDS for that. Returns 1, and nothing is created, when it cannot be read.
#   An object that exists already is not looked at further: FILE is used as it is and the create answers AlreadyExists.
csso_account_id_mark() {
  CSSO_OS_FILE=$3
  if csso_first_apply kubectl -n "$1" get "$2" openstack -o name; then return 0; fi
  case "$CSSO_OUT" in
    *"(NotFound)"*) ;;
    *) echo "[account-id] cannot tell whether the Openstack object exists: $CSSO_OUT" >&2; return 1 ;;
  esac
  _csso_end=$(( $(date +%s) + $4 ))
  while :; do
    if ! _csso_state=$(kubectl -n "$1" get configmap csso-account-id -o jsonpath='{.data.accountId}'); then
      echo "[account-id] cannot read the ConfigMap csso-account-id. The Openstack object was not created" >&2; return 1
    fi
    case "$_csso_state" in
      username) echo "[account-id] accounts are identified by the user name: the Openstack object gets no mark"; return 0 ;;
      subject) break ;;
      "") ;;
      *) echo "[account-id] the ConfigMap csso-account-id holds an unknown value: $_csso_state. The Openstack object was not created" >&2; return 1 ;;
    esac
    if [ "$(date +%s)" -ge "$_csso_end" ]; then
      echo "[account-id] TIMEOUT: the preflight Job has not recorded in the ConfigMap csso-account-id how accounts are identified; see its log. The Openstack object was not created" >&2; return 1
    fi
    echo "[account-id] waiting for the preflight Job to record how accounts are identified"; sleep "${CSSO_POLL_SECONDS:-5}"
  done
  CSSO_OS_FILE=$(mktemp) || return 1
  if ! kubectl annotate --local -f "$3" child-sso-federation.krateo.io/account-id=subject -o yaml > "$CSSO_OS_FILE"; then
    echo "[account-id] cannot mark the Openstack manifest. The Openstack object was not created" >&2; return 1
  fi
}
