#!/usr/bin/env bash
# hack/gh-fetch.sh with a stand-in `gh`: a 503 is retried and then succeeds, a 404 ends at once without a second try, a 503 that never
# stops ends red after the bounded number of tries, a broken archive is refused and nothing is unpacked.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/src/org-repo-abc/blueprints/x"; echo '{"ok":true}' > "$W/src/org-repo-abc/blueprints/x/values.schema.json"
tar czf "$W/good.tgz" -C "$W/src" . ; echo "not an archive" > "$W/bad.tgz"
cat > "$W/bin/gh" <<'G'
#!/usr/bin/env bash
# MODE: ok | flaky (503 twice, then ok) | always503 | notfound | badarchive ; counts calls in $W/calls
echo x >> "$W/calls"; n=$(wc -l < "$W/calls")
case "$MODE" in
  flaky)      if [ "$n" -le 2 ]; then echo "gh: Service Unavailable (HTTP 503)" >&2; exit 1; fi ;;
  always503)  echo "gh: Service Unavailable (HTTP 503)" >&2; exit 1 ;;
  notfound)   echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
esac
case "$*" in
  *tarball*) if [ "$MODE" = badarchive ]; then cat "$W/bad.tgz"; else cat "$W/good.tgz"; fi ;;
  *) cat "$W/src/org-repo-abc/blueprints/x/values.schema.json" ;;
esac
G
chmod +x "$W/bin/gh"
export PATH="$W/bin:$PATH" W GH_FETCH_PAUSE=0
fail=0
check() { # name expected-rc expected-calls mode args...
  local name="$1" erc="$2" ecalls="$3" mode="$4"; shift 4
  : > "$W/calls"; MODE="$mode" bash "$here/gh-fetch.sh" "$@" >"$W/out" 2>&1; local rc=$? calls; calls=$(wc -l < "$W/calls" | tr -d ' ')
  if [ "$rc" = "$erc" ] && [ "$calls" = "$ecalls" ]; then echo "ok   $name (rc $rc, $calls call(s))"; else echo "FAIL $name: rc $rc (want $erc), $calls call(s) (want $ecalls)"; cat "$W/out"; fail=1; fi
}
check "file, first try"                0 1 ok         file o/r 1.0.0 blueprints/x/values.schema.json "$W/o1/s.json"
check "file, 503 twice then ok"        0 3 flaky      file o/r 1.0.0 blueprints/x/values.schema.json "$W/o2/s.json"
[ -s "$W/o2/s.json" ] || { echo "FAIL the file after retries is empty"; fail=1; }
check "file, wrong tag (404) at once"  1 1 notfound   file o/r 0.0.404 blueprints/x/values.schema.json "$W/o3/s.json"
[ ! -e "$W/o3/s.json" ] || { echo "FAIL a file was written for a 404"; fail=1; }
GH_FETCH_TRIES=4 check "file, 503 for good: 4 tries, then red" 1 4 always503 file o/r 1.0.0 p "$W/o4/s.json"
check "tarball, 503 twice then ok"     0 3 flaky      tarball o/r 1.0.0 "$W/t1"
[ -f "$W"/t1/org-repo-abc/blueprints/x/values.schema.json ] || { echo "FAIL the archive was not unpacked"; fail=1; }
check "tarball, wrong tag (404) at once" 1 1 notfound tarball o/r 0.0.404 "$W/t2"
check "tarball, broken archive refused" 1 1 badarchive tarball o/r 1.0.0 "$W/t3"
[ -z "$(ls -A "$W/t3" 2>/dev/null)" ] || { echo "FAIL a broken archive left files behind"; fail=1; }
exit $fail
