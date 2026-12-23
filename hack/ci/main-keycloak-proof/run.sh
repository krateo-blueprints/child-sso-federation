#!/bin/bash
# Protocol proof for "OpenStack in a child signs in through the platform's main Keycloak".
# Real Keycloak, the keystone-oidc image, a real Horizon + the blueprint's back-channel receiver, on docker.
# Needs: docker, openssl, python3 with requests, sudo (hosts file). OSB_DIR = checkout of krateo-blueprints/krateo-openstack-blueprint.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
W=${W:-$PWD/.proof}
OSB_DIR=${OSB_DIR:?path of the krateo-openstack-blueprint checkout}
# KEYCLOAK_IMAGE: the platform's main Keycloak. The default is the image the platform runs: the `keycloak.image` value of the krateo-blueprints
# `keycloak` chart (0.14.0: ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.2.0), pinned by digest, read from the running platform's pod
# (imageID) on 2026-12-22. When the platform moves to another Keycloak, change this line to the new value of that chart's `keycloak.image`; CI
# can also pass another image through the environment (the workflow's matrix keeps the previous upstream version as a floor).
# The image starts with `start-dev` like the upstream one (proven 2026-12-23 against both). Pulls anonymously.
KEYCLOAK_IMAGE=${KEYCLOAK_IMAGE:-'ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.2.0@sha256:190a5fe9f72e87bc4473b721996df1684cc730717bb9c862b6e00cb7025924a6'}
KEYSTONE_IMAGE='ghcr.io/krateo-blueprints/keystone-oidc:2026.1-ubuntu_noble-0.2.0@sha256:9518ae8bdab7c8c80db59b310285c48df03b90feb232627c5854c05dc7a7e2af'
HORIZON_IMAGE='quay.io/airshipit/horizon:2026.1-ubuntu_noble-20261117@sha256:ca02701fb78a1130ba6ad85f1577a1dbba4087c2a8bc7e54ad31a27e30cf9235'
# MODULE_SESSION_SECONDS: the Apache module's own session (the chart's identityProvider.external.moduleSessionSeconds, 15 to 300); the minimum
# here so that the cases wait little, and so that the Horizon case runs with a Horizon session older than it.
export MODULE_SESSION_SECONDS=${MODULE_SESSION_SECONDS:-15} SESSION_SECONDS=${SESSION_SECONDS:-60} TOKEN_AUTH=${TOKEN_AUTH:-omit} FULL_PATH=${FULL_PATH:-false}   # TOKEN_AUTH: none | omit; FULL_PATH: groups claim as /name
export CLIENT_ID='child-acme.one-os' OTHER_CLIENT_ID='child-other.two-os'
export GROUP='child:acme.one:member' OTHER_GROUP='child:other.two:member' READER_GROUP='child:acme.one:reader'
export ISSUER='https://kc.proof.test:8443/realms/main'
# REALM_FLOW=1: the proof's realm is created with the sign-in flows of the krateo-keycloak-realm chart (stepUpLadder.realmFlow: the realm's browser flow with
# levels), from the checked-in fixture (fixtures/realm-flow-<chart version>.json, flows only; see reduce-realm-export.py). Unset: Keycloak's own flow.
if [ "${REALM_FLOW:-0}" = 1 ]; then
  set -- "$HERE"/fixtures/realm-flow-*.json
  [ "$#" = 1 ] && [ -f "$1" ] || { echo "exactly one fixtures/realm-flow-*.json is allowed, found: $*" >&2; exit 1; }
  REALM_EXPORT=$1; export REALM_EXPORT
  echo "realm flows from $(basename "$REALM_EXPORT")"
fi
rm -rf "$W"; mkdir -p "$W/certs" "$W/ks" "$W/hz" "$W/creds"

rand() { head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24; }
secret() { local v; v=$(rand); echo "::add-mask::$v" >&2; printf '%s' "$v"; }
export DB_PASSWORD=$(secret) ADMIN_PASSWORD=$(secret) KC_ADMIN_PASSWORD=$(secret) OIDC_CRYPTO_PASSPHRASE=$(secret) HORIZON_SECRET_KEY=$(secret)
for u in ALICE BOB CAROL DAVE ERIN FRANK HARRY IVAN JUDY KATE LEO MIA; do export "PW_$u=$(secret)"; done

# RENDERED=1: Keystone and Horizon run with the configuration the child-sso-federation chart and the blueprint's keystone and horizon
# charts render (identityProvider.mode external), not with the hand-written files of this directory. See render-from-chart.py.
RENDERED=${RENDERED:-0}
if [ "$RENDERED" = 1 ]; then
  command -v helm >/dev/null || { echo "::error::helm is required with RENDERED=1"; exit 1; }
  mkdir -p "$W/rendered"
  CLAIM=$([ "$FULL_PATH" = true ] && echo "/$GROUP" || echo "$GROUP") export CLAIM
  READER_CLAIM=$([ "$FULL_PATH" = true ] && echo "/$READER_GROUP" || echo "$READER_GROUP") export READER_CLAIM
  python3 -m pip install -q pyyaml
  python3 "$HERE/render-from-chart.py" "$HERE/../../../helm/child-sso-federation" "$OSB_DIR" "$W/rendered"
  export RENDERED_DIR="$W/rendered"
