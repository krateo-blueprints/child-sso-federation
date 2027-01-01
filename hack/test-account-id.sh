#!/usr/bin/env bash
# files/account-id.sh against a fake kubectl: every answer the preflight Job can get from the cluster. Runs the file under /bin/sh (the Job's shell).
# Usage: hack/test-account-id.sh      Run from the repository root.
set -uo pipefail
D=helm/child-sso-federation/files
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/kubectl" <<'K'
#!/bin/sh
# F_MAPCRD, F_MAP, F_OSCRD, F_LIST, F_STATE: `no` (NotFound), `err` (Forbidden) or empty (there). RULES, MARKS, STATE: the jsonpath answers.
answer() { case "$1" in no) echo "Error from server (NotFound): x not found" >&2; exit 1;; err) echo "Error from server (Forbidden): x is forbidden" >&2; exit 1;; esac; }
case "$*" in
  *"annotate --local"*) echo marked ;;
  *"get openstacks openstack -o name"*) answer "${F_OS:-}"; echo ok ;;
  *patch*) printf '%s\n' "$*" >> "$PATCHES"; exit 0 ;;
  *"crd identitymappings"*) answer "${F_MAPCRD:-}"; echo ok ;;
  *"crd openstacks"*) answer "${F_OSCRD:-}"; echo ok ;;
  *keycloak-mapping*"-o name"*) answer "${F_MAP:-}"; echo ok ;;
  *keycloak-mapping*jsonpath*) answer "${F_RULES:-}"; printf '%s' "${RULES:-}" ;;
  *openstacks*jsonpath*) answer "${F_LIST:-}"; printf '%s' "${MARKS:-}" ;;
  *"configmap csso-account-id"*) answer "${F_STATE:-}"; printf '%s' "${STATE:-}" ;;
  *) echo "unexpected call: $*" >&2; exit 9 ;;
esac
K
chmod +x "$T/kubectl"
fails=0
c() { # c <subject|username|refused> <switch> <stated> <what> [VAR=value...]
  local want=$1 sw=$2 st=$3 what=$4 got; shift 4
  got=$(env "$@" PATCHES="$T/patches" CSSO_RETRY_SECONDS=0 PATH="$T:$PATH" /bin/sh -euc ". $D/lib-kube.sh; . $D/account-id.sh; csso_account_id ns '$sw' '$st' >&2 || { echo refused; exit 0; }; echo \"\$CSSO_ACCOUNT_ID\"" 2>"$T/err")
  if [ "$got" = "$want" ] && ! grep -q "unexpected call" "$T/err"; then echo "PASS  $what"; else echo "FAIL  $what (got '$got', expected '$want')"; sed 's/^/      /' "$T/err"; fails=$((fails+1)); fi
}
SUB='rule|{2}|OIDC-preferred_username OIDC-email OIDC-sub OIDC-groups'; NAME='rule||OIDC-preferred_username OIDC-email OIDC-groups'; OLD='rule||OIDC-preferred_username OIDC-email'
NL=$'\n'
c subject  false "" "nothing there yet: no kinds"                    F_MAPCRD=no F_OSCRD=no
c subject  false "" "the kinds are there, no mapping, no Openstack"  F_MAP=no MARKS=
c username false "" "a mapping by user name stays"                   "RULES=$NAME"
c username false "" "a mapping by user name with two rules stays"    "RULES=$NAME$NL$NAME OIDC-groups"
c username false "" "a mapping of an early version stays"            "RULES=$OLD"
c subject  false "" "a mapping by subject stays"                     "RULES=$SUB$NL$SUB OIDC-groups"
c username false subject "keystone.accountId does not change a mapping by user name" "RULES=$NAME"
c subject  false username "keystone.accountId does not change a mapping by subject"  "RULES=$SUB"
c username false "" "a mapping by user name wins over a recorded subject" "RULES=$NAME" STATE=subject
c subject  true  "" "the back-channel switch: subject"               "RULES=$NAME"
c refused  false "" "two rules of different forms"                   "RULES=$NAME$NL$SUB"
c refused  false "" "an id from another claim"                       'RULES=rule|{0}|OIDC-preferred_username OIDC-email OIDC-sub'
c refused  false "" "the third claim is not the subject"             'RULES=rule|{2}|OIDC-preferred_username OIDC-email OIDC-groups'
c refused  false "" "a mapping without rules"                        RULES=
c refused  false subject "the mapping kind cannot be read"           F_MAPCRD=err
c refused  false subject "the mapping cannot be read"                F_MAP=err
c refused  false subject "the mapping's rules cannot be read"        F_RULES=err
c refused  false subject "the Openstack kind cannot be read"         F_MAP=no F_OSCRD=err
c refused  false subject "the Openstack objects cannot be listed"    F_MAP=no F_LIST=err
c refused  false subject "the recorded state cannot be read"         F_MAP=no MARKS=openstack= F_STATE=err
c refused  false subject "the recorded state is unknown"             F_MAP=no MARKS=openstack= STATE=x
c username false "" "no mapping, recorded user name"                 F_MAP=no MARKS=openstack= STATE=username
c username false "" "no mapping, recorded user name, a marked object" F_MAP=no MARKS=openstack=subject STATE=username
c subject  false "" "no mapping, recorded subject, an unmarked object (ordered by the tenant)" F_MAP=no MARKS=openstack= STATE=subject
c subject  false "" "no mapping, a marked object"                    F_MAP=no MARKS=openstack=subject
c refused  false "" "no mapping, an unmarked object"                 F_MAP=no MARKS=openstack=
c refused  false "" "no mapping, one marked and one unmarked object" F_MAP=no "MARKS=a=subject${NL}b="
c username false username "no mapping, an unmarked object, stated user name" F_MAP=no MARKS=openstack=
c subject  false subject  "no mapping, an unmarked object, stated subject"   F_MAP=no MARKS=openstack=
# the record is valid JSON and carries the decision; an empty decision is not recorded
for v in subject username; do
  : > "$T/patches"; PATCHES="$T/patches" PATH="$T:$PATH" /bin/sh -euc ". $D/account-id.sh; CSSO_ACCOUNT_ID=$v; csso_account_id_record ns"
  if sed 's/^.* -p //' "$T/patches" | python3 -c "import json,sys; d=json.load(sys.stdin)['data']; assert d['accountId']=='$v' and d['message']"; then echo "PASS  the record says $v"; else echo "FAIL  the record for $v"; fails=$((fails+1)); fi
