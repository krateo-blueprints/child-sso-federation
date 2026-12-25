#!/usr/bin/env bash
# files/old-definition-check.sh and csso_wait_kind (files/lib-kube.sh) against a fake kubectl.
# Usage: hack/test-old-definition-check.sh      Run from the repository root.
set -uo pipefail
C=helm/child-sso-federation/files/old-definition-check.sh
L=helm/child-sso-federation/files/lib-kube.sh
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/kubectl" <<'K'
#!/bin/sh
# FAKE_DEFS: lines name|url|release of `get compositiondefinitions.core.krateo.io`; FAKE_VERS: served versions of the CRD, one per line (vacuum included);
# FAKE_APPS_<kind>: lines name|label of the objects (for every version); FAKE_FAIL=defs|apps makes that read fail; FAKE_EST: Established.
case "$*" in
  *"get compositiondefinitions.core.krateo.io"*) [ "${FAKE_FAIL:-}" = defs ] && { if [ -n "${FAKE_LONG:-}" ]; then L=$(printf 'x%.0s' $(seq 1 300)); printf 'first-line-%s\nsecond-line SECRETLINE\n' "$L" >&2; else echo "Error from server (Forbidden)" >&2; fi; exit 1; }; printf '%s\n' "${FAKE_DEFS:-}" ;;
  *"get crd compositiondefinitions.core.krateo.io"*) case "${FAKE_CRD:-found}" in found) echo customresourcedefinition.apiextensions.k8s.io/compositiondefinitions.core.krateo.io ;; notfound) echo 'Error from server (NotFound): customresourcedefinitions.apiextensions.k8s.io "compositiondefinitions.core.krateo.io" not found' >&2; exit 1 ;; *) echo 'Unable to connect to the server: net/http: TLS handshake timeout' >&2; exit 1 ;; esac ;;
  *"get crd"*"Established"*) printf '%s' "${FAKE_EST-True}" ;;
  *"get crd"*) printf '%s\n' "${FAKE_VERS:-}" ;;
  *"get keycloaks."*) [ "${FAKE_FAIL:-}" = apps ] && { echo "Error from server (Forbidden)" >&2; exit 1; }; printf '%s\n' "${FAKE_APPS_KC:-}" ;;
  *"get keycloakconfigkogs."*) printf '%s\n' "${FAKE_APPS_KOG:-}" ;;
esac
K
chmod +x "$T/kubectl"
fails=0
c() { # c <expect rc> <what> ; environment variables carry the case
  PATH="$T:$PATH" /bin/sh -c ". $C; csso_old_definition_check ns csso" >/dev/null 2>&1
  rc=$?
  if [ "$rc" = "$1" ]; then echo "PASS  $2"; else echo "FAIL  $2 (exit $rc, expected $1)"; fails=$((fails+1)); fi
}
KC=oci://ghcr.io/krateo-blueprints/charts/keycloak; KOG=oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog
export FAKE_VERS=$'v0-1-3\nv0-16-0'
FAKE_DEFS="keycloak|$KC|installer-platform" c 0 "fresh customer: only the installer's definition, nothing to check"
FAKE_DEFS="keycloak-operator-blueprint|$KC|csso" FAKE_APPS_KC="keycloak|keycloak" c 0 "old definition, the application carries the installer's name"
FAKE_DEFS="keycloak-operator-blueprint|$KC|csso" FAKE_APPS_KC="keycloak|keycloak-operator-blueprint" c 1 "old definition, an application still carries its name"
FAKE_DEFS="keycloak-operator-blueprint|$KC|csso" FAKE_VERS="" c 1 "old definition, the kind is served nowhere"
FAKE_DEFS="keycloak-operator-blueprint|$KC|csso" FAKE_VERS=$'vacuum' c 1 "old definition, only the placeholder version"
FAKE_DEFS="keycloak-operator-blueprint|$KC|csso" FAKE_FAIL=apps c 1 "old definition, the applications can't be read"
FAKE_DEFS="x" FAKE_FAIL=defs c 1 "the definitions can't be read"
FAKE_DEFS="x" FAKE_CRD=notfound c 0 "the CRD compositiondefinitions.core.krateo.io does not exist (NotFound): no definition can exist, nothing to check"
FAKE_DEFS="keycloak-operator-blueprint|$KC|csso" FAKE_CRD=error c 1 "the CRD can't be read (not NotFound): refused"
FAKE_DEFS="x" FAKE_FAIL=defs c 1 "the CRD is there but the list fails: refused"
FAKE_DEFS="keycloak|$KC|installer-platform" FAKE_CRD=found c 0 "the CRD is there and nothing of an earlier release exists: nothing belongs"
FAKE_DEFS="keycloak-config-kog|$KOG|csso" FAKE_APPS_KOG="keycloak-config-kog|keycloak-config-kog" c 1 "config KOG definition of this release, its object still belongs"
FAKE_DEFS="keycloak-config-kog|$KOG|installer-platform" FAKE_APPS_KOG="keycloak-config-kog|keycloak-config-kog" c 0 "config KOG definition of the same name owned by the installer: its object is the installer's"
# the refusal quotes only the first line of what kubectl printed, cut to 200 characters
out=$(FAKE_DEFS="x" FAKE_FAIL=defs FAKE_LONG=1 PATH="$T:$PATH" /bin/sh -c ". $C; csso_old_definition_check ns csso" 2>&1 >/dev/null)
n=$(printf '%s' "$out" | grep -o 'x*' | awk '{ if (length($0) > m) m = length($0) } END { print m+0 }')
if [ "$n" -gt 0 ] && [ "$n" -le 200 ] && ! printf '%s' "$out" | grep -q SECRETLINE; then echo "PASS  the refusal quotes the first line only, at most 200 characters ($n x)"; else echo "FAIL  the refusal quoting ($n x, second line present: $(printf '%s' "$out" | grep -c SECRETLINE))"; fails=$((fails+1)); fi
w() { # w <expect rc> <what>
  PATH="$T:$PATH" CSSO_POLL_SECONDS=1 /bin/sh -c ". $L; csso_wait_kind keycloaks.composition.krateo.io 2" >/dev/null 2>&1
  rc=$?; if [ "$rc" = "$1" ]; then echo "PASS  $2"; else echo "FAIL  $2 (exit $rc, expected $1)"; fails=$((fails+1)); fi
}
FAKE_VERS=$'v0-16-0\nvacuum' FAKE_EST=True w 0 "wait: any served version but the placeholder, Established"
FAKE_VERS=$'vacuum' FAKE_EST=True w 1 "wait: only the placeholder is not a served version"
FAKE_VERS=$'v0-32-0' FAKE_EST="" w 1 "wait: served but not Established"
echo "== old definition check: $fails failing"; [ "$fails" = 0 ]
