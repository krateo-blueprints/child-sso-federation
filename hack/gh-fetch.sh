#!/usr/bin/env bash
# Downloads from a public GitHub repository through the API with the job's own token (contents: read), not through the anonymous
# raw/codeload addresses, which answered 503 from the runners. Each download is tried up to 5 times, 10 s apart, but an answer
# that cannot change (404, 401, 403, 422: a wrong tag, path or token) ends it at once. Output goes to a file first, then it is
# unpacked, so a repeated download never leaves half an archive.
#   gh-fetch.sh file    <owner/repo> <ref> <path in repo> <output file>
#   gh-fetch.sh tarball <owner/repo> <ref> <directory to unpack into>
# GH_TOKEN must be set (the workflow passes ${{ github.token }}). GH_FETCH_TRIES / GH_FETCH_PAUSE override 5 / 10 (tests).
set -uo pipefail
mode="${1:-}"; repo="${2:-}"; ref="${3:-}"
tries="${GH_FETCH_TRIES:-5}"; pause="${GH_FETCH_PAUSE:-10}"
usage() { echo "usage: gh-fetch.sh file <repo> <ref> <path> <out> | tarball <repo> <ref> <dir>" >&2; exit 2; }
[ -n "$repo" ] && [ -n "$ref" ] || usage
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
case "$mode" in
  file)    [ $# -eq 5 ] || usage; path="$4"; out="$5"
           endpoint="repos/${repo}/contents/${path}?ref=${ref}"; accept="application/vnd.github.raw" ;;
  tarball) [ $# -eq 4 ] || usage; dest="$4"
           endpoint="repos/${repo}/tarball/${ref}"; accept="application/vnd.github+json" ;;
  *) usage ;;
esac
n=0
while :; do
  n=$((n+1))
  if gh api "$endpoint" -H "Accept: $accept" > "$tmp/body" 2> "$tmp/err"; then break; fi
  if grep -qE 'HTTP (401|403|404|422)' "$tmp/err"; then
    echo "::error::${endpoint}: $(head -c 300 "$tmp/err")" >&2; exit 1
  fi
  if [ "$n" -ge "$tries" ]; then
    echo "::error::${endpoint}: still failing after $n tries: $(head -c 300 "$tmp/err")" >&2; exit 1
  fi
  echo "attempt $n of $tries failed ($(head -c 120 "$tmp/err" | tr '\n' ' ')); next in ${pause}s" >&2
  sleep "$pause"
done
if [ "$mode" = file ]; then
  [ -s "$tmp/body" ] || { echo "::error::${endpoint}: empty answer" >&2; exit 1; }
  mkdir -p "$(dirname "$out")"; mv "$tmp/body" "$out"
else
  mkdir -p "$dest"
  tar tzf "$tmp/body" >/dev/null || { echo "::error::${endpoint}: the archive does not unpack" >&2; exit 1; }
  tar xzf "$tmp/body" -C "$dest"
fi
