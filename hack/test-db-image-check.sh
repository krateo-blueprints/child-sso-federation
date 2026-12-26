#!/usr/bin/env bash
# files/db-image-check.sh against a fake kubectl: every answer the Job can get from the cluster. Runs the file under /bin/sh (the Job's shell).
# Usage: hack/test-db-image-check.sh      Run from the repository root.
set -uo pipefail
F=helm/child-sso-federation/files/db-image-check.sh
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/kubectl" <<'K'
#!/bin/sh
# FAKE_GET: error text for `get ... -o name` (empty = exists); FAKE_SPEC, FAKE_STATUS: the two jsonpath answers.
case "$*" in
  *"-o name"*) [ -z "${FAKE_GET:-}" ] && { echo "cluster.postgresql.cnpg.io/keycloak-db"; exit 0; }; echo "$FAKE_GET" >&2; exit 1 ;;
  *"{.spec.imageName}"*) printf '%s' "${FAKE_SPEC:-}" ;;
  *"{.status.image}"*) printf '%s' "${FAKE_STATUS:-}" ;;
esac
K
chmod +x "$T/kubectl"
D=@sha256:0000000000000000000000000000000000000000000000000000000000000000
R=ghcr.io/cloudnative-pg/postgresql
fails=0
c() { # c <expect rc> <FAKE_GET> <FAKE_SPEC> <FAKE_STATUS> <target> <what>
  PATH="$T:$PATH" FAKE_GET="$2" FAKE_SPEC="$3" FAKE_STATUS="$4" /bin/sh -c ". $F; csso_db_image_check ns keycloak-db '$5'" >/dev/null 2>&1
  local rc=$?
  if [ "$rc" = "$1" ]; then echo "PASS  $6"; else echo "FAIL  $6 (exit $rc, expected $1)"; fails=$((fails+1)); fi
}
c 0 ""                              "$R:17.12-system-bookworm$D" ""                 "$R:17.12-system-bookworm$D" "same image"
c 0 ""                              "$R:17.9-system-bookworm$D"  ""                 "$R:17.12-system-bookworm$D" "newer patch of the same major, same OS variant"
c 1 ""                              "$R:17.9-system-trixie$D"    ""                 "$R:17.12-system-bookworm$D" "another OS variant (trixie to bookworm), newer patch"
c 1 ""                              "$R:17.12-system-bookworm$D" ""                 "$R:17.12-system-trixie$D"   "another OS variant, same patch"
c 0 ""                              "$R:17.5$D"                  ""                 "$R:17.12-system-bookworm$D" "running tag names no variant: let through"
c 0 ""                              ""                           "$R:17.5"          "$R:17.12-system-bookworm$D" "no spec image: the image the Cluster reports"
c 1 ""                              "$R:17.12-system-bookworm$D" ""                 "$R:17.9-system-bookworm$D"  "older patch"
c 1 ""                              "$R:17.12-system-bookworm$D" ""                 "$R:18.1-system-bookworm$D"  "another major version, newer"
c 1 ""                              "$R:18.1-system-trixie$D"    ""                 "$R:17.12-system-bookworm$D" "another major version, older"
c 1 ""                              "$R:latest$D"                ""                 "$R:17.12-system-bookworm$D" "running version unreadable"
c 1 ""                              "$R:17.12-system-bookworm$D" ""                 "$R:latest$D"                "target version unreadable"
c 1 ""                              ""                           ""                 "$R:17.12-system-bookworm$D" "Cluster reports no image: refused, not assumed fresh"
c 0 'Error from server (NotFound): clusters.postgresql.cnpg.io "keycloak-db" not found' "" "" "$R:17.12-system-bookworm$D" "no Cluster: nothing to compare"
c 0 "error: the server doesn't have a resource type \"clusters\"" "" "" "$R:17.12-system-bookworm$D" "no Cluster kind yet: nothing to compare"
c 1 'Error from server (Forbidden): clusters.postgresql.cnpg.io is forbidden' "" "" "$R:17.12-system-bookworm$D" "unreadable: refused, never assumed absent"
c 0 ""                              "$R:17.2$D"                  ""                 "$R:17.10$D"                 "2 then 10 (numeric order)"
out=$(PATH="$T:$PATH" FAKE_GET="" FAKE_SPEC="$R:17.5$D" FAKE_STATUS="" /bin/sh -c ". $F; csso_db_image_check ns keycloak-db '$R:17.12-system-bookworm$D'" 2>&1)
if echo "$out" | grep -q "OS variant of the running image unknown, not compared"; then echo "PASS  unknown variant is said in the log"; else echo "FAIL  unknown variant is not said"; fails=$((fails+1)); fi
out=$(PATH="$T:$PATH" FAKE_GET="" FAKE_SPEC="$R:17.12-system-bookworm$D" FAKE_STATUS="" /bin/sh -c ". $F; csso_db_image_check ns keycloak-db '$R:17.13$D'" 2>&1)
if echo "$out" | grep -q "OS variant of the target image unknown, not compared"; then echo "PASS  unknown target variant is said in the log"; else echo "FAIL  unknown target variant is not said"; fails=$((fails+1)); fi
out=$(PATH="$T:$PATH" FAKE_GET="" FAKE_SPEC="$R:17.5$D" FAKE_STATUS="" /bin/sh -c ". $F; csso_db_image_check ns keycloak-db '$R:17.13$D'" 2>&1)
if echo "$out" | grep -q "OS variant of neither image known, not compared"; then echo "PASS  neither variant known is said in the log"; else echo "FAIL  neither variant known is not said"; fails=$((fails+1)); fi
echo "== database image check: $fails failing"
exit "$fails"
