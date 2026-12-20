#!/usr/bin/env bash
# Case post-duplicate: does the real Keystone (29.1.0, the vendor) refuse a duplicate create on each POST endpoint the chart
# uses? For each kind the same create body is POSTed twice about 1 s apart; only the two HTTP status codes are kept, then
# the number of objects with that name is read back (a GET list filtered by name). No response body is ever printed or
# stored: every create is `curl -o /dev/null -w '%{http_code}'`. For application credentials a create response holds the
# secret, and the list that follows prints names and ids only. Everything created is deleted at the end (codes printed).
# This is vendor behaviour and does not involve any controller, so no cluster is used. Usage: postdup.sh
cd "$(dirname "$0")/../../.."
. hack/ci/federation-proof/lib.sh
FAILED=0
ks_install
P1="proof-pw-one-$RANDOM$RANDOM"
ks_init "$P1"; ks_start
TOK=$(ks_token "$P1")
H=(-H "X-Auth-Token: $TOK" -H 'Content-Type: application/json')
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 20 "${H[@]}" "$@"; }   # body discarded
list() { curl -fsS --max-time 20 "${H[@]}" "$KS_LOCAL/$1"; }                       # lists carry no secrets; callers print names/ids only
N="proof-dup-$RANDOM$RANDOM"
CREATED=()   # "<kind> <delete path>"
UID_=$(list "users?name=admin&domain_id=default" | jq -r '.users[0].id')

dup() { # (SCOPE is set by the caller) <kind> <create path> <body> <list path (name-filtered)> <jq count expr> <jq names/ids expr>
  local kind=$1 c1 c2 n
  c1=$(code -X POST "$KS_LOCAL/$2" -d "$3"); sleep 1; c2=$(code -X POST "$KS_LOCAL/$2" -d "$3")
  n=$(list "$4" | jq "$5")
  echo "POST-DUP $kind first=$c1 second=$c2 objects-after=$n scope=$SCOPE"
  list "$4" | jq -r "$6" | sed "s/^/POST-DUP-OBJECT $kind /"
  if [ "$c2" = 409 ] && [ "$n" = 1 ]; then echo "POST-DUP-LABEL $kind REFUSED-DUPLICATE"
  elif [ "$n" = 2 ] || [ "${n:-0}" -gt 1 ]; then echo "POST-DUP-LABEL $kind ACCEPTED-DUPLICATE"
  else echo "POST-DUP-LABEL $kind OTHER (second=$c2 objects-after=$n)"; fi
}
ids() { list "$1" | jq -r "$2"; }

# application credential FIRST (the create response holds the secret: never read)
SCOPE="per-user (user id $UID_ = admin): the endpoint is per-user, so this is the limit of what the count proves"; dup application-credential "users/$UID_/application_credentials" '{"application_credential":{"name":"'"$N-ac"'"}}' \
  "users/$UID_/application_credentials?name=$N-ac" '.application_credentials|length' '.application_credentials[]|"name=\(.name) id=\(.id)"'
for i in $(ids "users/$UID_/application_credentials?name=$N-ac" '.application_credentials[].id'); do CREATED+=("application-credential users/$UID_/application_credentials/$i"); done
SCOPE="all domains (name filter only)"; dup domain domains '{"domain":{"name":"'"$N-dom"'"}}' "domains?name=$N-dom" '.domains|length' '.domains[]|"name=\(.name) id=\(.id)"'
for i in $(ids "domains?name=$N-dom" '.domains[].id'); do CREATED+=("domain domains/$i"); done
SCOPE="name-only, all domains (no domain_id)"; dup group groups '{"group":{"name":"'"$N-grp"'","domain_id":"default"}}' "groups?name=$N-grp" '.groups|length' '.groups[]|"name=\(.name) id=\(.id)"'
for i in $(ids "groups?name=$N-grp" '.groups[].id'); do CREATED+=("group groups/$i"); done
SCOPE="name-only, all domains (no domain_id)"; dup project projects '{"project":{"name":"'"$N-prj"'","domain_id":"default"}}' "projects?name=$N-prj" '.projects|length' '.projects[]|"name=\(.name) id=\(.id)"'
for i in $(ids "projects?name=$N-prj" '.projects[].id'); do CREATED+=("project projects/$i"); done
SCOPE="unfiltered list, name matched client-side"; dup role roles '{"role":{"name":"'"$N-role"'"}}' "roles" '[.roles[]|select(.name=="'"$N-role"'")]|length' '.roles[]|select(.name=="'"$N-role"'")|"name=\(.name) id=\(.id)"'
for i in $(ids "roles" '.roles[]|select(.name=="'"$N-role"'")|.id'); do CREATED+=("role roles/$i"); done
SCOPE="name-only, all domains (no domain_id)"; dup user users '{"user":{"name":"'"$N-usr"'","domain_id":"default"}}' "users?name=$N-usr" '.users|length' '.users[]|"name=\(.name) id=\(.id)"'
for i in $(ids "users?name=$N-usr" '.users[].id'); do CREATED+=("user users/$i"); done

NEVERCHECK=1
# planted control: a name that was never created must count 0
echo "POST-DUP-CONTROL never-created-name objects-after=$(list "groups?name=$N-never-created" | jq '.groups|length')"
CN=$(list "groups?name=$N-never-created" | jq '.groups|length'); [ "$CN" = 0 ] || fail "control: the never-created name counted $CN"

# cleanup: delete everything created (a domain must be disabled first)
for e in "${CREATED[@]}"; do
  set -- $e
  if [ "$1" = domain ]; then echo "POST-DUP-CLEANUP domain-disable $(code -X PATCH "$KS_LOCAL/$2" -d '{"domain":{"enabled":false}}')"; fi
  echo "POST-DUP-CLEANUP $1 delete=$(code -X DELETE "$KS_LOCAL/$2")"
done
echo "POST-DUP-CLEANUP-CHECK remaining objects named $N-*: dom=$(list "domains?name=$N-dom" | jq '.domains|length') grp=$(list "groups?name=$N-grp" | jq '.groups|length') prj=$(list "projects?name=$N-prj" | jq '.projects|length') role=$(list "roles" | jq '[.roles[]|select(.name=="'"$N-role"'")]|length') usr=$(list "users?name=$N-usr" | jq '.users|length') ac=$(list "users/$UID_/application_credentials?name=$N-ac" | jq '.application_credentials|length')"
[ "$FAILED" = 0 ] || { echo "PROOF-RESULT post-duplicate: FAILED"; exit 1; }
echo "PROOF-RESULT post-duplicate: measured"