done
: > "$T/patches"
got=$(PATCHES="$T/patches" PATH="$T:$PATH" /bin/sh -euc ". $D/account-id.sh; CSSO_ACCOUNT_ID=; if csso_account_id_record ns; then echo recorded; else echo not-recorded; fi" 2>&1)
if [ "$got" = not-recorded ] && [ ! -s "$T/patches" ]; then echo "PASS  an empty decision is not recorded"; else echo "FAIL  an empty decision: $got"; fails=$((fails+1)); fi
# files/account-id-mark.sh: which manifest the order Job creates
m() { # m <marked|plain|refused> <what> [VAR=value...]
  local want=$1 what=$2 got; shift 2
  got=$(env "$@" CSSO_RETRY_SECONDS=0 CSSO_POLL_SECONDS=1 PATH="$T:$PATH" /bin/sh -euc ". $D/lib-kube.sh; . $D/account-id-mark.sh; csso_account_id_mark ns openstacks FILE 1 >&2 || { echo refused; exit 0; }; if [ \"\$CSSO_OS_FILE\" = FILE ]; then echo plain; else cat \"\$CSSO_OS_FILE\"; rm -f \"\$CSSO_OS_FILE\"; fi" 2>"$T/err")
  if [ "$got" = "$want" ] && ! grep -q "unexpected call" "$T/err"; then echo "PASS  mark: $what"; else echo "FAIL  mark: $what (got '$got', expected '$want')"; sed 's/^/      /' "$T/err"; fails=$((fails+1)); fi
}
m marked  "recorded subject"                         F_OS=no STATE=subject
m plain   "recorded user name: no mark"              F_OS=no STATE=username
m plain   "the object exists: nothing else is asked" F_STATE=err
m refused "nothing recorded in time"                 F_OS=no STATE=
m refused "an unknown record"                        F_OS=no STATE=x
m refused "the record cannot be read"                F_OS=no F_STATE=err
m refused "no ConfigMap"                             F_OS=no F_STATE=no
m refused "the object cannot be read"                F_OS=err STATE=subject
# the object was deleted and made again while accounts are identified by the user name; later the mapping and the record are lost
c refused  false "" "made again under the user name, everything else lost: not guessed" F_MAP=no MARKS=openstack=
echo "== account id: $fails failing"
[ "$fails" = 0 ]