fi

dump() {
  set +e +o pipefail
  echo "::group::keystone module lines"; docker logs keystone 2>&1 | grep -aE "oidc_(check_user_id|handle_logout|cleanup|cache|session_(get|set|free|remove|save|load))|oidc_handle_existing|OIDC-sid|Set-Cookie|returning" | grep -avE "session_expires|oidc_util_hdr_in_get" | cut -c1-230 | sed -n "1,400p"; echo "::endgroup::"
  echo "::group::horizon back-channel lines"; docker logs horizon 2>&1 | grep -a "back-channel" | cut -c1-200 | sed -n "1,200p"; echo "::endgroup::"
  echo "::group::keycloak logout lines"; docker logs kc 2>&1 | grep -aiE "logout|backchannel" | cut -c1-300 | sed -n "1,100p"; echo "::endgroup::"
  for c in kc mariadb keystone horizon capture; do echo "::group::docker logs $c"; docker logs "$c" 2>&1 | tail -300 | sed -E 's/(password|secret|token)=[^& ]+/\1=<redacted>/Ig; s/eyJ[A-Za-z0-9_.-]{20,}/<jwt>/g'; echo "::endgroup::"; done
}
trap 'rc=$?; [ $rc -ne 0 ] && dump; docker rm -f kc mariadb keystone horizon horizon-ctl capture >/dev/null 2>&1 || true; docker network rm proof >/dev/null 2>&1 || true; exit $rc' EXIT

echo "127.0.0.1 kc.proof.test keystone.proof.test horizon.proof.test" | sudo tee -a /etc/hosts >/dev/null
# throwaway CA + Keycloak certificate
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$W/certs/ca.key" -out "$W/certs/ca.crt" -days 1 -subj "/CN=proof-ca" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -keyout "$W/certs/kc.key" -out "$W/certs/kc.csr" -subj "/CN=kc.proof.test" 2>/dev/null
printf 'subjectAltName=DNS:kc.proof.test\n' > "$W/certs/san.ext"
openssl x509 -req -in "$W/certs/kc.csr" -CA "$W/certs/ca.crt" -CAkey "$W/certs/ca.key" -CAcreateserial -out "$W/certs/kc.crt" -days 1 -extfile "$W/certs/san.ext" 2>/dev/null
chmod 644 "$W/certs/"*
export CA="$W/certs/ca.crt"

docker network rm proof >/dev/null 2>&1 || true
docker network create proof >/dev/null
# Keycloak's log categories read "category:level"; spelled with a variable so the image-reference check does not take them for images.
LV=DEBUG; SEP=:
KC_LOG_LEVEL="INFO,org.keycloak.protocol.oidc.utils${SEP}${LV},org.keycloak.services.managers${SEP}${LV},org.keycloak.protocol.oidc.endpoints${SEP}${LV}"
docker run -d --name kc --network proof --network-alias kc.proof.test -p 8443:8443 -v "$W/certs:/certs:ro" \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD="$KC_ADMIN_PASSWORD" \
  -e KC_HTTPS_CERTIFICATE_FILE=/certs/kc.crt -e KC_HTTPS_CERTIFICATE_KEY_FILE=/certs/kc.key \
  -e KC_HOSTNAME=https://kc.proof.test:8443 -e KC_LOG_LEVEL="$KC_LOG_LEVEL" "$KEYCLOAK_IMAGE" start-dev >/dev/null

# the callback page Keystone returns to the browser, taken from the keystone chart (pinned checkout)
python3 - "$OSB_DIR/blueprints/keystone/chart/values.yaml" "$W/ks/sso_callback_template.html" <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))
open(sys.argv[2], "w").write(v["conf"]["sso_callback_template"])
PY
cp "$HERE/keystone-start.sh" "$W/ks/"
docker run -d --name mariadb --network proof --network-alias mariadb -e MARIADB_ROOT_PASSWORD="$DB_PASSWORD" -e MARIADB_DATABASE=keystone \
  'mirror.gcr.io/library/mariadb:11@sha256:2b25eed044d8a905fc485627cd479a424b44561ae5f5a39b63cc3e89edbb20d8' >/dev/null
for i in $(seq 1 60); do docker exec -e MYSQL_PWD="$DB_PASSWORD" mariadb mariadb -uroot -e 'select 1' >/dev/null 2>&1 && break; sleep 2; done
if [ "$RENDERED" = 1 ]; then
  cp "$HERE/keystone-start-rendered.sh" "$W/ks/"
  docker run -d --name keystone --network proof --network-alias keystone -p 5000:5000 \
    -v "$W/ks:/work:ro" -v "$W/rendered/ks:/rendered:ro" -v "$W/certs/ca.crt:/etc/keystone/oidc-ca/ca.crt:ro" \
    -e DB_PASSWORD -e ADMIN_PASSWORD -e OIDC_CRYPTO_PASSPHRASE \
    --entrypoint /work/keystone-start-rendered.sh "$KEYSTONE_IMAGE" >/dev/null
