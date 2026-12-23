#!/bin/sh
# Behaviour test of helm/child-sso-federation/files/realm-gate.sh against a fake kubectl (no cluster). Cases: the definition missing, the
# instance missing, the instance coming after 2 s, the token coming late, the token never coming, an unreadable API. Run on a machine, not a laptop.
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
GATE="$HERE/helm/child-sso-federation/files/realm-gate.sh"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
cat > "$W/kubectl" <<'F'
#!/bin/sh
# fake: existence of an object = a file of that name in $FAKE
args="$*"
case "$args" in
  *"create -f -"*) cat >> "$FAKE/events"; exit 0 ;;
  *"get crd "*) [ -e "$FAKE/crd" ] && { echo "customresourcedefinition/x"; exit 0; }; echo 'Error from server (NotFound): customresourcedefinitions "x" not found' >&2; exit 1 ;;
  *"get compositiondefinition "*) [ -e "$FAKE/def" ] && { echo "compositiondefinition/x"; exit 0; }; echo 'Error from server (NotFound): compositiondefinitions.core.krateo.io "x" not found' >&2; exit 1 ;;
  *"get keycloakconfigkogs.composition.krateo.io "*) [ -e "$FAKE/inst" ] && { echo "keycloakconfigkog/x"; exit 0; }; [ -e "$FAKE/unreadable" ] && { echo 'Error from server (Forbidden): forbidden' >&2; exit 1; }; echo 'Error from server (NotFound): not found' >&2; exit 1 ;;
  *"get secret keycloak-admin-token"*) [ -e "$FAKE/token" ] && { printf 'dG9rZW4='; exit 0; }; exit 1 ;;
esac
echo "fake kubectl: unexpected $args" >&2; exit 2
F
chmod +x "$W/kubectl"
fail=0
run() { # name expected-exit expected-text GRACE TIMEOUT setup-cmd
  name="$1"; want="$2"; text="$3"; g="$4"; t="$5"; setup="$6"
  FAKE="$W/f"; rm -rf "$FAKE"; mkdir -p "$FAKE"; export FAKE
  eval "$setup"
  start=$(date +%s)
  out=$(KUBECTL="$W/kubectl" NS=ns GRACE="$g" TIMEOUT="$t" INTERVAL=1 POD_NAME=pod-1 TERM_FILE="$FAKE/term" sh "$GATE" 2>&1); code=$?
  took=$(( $(date +%s) - start ))
  term=$(cat "$FAKE/term" 2>/dev/null || true)
  ok=1
  [ "$code" = "$want" ] || ok=0
  [ -z "$text" ] || { case "$term$out" in *"$text"*) ;; *) ok=0 ;; esac; }
  if [ "$want" = 1 ]; then
    [ -n "$term" ] || ok=0
    grep -q "RealmApplyBlocked" "$FAKE/events" 2>/dev/null || ok=0
  fi
  if [ "$ok" = 1 ]; then echo "PASS $name (exit $code, ${took}s)"; else echo "FAIL $name: exit $code want $want, text '$text'"; echo "$out" | tail -4; echo "term=$term"; fail=1; fi
  [ -z "${EXTRA_CHECK:-}" ] || true
}
bg() { ( sleep "$1"; touch "$FAKE/$2" ) & }
# definition missing for the grace period: stops, names it, well before the whole timeout
run definition-missing 1 "CompositionDefinition keycloak-config-kog is missing" 3 60 'touch $FAKE/crd $FAKE/inst'
[ "$took" -lt 15 ] || { echo "FAIL definition-missing took ${took}s"; fail=1; }
run instance-missing 1 "KeycloakConfigKog keycloak-config-kog is missing" 3 60 'touch $FAKE/crd $FAKE/def'
# the instance comes after 2 s (grace 5): no failure, then the token appears
run instance-late 0 "ready" 5 30 'touch $FAKE/crd $FAKE/def; bg 2 inst; bg 3 token'
# the token comes late, definition and instance there
run token-late 0 "ready" 5 30 'touch $FAKE/crd $FAKE/def $FAKE/inst; bg 4 token'
# the token never comes: fails at the timeout and names the secret
run token-never 1 "keycloak-admin-token in namespace ns has no token" 5 6 'touch $FAKE/crd $FAKE/def $FAKE/inst'
# the CRD never comes
run crd-never 1 "CRD keycloakclients.keycloak.ogen.krateo.io is missing" 5 4 'touch $FAKE/def $FAKE/inst $FAKE/token'
# an unreadable instance read never blames the instance
run unreadable-not-blamed 1 "has no token" 2 5 'touch $FAKE/crd $FAKE/def $FAKE/unreadable'
# the definition comes back inside the grace period: the clock restarts
run definition-flaps 0 "ready" 4 30 'touch $FAKE/crd $FAKE/inst; bg 2 def; bg 5 token'
[ "$fail" = 0 ] && echo "all realm-gate cases pass" || { echo "realm-gate cases FAILED"; exit 1; }
