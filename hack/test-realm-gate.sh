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
  *"get jobs "*)
    [ -e "$FAKE/prounreadable" ] && { echo 'Error from server (Forbidden): jobs.batch is forbidden' >&2; exit 1; }
    if [ -e "$FAKE/pre" ]; then st=$(cat "$FAKE/pre"); case "$st" in
      complete) c='{"type":"Complete","status":"True"}' ;; failed) c='{"type":"Failed","status":"True"}' ;; *) c='' ;; esac
      echo "{\"items\":[{\"metadata\":{\"name\":\"csso-preflight-abc12345\",\"creationTimestamp\":\"2026-12-24T00:00:00Z\"},\"status\":{\"conditions\":[$c]}}]}"
    else echo '{"items":[]}'; fi; exit 0 ;;
  *"get crd "*) [ -e "$FAKE/crdunreadable" ] && { echo 'Error from server (Forbidden): forbidden' >&2; exit 1; }; [ -e "$FAKE/crd" ] && { echo "customresourcedefinition/x"; exit 0; }; echo 'Error from server (NotFound): customresourcedefinitions "x" not found' >&2; exit 1 ;;
  *"get compositiondefinitions.core.krateo.io "*) [ -e "$FAKE/defunreadable" ] && { echo 'Error from server (Forbidden): forbidden' >&2; exit 1; }; [ -e "$FAKE/def" ] && { echo "compositiondefinition/x"; exit 0; }; echo 'Error from server (NotFound): compositiondefinitions.core.krateo.io "x" not found' >&2; exit 1 ;;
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
  out=$(KUBECTL="$W/kubectl" NS=ns GRACE="$g" TIMEOUT="$t" INTERVAL=1 PREFLIGHT_SELECTOR=step=preflight POD_NAME=pod-1 TERM_FILE="$FAKE/term" sh "$GATE" 2>&1); code=$?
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
# the instance is missing and the preflight Job COMPLETED: the grace period starts then, and runs out
run preflight-complete-instance-missing 1 "still missing in namespace ns 3s after the preflight Job csso-preflight-abc12345 completed" 3 60 'touch $FAKE/crd $FAKE/def; echo complete > $FAKE/pre'
[ "$took" -lt 15 ] || { echo "FAIL preflight-complete took ${took}s"; fail=1; }
# the preflight Job FAILED: immediate stop naming the Job
run preflight-failed 1 "preflight Job csso-preflight-abc12345 failed" 30 60 'touch $FAKE/crd $FAKE/def; echo failed > $FAKE/pre'
[ "$took" -lt 5 ] || { echo "FAIL preflight-failed took ${took}s, not immediate"; fail=1; }
# the preflight Job is still active for longer than GRACE and the instance then arrives: ready, no failure
run preflight-active-long 0 "ready" 3 40 'touch $FAKE/crd $FAKE/def; echo active > $FAKE/pre; bg 6 inst; bg 7 token'
# the Job is not there yet (absent): waits, says so at the time limit
run preflight-absent 1 "still missing after 6s and the preflight Job is absent" 3 6 'touch $FAKE/crd $FAKE/def'
# the Job cannot be read: nobody is blamed
run preflight-unreadable 1 "preflight Job is unreadable" 3 6 'touch $FAKE/crd $FAKE/def; touch $FAKE/prounreadable'
# the definition cannot be read: nobody is blamed, the gate ends at the time limit
run definition-unreadable 1 "has no token" 2 5 'touch $FAKE/crd $FAKE/inst $FAKE/defunreadable'
# the CRD cannot be read: named as unreadable at the time limit, not as missing
run crd-unreadable 1 "is unreadable after 4s" 5 4 'touch $FAKE/def $FAKE/inst $FAKE/token $FAKE/crdunreadable'
# the instance is there, the token comes late
run token-late 0 "ready" 5 30 'touch $FAKE/crd $FAKE/def $FAKE/inst; bg 4 token'
# the token never comes: fails at the timeout and names the secret
run token-never 1 "keycloak-admin-token in namespace ns has no token" 5 6 'touch $FAKE/crd $FAKE/def $FAKE/inst'
# the CRD never comes
run crd-never 1 "CRD keycloakclients.keycloak.ogen.krateo.io is missing" 5 4 'touch $FAKE/def $FAKE/inst $FAKE/token'
# an unreadable instance read never blames the instance
run instance-unreadable 1 "has no token" 2 5 'touch $FAKE/crd $FAKE/def $FAKE/unreadable'
# the definition comes back inside the grace period: the clock restarts
run definition-flaps 0 "ready" 4 30 'touch $FAKE/crd $FAKE/inst; bg 2 def; bg 5 token'
[ "$fail" = 0 ] && echo "all realm-gate cases pass" || { echo "realm-gate cases FAILED"; exit 1; }
