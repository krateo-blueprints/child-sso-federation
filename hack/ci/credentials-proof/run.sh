#!/bin/bash
# Proof of openstack.memberLastingCredentials: who creates application, EC2 and general credentials in a real Keystone that runs with the policy this
# chart renders, and that a real Heat still acts for the owner of a stack. On docker.
#   1. Keystone with the setting true (Keystone's own rules): a member creates all of them. They are the existing credentials of step 2.
#   2. the same Keystone (same database and keys) with the chart's default: a member is refused, an administrator is not, what exists is unchanged.
#   3. control: step 2 with the sign-in methods an Openstack object of chart 0.5.10 or older has (password,token,openid): an application credential does not sign in.
# PLANT=1: step 2 runs with the setting true as well. The script must then fail, on the member's refusals.
# Needs: docker, helm, python3 with requests and PyYAML, sudo (hosts file). OSB_DIR = checkout of krateo-blueprints/krateo-openstack-blueprint.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../../.." && pwd)
W=${W:-$PWD/.credentials-proof}; OSB_DIR=${OSB_DIR:?path of the krateo-openstack-blueprint checkout}
KEYSTONE_IMAGE=$(sed -n 's/^keystoneImage: "\([^"]*\)".*/\1/p' "$ROOT/helm/child-sso-federation/values.yaml")   # the chart's default
HEAT_IMAGE='quay.io/airshipit/heat:2026.1-ubuntu_noble-20261117@sha256:8cd21c5956c8a862cc47fd443ec4b1a219af044ca634ca395e0bd04da3a27113'
MARIADB_IMAGE='mirror.gcr.io/library/mariadb:11@sha256:2b25eed044d8a905fc485627cd479a424b44561ae5f5a39b63cc3e89edbb20d8'
RABBIT_IMAGE='mirror.gcr.io/library/rabbitmq:3.13.7-alpine@sha256:d7af1c87c5f1eda13fcfca06db452bf3aeab6619fc3358b68535c0c02c4e52bc'
[ -n "$KEYSTONE_IMAGE" ] || { echo "no keystoneImage in values.yaml" >&2; exit 1; }
grep -q "heat_engine: ${HEAT_IMAGE%@*}\$" "$OSB_DIR/blueprints/heat/chart/values.yaml" || { echo "the blueprint's Heat chart names another image than this proof" >&2; exit 1; }
rm -rf "$W"; mkdir -p "$W/work"; cp "$HERE/keystone-start.sh" "$HERE/heat-start.sh" "$W/work/"; chmod 755 "$W/work/"*
python3 "$HERE/render.py" "$ROOT/helm/child-sso-federation" "$OSB_DIR" "$W/rendered"

secret() { local v; v=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24); [ -z "${GITHUB_ACTIONS:-}" ] || echo "::add-mask::$v" >&2; printf '%s' "$v"; }
DB_PASSWORD=$(secret); ADMIN_PASSWORD=$(secret); SERVICE_PASSWORD=$(secret); USER_PASSWORD=$(secret); OIDC_CLIENT_SECRET=$(secret); OIDC_CRYPTO_PASSPHRASE=$(secret)
export DB_PASSWORD ADMIN_PASSWORD SERVICE_PASSWORD USER_PASSWORD OIDC_CLIENT_SECRET OIDC_CRYPTO_PASSPHRASE STATE="$W/state.json"
C="keystone mariadb rabbitmq heat-api heat-cfn heat-engine"
clean() { docker rm -f $C >/dev/null 2>&1 || true; docker volume rm ks-fernet ks-credential >/dev/null 2>&1 || true; docker network rm credentials-proof >/dev/null 2>&1 || true; }
trap 'rc=$?; if [ $rc -ne 0 ] && [ "${PLANT:-}" != 1 ]; then for c in $C; do echo "== last lines of $c"; docker logs --tail 60 "$c" 2>&1 | sed -E "s/(password|secret|token|signature)([=:\" ]+)[^& ,\"]+/\1\2<redacted>/Ig" | cut -c1-400; done; fi; clean; rm -f "$STATE"; exit $rc' EXIT
clean
docker network create credentials-proof >/dev/null
grep -q "heat-cfn" /etc/hosts || echo "127.0.0.1 keystone heat-api heat-cfn" | sudo tee -a /etc/hosts >/dev/null
wait_for() { local what=$1; shift; for i in $(seq 1 60); do "$@" >/dev/null 2>&1 && { echo "$what is ready"; return 0; }; sleep 3; done; echo "FAIL  $what did not become ready"; return 1; }

