# Which value identifies an account in Keystone: the subject (OIDC `sub`) or the user name. Included by the preflight Job (identityProvider.mode own), after files/lib-kube.sh.
#
# csso_account_id NAMESPACE SWITCH STATED
#   SWITCH  keystone.backchannelLogout.enabled (true: the subject). STATED  keystone.accountId (subject, username or empty), used only when nothing else decides.
#   Sets CSSO_ACCOUNT_ID to subject or username and returns 0. Returns 1, and changes nothing, when the answer is not certain: only a NotFound
#   from the API server means "not there", any other error is a refusal.
#   The first that applies: the switch; the mapping that exists keeps its form; no Openstack object: a new installation, the subject; the recorded
#   state (ConfigMap csso-account-id); every Openstack object marked at its creation; STATED.
csso_account_id() {
  CSSO_ACCOUNT_ID=""
  if [ "$2" = "true" ]; then
    CSSO_ACCOUNT_ID=subject; echo "[account-id] keystone.backchannelLogout.enabled: the account id comes from the subject"; return 0
  fi
  if _csso_there "" crd identitymappings.identity.openstack.krateo.io; then
    if _csso_there "$1" identitymappings.identity.openstack.krateo.io keycloak-mapping; then
      _csso_mapping_form "$1" || return 1
      echo "[account-id] the mapping exists and keeps its form: $CSSO_ACCOUNT_ID"
      if [ -n "$3" ] && [ "$3" != "$CSSO_ACCOUNT_ID" ]; then echo "[account-id] keystone.accountId is '$3': not used, the existing mapping is not changed"; fi
      return 0
    elif [ "$CSSO_THERE" != no ]; then return 1; fi
  elif [ "$CSSO_THERE" != no ]; then return 1; fi

  _csso_marks=""
  if _csso_there "" crd openstacks.composition.krateo.io; then
    # one line per object: name=mark. Repeated for a short time while the API server does not know a type it has just been given (lib-kube.sh).
    if ! csso_first_apply kubectl -n "$1" get openstacks.composition.krateo.io -o jsonpath='{range .items[*]}{.metadata.name}{"="}{.metadata.annotations.child-sso-federation\.krateo\.io/account-id}{"\n"}{end}'; then
      echo "[account-id] cannot list the Openstack objects: $CSSO_OUT" >&2; return 1
    fi
    _csso_marks=$CSSO_OUT
  elif [ "$CSSO_THERE" != no ]; then return 1; fi
  if [ -z "$_csso_marks" ]; then
    CSSO_ACCOUNT_ID=subject; echo "[account-id] no mapping and no Openstack object: a new installation, the account id comes from the subject"; return 0
  fi

  if ! _csso_state=$(kubectl -n "$1" get configmap csso-account-id -o jsonpath='{.data.accountId}'); then
    echo "[account-id] cannot read the ConfigMap csso-account-id" >&2; return 1
  fi
  case "$_csso_state" in
    subject|username) CSSO_ACCOUNT_ID=$_csso_state; echo "[account-id] as recorded in the ConfigMap csso-account-id: $CSSO_ACCOUNT_ID"; return 0 ;;
    "") ;;
    *) echo "[account-id] the ConfigMap csso-account-id holds an unknown value: $_csso_state" >&2; return 1 ;;
  esac
  if [ -z "$(printf '%s\n' "$_csso_marks" | sed '/=subject$/d')" ]; then
    CSSO_ACCOUNT_ID=subject; echo "[account-id] the Openstack object was created with the account id from the subject"; return 0
  fi
  case "$3" in
    subject|username) CSSO_ACCOUNT_ID=$3; echo "[account-id] as stated in keystone.accountId: $CSSO_ACCOUNT_ID"; return 0 ;;
  esac
  echo "[account-id] an Openstack object exists but no mapping, and nothing says how its accounts are identified. Nothing was changed. Set keystone.accountId to 'username' if people have signed in with an earlier version of this chart, or to 'subject' if nobody has signed in yet" >&2
  return 1
}

# _csso_there NAMESPACE KIND NAME: 0 when it exists. Otherwise 1 and CSSO_THERE is `no` (NotFound) or `unknown` (any other answer, printed).
_csso_there() {
  CSSO_THERE=yes
  if csso_first_apply kubectl ${1:+-n "$1"} get "$2" "$3" -o name; then return 0; fi
  case "$CSSO_OUT" in
    *"(NotFound)"*) CSSO_THERE=no ;;
    *) CSSO_THERE=unknown; echo "[account-id] cannot tell whether $2 $3 exists: $CSSO_OUT" >&2 ;;
  esac
  return 1
}

# _csso_mapping_form NAMESPACE: every rule without a user id is `username`, every rule with the id from OIDC-sub is `subject`; anything else is refused.
_csso_mapping_form() {
  if ! _csso_rules=$(kubectl -n "$1" get identitymappings.identity.openstack.krateo.io keycloak-mapping -o jsonpath='{range .spec.mapping.rules[*]}{"rule|"}{.local[*].user.id}{"|"}{.remote[*].type}{"\n"}{end}'); then
    echo "[account-id] cannot read the mapping keycloak-mapping" >&2; return 1
  fi
  _csso_forms=$(printf '%s\n' "$_csso_rules" | while IFS= read -r _csso_r; do
    case "$_csso_r" in
      ("") ;;
      ("rule||"*) echo username ;;
      ("rule|{2}|OIDC-preferred_username OIDC-email OIDC-sub"|"rule|{2}|OIDC-preferred_username OIDC-email OIDC-sub "*) echo subject ;;
      (*) echo other ;;
    esac
  done | sort -u)
  case "$_csso_forms" in
    subject|username) CSSO_ACCOUNT_ID=$_csso_forms ;;
    *) echo "[account-id] the mapping keycloak-mapping has a form this chart does not know. Nothing was changed: $_csso_rules" >&2; return 1 ;;
  esac
}

# csso_account_id_record NAMESPACE: writes the decision into the ConfigMap csso-account-id.
csso_account_id_record() {
  case "$CSSO_ACCOUNT_ID" in
    subject) _csso_msg="Accounts are identified by the subject (sub) of the identity provider." ;;
    username) _csso_msg="Accounts are identified by the user name, as when this installation was created. Updates keep it so. A change gives every person a new account (README, Account id)." ;;
    *) return 1 ;;
  esac
  kubectl -n "$1" patch configmap csso-account-id --type merge -p "{\"data\":{\"accountId\":\"$CSSO_ACCOUNT_ID\",\"message\":\"$_csso_msg\"}}"
}
