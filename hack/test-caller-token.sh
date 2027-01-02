#!/usr/bin/env bash
# files/caller-token.sh against a fake kubectl: every answer the Jobs can get from the cluster, and planted faults in copies of the file.
# Runs under /bin/sh (the Job's shell). Usage: hack/test-caller-token.sh      Run from the repository root.
set -uo pipefail
F=helm/child-sso-federation/files/caller-token.sh
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/kubectl" <<'K'
#!/bin/sh
# FAKE_ERR: error text of the read (empty: it exists); FAKE_TOKEN: its token. An apply leaves its manifest in $FAKE_DIR/applied.
echo "$*" >> "$FAKE_DIR/args"
case "$*" in
  *" get secret "*) [ -z "${FAKE_ERR:-}" ] || { echo "$FAKE_ERR" >&2; exit 1; }; printf '%s' "${FAKE_TOKEN:-}" | base64 | tr -d '\n' ;;
  *"apply "*|*"create "*) cat > "$FAKE_DIR/applied"; [ -z "${FAKE_APPLY:-}" ] || { echo "$FAKE_APPLY" >&2; exit 1; } ;;
  *) exit 9 ;;
esac
K
chmod +x "$T/kubectl"
NF='Error from server (NotFound): secrets "s" not found'
run() { # run <file> [VAR=value ...]: leaves rc, out, applied, token
  local file="$1"; shift; rm -f "$T/applied" "$T/args"
  out=$(env PATH="$T:$PATH" FAKE_DIR="$T" "$@" /bin/sh -euc ". $file; csso_caller_token ns s" 2>&1); rc=$?
  token=$(sed -n 's/^stringData: {token: "\(.*\)"}$/\1/p' "$T/applied" 2>/dev/null)
}
problems() { # problems <file>: one line per rule that does not hold
  local f="$1" first
  run "$f" FAKE_ERR="$NF"; first="$token"
  [ "$rc" = 0 ] && printf '%s' "$token" | grep -qE '^[0-9a-f]{64}$' || echo "no Secret: a random token of 64 characters is made"
  case "$out" in *"${token:-none}"*) echo "the token is not printed" ;; esac
  grep -qF -- "${token:-none}" "$T/args" && echo "the token is in no argument"
  run "$f" FAKE_ERR="$NF"; [ -n "$token" ] && [ "$token" != "$first" ] || echo "two Secrets get two tokens"
  run "$f" FAKE_TOKEN=proxy-injects-real-token; [ "$rc" = 0 ] && [ "${#token}" = 64 ] || echo "an update writes a new value"
  run "$f" FAKE_TOKEN=; [ "$rc" = 0 ] && [ "${#token}" = 64 ] || echo "an empty Secret gets a token"
  run "$f" FAKE_TOKEN="$first"; [ "$rc" = 0 ] && [ ! -e "$T/applied" ] || echo "a token that is there stays"
  case "$out" in *"$first"*) echo "a kept token is not printed" ;; esac
  run "$f" FAKE_ERR='Error from server (Forbidden): secrets "s" is forbidden'; [ "$rc" != 0 ] && [ ! -e "$T/applied" ] || echo "an unreadable Secret is not taken as absent"
  run "$f" FAKE_ERR='Unable to connect to the server: timeout'; [ "$rc" != 0 ] && [ ! -e "$T/applied" ] || echo "no answer is not taken as absent"
  run "$f" FAKE_ERR="$NF" FAKE_APPLY=no; [ "$rc" != 0 ] || echo "a refused write fails the Job"
  run "$f" FAKE_ERR="$NF"; grep -q " create " "$T/args" || grep -q "^create " "$T/args" || echo "a new Secret is created, never applied over another"
  run "$f" FAKE_ERR="$NF" FAKE_APPLY='Error from server (AlreadyExists): secrets "s" already exists'; [ "$rc" = 0 ] || echo "a Secret made in the same moment is kept"
}
fails=0
found=$(problems "$F"); if [ -z "$found" ]; then echo "PASS  every answer of the cluster"; else echo "$found" | sed 's/^/FAIL  /'; fails=1; fi
plant() { # plant <what> <sed> <the rule that must be named>
  sed "$2" "$F" > "$T/bad.sh"
  if cmp -s "$F" "$T/bad.sh"; then echo "FAIL  planted: $1 (the fault has no place)"; fails=1
  elif found=$(problems "$T/bad.sh"); printf '%s\n' "$found" | grep -F -- "$3" >/dev/null; then echo "PASS  planted: $1"
  else echo "FAIL  planted: $1 (not found)"; fails=1; fi
}
plant "an update writes no new value" 's/""|proxy-injects-real-token)/"")/' "an update writes a new value"
plant "every token is replaced" 's/""|proxy-injects-real-token)/*)/' "a token that is there stays"
plant "any error counts as absent" 's/^  elif grep -q NotFound .*; then/  elif true; then/' "an unreadable Secret is not taken as absent"
plant "a new Secret is applied over another" 's/|| _csso_how=create/|| :/' "a new Secret is created, never applied over another"
plant "the token is not random" 's/^  _csso_new=.*/  _csso_new=$(printf "%064d" 7)/' "two Secrets get two tokens"
plant "the token is printed" 's/^  unset _csso_old _csso_new/  echo "$_csso_new"/' "the token is not printed"
exit $fails