docker run -d --name mariadb --network credentials-proof -e MARIADB_ROOT_PASSWORD="$DB_PASSWORD" -e MARIADB_DATABASE=keystone "$MARIADB_IMAGE" >/dev/null
docker run -d --name rabbitmq --hostname rabbitmq --network credentials-proof -e RABBITMQ_DEFAULT_USER=heat -e RABBITMQ_DEFAULT_PASS="$SERVICE_PASSWORD" -e RABBITMQ_DEFAULT_VHOST=heat "$RABBIT_IMAGE" >/dev/null
wait_for mariadb docker exec -e MYSQL_PWD="$DB_PASSWORD" mariadb mariadb -h127.0.0.1 -uroot -e 'create database if not exists heat'
wait_for rabbitmq docker exec rabbitmq rabbitmq-diagnostics -q check_port_connectivity
keystone() { # keystone <default|member> [METHODS]: the same database and keys, the configuration rendered for that value, METHODS: with that list of sign-in methods
  docker rm -f keystone >/dev/null 2>&1 || true
  docker run -d --name keystone --network credentials-proof --network-alias keystone-api.openstack.svc.cluster.local -p 5000:5000 \
    -v "$W/work:/work:ro" -v "$W/rendered/$1/ks:/rendered:ro" -v ks-fernet:/etc/keystone/fernet-keys -v ks-credential:/etc/keystone/credential-keys \
    -e METHODS="${2-}" -e DB_PASSWORD -e ADMIN_PASSWORD -e OIDC_CLIENT_SECRET -e OIDC_CRYPTO_PASSPHRASE --entrypoint /work/keystone-start.sh "$KEYSTONE_IMAGE" >/dev/null
  wait_for "keystone ($1)" curl -fsS http://keystone:5000/v3
  docker exec keystone grep -E '^methods' /etc/keystone/keystone.conf
  echo "policy in the container: $(docker exec keystone cat /etc/keystone/policy.yaml | tr '\n' ' ')"
}
HEAT=(--network credentials-proof -v "$W/work:/work:ro" -v "$W/rendered/heat:/rendered:ro" -e DB_PASSWORD -e SERVICE_PASSWORD --user root --entrypoint /work/heat-start.sh "$HEAT_IMAGE")

echo "== 1. Keystone with openstack.memberLastingCredentials: true"
keystone member
python3 "$HERE/proof.py" setup
docker run --rm "${HEAT[@]}" db > "$W/heat-db.log" 2>&1 || { tail -20 "$W/heat-db.log"; exit 1; }
for r in engine api cfn; do
  P=(); [ $r = api ] && P=(-p 8004:8004); [ $r = cfn ] && P=(-p 8000:8000)
  docker run -d --name heat-$r "${P[@]}" "${HEAT[@]}" $r >/dev/null
done
wait_for heat-api curl -sS -o /dev/null http://heat-api:8004/
wait_for heat-cfn curl -sS -o /dev/null http://heat-cfn:8000/
rc=0
python3 "$HERE/proof.py" member || rc=1
echo "== 2. the same Keystone with $([ "${PLANT:-}" = 1 ] && echo 'the setting true again (PLANT=1: this step must fail)' || echo "the chart's default")"
keystone "$([ "${PLANT:-}" = 1 ] && echo member || echo default)"
python3 "$HERE/proof.py" default || rc=1
echo "== 3. control: the same Keystone with the sign-in methods of an older Openstack object"
keystone default password,token,openid
python3 "$HERE/proof.py" older || rc=1
echo "== done, exit $rc"; exit $rc