else
docker run -d --name keystone --network proof --network-alias keystone -p 5000:5000 \
  -v "$W/ks:/work:ro" -v "$W/certs:/certs:ro" -e TOKEN_AUTH -e DB_PASSWORD -e ADMIN_PASSWORD -e OIDC_CRYPTO_PASSPHRASE -e SESSION_SECONDS -e MODULE_SESSION_SECONDS -e ISSUER -e CLIENT_ID \
  --entrypoint /work/keystone-start.sh "$KEYSTONE_IMAGE" >/dev/null
fi

for f in horizon-start.sh local_settings.py _90_krateo_backchannel.py; do cp "$HERE/$f" "$W/hz/"; done
printf '%s' admin > "$W/creds/OS_USERNAME"; printf '%s' "$ADMIN_PASSWORD" > "$W/creds/OS_PASSWORD"
printf '%s' Default > "$W/creds/OS_USER_DOMAIN_NAME"; printf '%s' admin > "$W/creds/OS_PROJECT_NAME"; printf '%s' Default > "$W/creds/OS_PROJECT_DOMAIN_NAME"
KRATEO_BACKCHANNEL_JSON=$(python3 - <<PY
import json, os
print(json.dumps({"issuer": os.environ["ISSUER"], "audience": os.environ["CLIENT_ID"],
  "jwks_url": os.environ["ISSUER"] + "/protocol/openid-connect/certs",
  "forward_url": "http://keystone:5000/v3/auth/OS-FEDERATION/identity_providers/platform/protocols/openid/redirect_uri?logout=backchannel",
  "identity_provider": "platform", "keystone_url": "http://keystone:5000/v3", "ca_file": "/certs/ca.crt",
  "service_credentials_dir": "/creds"}))
PY
)
export KRATEO_BACKCHANNEL_JSON
start_horizon() {   # NAME ALIAS HOST_PORT REFERER_CONTROL (1: the same Horizon with WEBSSO_USE_HTTP_REFERER back on, the control of the Referer cases)
if [ "$RENDERED" = 1 ]; then
  cp "$HERE/horizon-start-rendered.sh" "$W/hz/"
  docker run -d --name "$1" --network proof --network-alias "$2" -p "$3:8000" -e REFERER_CONTROL="$4" \
    -v "$W/hz:/work:ro" -v "$W/rendered/hz:/rendered:ro" -v "$W/certs/ca.crt:/etc/openstack-dashboard/backchannel-ca/ca.crt:ro" \
    -v "$W/creds:/etc/openstack-dashboard/backchannel-service-auth:ro" -e HORIZON_SECRET_KEY --user root \
    --entrypoint /work/horizon-start-rendered.sh "$HORIZON_IMAGE" >/dev/null
else
docker run -d --name "$1" --network proof --network-alias "$2" -p "$3:8000" -e REFERER_CONTROL="$4" \
  -v "$W/hz:/work:ro" -v "$W/certs:/certs:ro" -v "$W/creds:/creds:ro" -v "$OSB_DIR/blueprints/horizon/chart/files/krateo_backchannel:/bc:ro" \
  -e HORIZON_SECRET_KEY -e SESSION_SECONDS -e KRATEO_BACKCHANNEL_JSON --user root \
  --entrypoint /work/horizon-start.sh "$HORIZON_IMAGE" >/dev/null
fi
}
start_horizon horizon horizon.proof.test 8000 0
start_horizon horizon-ctl horizon-ctl.proof.test 8001 1

cp "$HERE/capture.py" "$W/hz/"
docker run -d --name capture --network proof --network-alias capture -p 9090:9090 -v "$W/hz:/work:ro" --entrypoint python3 "$HORIZON_IMAGE" /work/capture.py >/dev/null
wait_for() { local what=$1; shift; for i in $(seq 1 90); do "$@" >/dev/null 2>&1 && { echo "$what ready after $((i*4))s"; return 0; }; sleep 4; done; echo "::error::$what not ready"; return 1; }
wait_for keycloak curl -fsS --cacert "$W/certs/ca.crt" https://kc.proof.test:8443/realms/master
wait_for keystone curl -fsS -H 'Host: keystone.proof.test' http://127.0.0.1:5000/v3
wait_for horizon curl -sS -o /dev/null -H 'Host: horizon.proof.test' http://127.0.0.1:8000/auth/login/
wait_for horizon-ctl curl -fsS -o /dev/null -H 'Host: horizon-ctl.proof.test' http://127.0.0.1:8001/auth/login/
docker logs keystone 2>&1 | grep -a '^PROOF-DIRECTIVE' || true

python3 -m pip install -q requests pyyaml pyjwt cryptography
python3 "$HERE/proof.py"
