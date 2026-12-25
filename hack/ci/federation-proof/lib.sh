#!/usr/bin/env bash
# Shared helpers for the federation proof (CI only). Sourced, not run.
#
# The cluster is a kind cluster. Keystone is the REAL Keystone (pip `keystone`, MariaDB, gunicorn) running
# on the runner, and reached from the cluster through a Service without a selector whose Endpoints are the
# docker bridge gateway. The Keystone KOG and oasgen-provider are the published charts. What is NOT real
# here: core-provider (the Composition CRs are stubbed CRDs; the KOG chart is helm-installed with exactly the
# values the Composition CR carries) and Keystone's Apache/OIDC image (the objects under test are plain
# Keystone v3 API objects).
set -Eeuo pipefail

NS=krateo-system
KS_DIR="${KS_DIR:-${RUNNER_TEMP:-/tmp}/ks}"
KS_VERSION="${KS_VERSION:-29.1.0}"
KS_URL_IN_CLUSTER="http://keystone-api.${NS}.svc.cluster.local:5000/v3"
# the runner talks to Keystone directly; only the cluster goes through the fault proxy on :5000, so the proxy's
# log holds exactly the calls the controllers made
KS_LOCAL="http://127.0.0.1:5010/v3"
# oasgen-provider: the newest stable release, pinned by version AND chart digest (anonymous manifest HEAD at that tag;
# project scoping of the dependent lookups is correct from 1.16.0; 1.17.0 carries the declined-create fix). A different OASGEN_VERSION needs its two digests.
OASGEN_VERSION="${OASGEN_VERSION:-1.17.0}"
case "$OASGEN_VERSION" in
  1.17.0) _crds=sha256:cf0768220664a64e3726c3c352ace746b7c9f33eeeb33d9fdd9fcd148ef420a4; _chart=sha256:d79835f9611a0277c05531c57d649aef79bf79984dcf4ecf490ae5d0ea8a46d6;;
  1.16.0) _crds=sha256:52876b3c481441ae79f6244264007cbee5e6939e82e3124b56160a2a5ae4b37f; _chart=sha256:1bffcc8794b510eb8bababa65965c19ffe27805419ade0f79f8521c01560aefd;;
  1.11.0) _crds=sha256:3874d2161d74485950bb424d43f04d597dbef425139a8ac420c21bb2cc7cc98a; _chart=sha256:d8617ff9e78625af0c4ea9add423e30c0297f9f787b261c4f7c9a022db54a5e2;;
  *) _crds=; _chart=;;
esac
OASGEN_CRDS_DIGEST="${OASGEN_CRDS_DIGEST:-$_crds}"
OASGEN_DIGEST="${OASGEN_DIGEST:-$_chart}"
[ -n "$OASGEN_CRDS_DIGEST" ] && [ -n "$OASGEN_DIGEST" ] || { echo "::error::no pinned digests for oasgen-provider $OASGEN_VERSION (set OASGEN_CRDS_DIGEST and OASGEN_DIGEST)"; exit 1; }
KIND_VERSION=v0.32.0
# Docker Hub answers 429 on shared runner IPs: every Docker Hub image is written with the public mirror host and
# the digest Docker Hub serves for the tag (checked equal at the mirror), see .github/scripts/check-hub-images.py
KIND_NODE='mirror.gcr.io/kindest/node:v1.36.1@sha256:3489c7674813ba5d8b1a9977baea8a6e553784dab7b84759d1014dbd78f7ebd5'
SRC_CHART_DIR="${SRC_CHART_DIR:-helm/child-sso-federation}"
CHART_DIR="$KS_DIR/chart"   # a copy with the CHART_VERSION placeholder resolved, as lint.yaml does
RELEASED_VERSION="${RELEASED_VERSION:-0.1.22}"
VALUES_FILE="${VALUES_FILE:-$SRC_CHART_DIR/ci/render-values.yaml}"
KOG_RELEASE=openstack-keystone-kog
export PATH="$KS_DIR/venv/bin:$PATH"

val() { python3 -c "import yaml,sys;d=yaml.safe_load(open('$VALUES_FILE'))
for k in sys.argv[1:]: d=d[k]
print(d)" "$@"; }
log()  { printf '%s [proof] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
# PASS/FAIL lines are what the PR quotes; keep their shape stable.
pass() { printf 'PROOF-PASS %s\n' "$*"; }
fail() { printf 'PROOF-FAIL %s\n' "$*"; FAILED=1; }
expect_fail() { # a negative control: the command must fail
  local what=$1; shift
  if "$@" >/dev/null 2>&1; then fail "negative control did not trip: $what"; else pass "negative control tripped: $what"; fi
}

# ---------- cluster ----------
cluster_up() {
  sudo curl -fsSLo /usr/local/bin/kind "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-amd64"
  sudo chmod +x /usr/local/bin/kind
  kind create cluster --name proof --image "$KIND_NODE" --wait 120s
  kubectl create namespace "$NS"
  helm install oasgen-provider-crds "oci://ghcr.io/krateo-platformops/charts/oasgen-provider-crds:$OASGEN_VERSION@$OASGEN_CRDS_DIGEST" -n "$NS" --wait
  local rdc_set=()
  if [ -n "${RDC_IMAGE_REF:-}" ]; then
    # The rest-dynamic-controller under test is built from source and loaded into the cluster, no registry push. Its image is
    # set on the oasgen-provider chart; an empty tag would silently follow appVersion, i.e. the RELEASED controller, so all
    # three keys are set explicitly.
    docker load -i "$RDC_IMAGE_TAR" >/dev/null
    kind load docker-image "$RDC_IMAGE_REF" --name proof
    rdc_set=(--set "rdc.image.registry=${RDC_IMAGE_REF%%/*}" --set "rdc.image.repository=$(r=${RDC_IMAGE_REF#*/}; echo "${r%:*}")" --set "rdc.image.tag=${RDC_IMAGE_REF##*:}" --set rdc.image.pullPolicy=IfNotPresent)
  fi
  helm install oasgen-provider "oci://ghcr.io/krateo-platformops/charts/oasgen-provider:$OASGEN_VERSION@$OASGEN_DIGEST" -n "$NS" --wait --timeout 5m "${rdc_set[@]}"
  # The Composition kinds job 10 applies. core-provider is not part of this proof: it is replaced by
  # permissive CRDs, and the keystone KOG is helm-installed below with the values its CR carries.
  for spec in "keycloaks Keycloak" "keycloakconfigkogs KeycloakConfigKog" "openstackkeystoneoperatorkogs OpenstackKeystoneOperatorKog"; do
    set -- $spec
    kubectl apply -f - <<CRD
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: $1.composition.krateo.io}
spec:
  group: composition.krateo.io
  scope: Namespaced
  names: {plural: $1, kind: $2, singular: $(echo "$2" | tr 'A-Z' 'a-z')}
  versions:
$(for v in v0-1-3 v0-2-3 v0-4-3 v0-4-4 v0-5-0 v0-14-0; do printf '  - {name: %s, served: true, storage: %s, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}\n' "$v" "$([ "$v" = v0-5-0 ] && echo true || echo false)"; done)
CRD
  done
  # Keystone's Service. No Endpoints until Keystone runs: until then a call gets "connection refused".
  kubectl -n "$NS" apply -f - <<SVC
apiVersion: v1
kind: Service
metadata: {name: keystone-api}
spec:
  ports: [{name: api, port: 5000, targetPort: 5000}]
SVC
}

keystone_endpoints() {
  local gw
  gw=$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1)
  kubectl -n "$NS" apply -f - <<EP
apiVersion: v1
kind: Endpoints
metadata: {name: keystone-api}
subsets: [{addresses: [{ip: $gw}], ports: [{name: api, port: 5000}]}]
EP
}

# ---------- Keystone ----------
ks_install() {
  mkdir -p "$KS_DIR"
  python3 -m venv "$KS_DIR/venv"
  "$KS_DIR/venv/bin/pip" install -q "keystone==$KS_VERSION" gunicorn pyyaml pymysql
  # MariaDB, as the OpenStack blueprint runs Keystone on (sqlite refuses concurrent writes: "database is locked")
  if ! docker ps -a --format '{{.Names}}' | grep -qx ksdb; then
    docker run -d --name ksdb -e MARIADB_ROOT_PASSWORD=proof -e MARIADB_DATABASE=keystone -p 127.0.0.1:3306:3306 mirror.gcr.io/library/mariadb:11@sha256:2b25eed044d8a905fc485627cd479a424b44561ae5f5a39b63cc3e89edbb20d8 >/dev/null
  fi
  local i; for i in $(seq 1 60); do docker exec ksdb mariadb -uroot -pproof -e 'select 1' >/dev/null 2>&1 && break; sleep 2; done
  rm -rf "$CHART_DIR"; cp -r "$SRC_CHART_DIR" "$CHART_DIR"
  sed -i "s/CHART_VERSION/0.0.0/g" "$CHART_DIR/Chart.yaml"
}
ks_conf() {
  cat > "$KS_DIR/keystone.conf" <<CONF
[DEFAULT]
use_stderr = true
debug = false
[database]
connection = mysql+pymysql://root:proof@127.0.0.1:3306/keystone
[token]
provider = fernet
[fernet_tokens]
key_repository = $KS_DIR/fernet-keys
[fernet_receipts]
key_repository = $KS_DIR/fernet-receipt-keys
[credential]
key_repository = $KS_DIR/credential-keys
[auth]
methods = password,token
CONF
}
ks_init() { # <admin password>
  ks_conf
  mkdir -p "$KS_DIR/fernet-keys" "$KS_DIR/fernet-receipt-keys" "$KS_DIR/credential-keys"
  local m=(timeout 120 keystone-manage --config-file "$KS_DIR/keystone.conf")
  log "keystone db_sync"; "${m[@]}" db_sync
  "${m[@]}" fernet_setup --keystone-user "$(id -un)" --keystone-group "$(id -gn)"
  "${m[@]}" credential_setup --keystone-user "$(id -un)" --keystone-group "$(id -gn)"
  log "keystone bootstrap"; "${m[@]}" bootstrap --bootstrap-password "$1" --bootstrap-username admin --bootstrap-project-name admin \
    --bootstrap-role-name admin --bootstrap-service-name keystone --bootstrap-region-id RegionOne \
    --bootstrap-admin-url "$KS_URL_IN_CLUSTER" --bootstrap-public-url "$KS_URL_IN_CLUSTER" --bootstrap-internal-url "$KS_URL_IN_CLUSTER"
}
ks_start() {
  # keystone's app factory parses sys.argv with oslo.config: hide gunicorn's own arguments from it
  cat > "$KS_DIR/ksapp.py" <<'PY'
import sys
sys.argv = ["keystone"]
from keystone.server.wsgi import initialize_public_application
application = initialize_public_application()
PY
  OS_KEYSTONE_CONFIG_FILES="$KS_DIR/keystone.conf" nohup "$KS_DIR/venv/bin/gunicorn" --bind 127.0.0.1:5010 \
    --workers 3 --threads 8 --timeout 120 --keep-alive 0 --access-logfile - --chdir "$KS_DIR" ksapp:application \
    > "$KS_DIR/gunicorn.log" 2>&1 &
  echo $! > "$KS_DIR/gunicorn.pid"
  # every call to Keystone passes through a transparent proxy on :5000 (faults only when armed)
  nohup python3 "$(dirname "${BASH_SOURCE[0]}")/fault-proxy.py" 5000 5010 > "$KS_DIR/proxy.log" 2>&1 &
  echo $! > "$KS_DIR/proxy.pid"
  log "gunicorn started pid $(cat "$KS_DIR/gunicorn.pid")"
  local i
  for i in $(seq 1 30); do curl -fsS --max-time 5 "http://127.0.0.1:5000/v3" >/dev/null 2>&1 && return 0; sleep 1; done
  echo "keystone did not answer; gunicorn log:" >&2; tail -60 "$KS_DIR/gunicorn.log" >&2; return 1
}
ks_stop() { [ -f "$KS_DIR/proxy.pid" ] && kill "$(cat "$KS_DIR/proxy.pid")" 2>/dev/null || true; [ -f "$KS_DIR/gunicorn.pid" ] && kill "$(cat "$KS_DIR/gunicorn.pid")" 2>/dev/null || true; pkill -f 'keystone.server.wsgi' 2>/dev/null || true; sleep 1; }
ks_wipe() { # <new admin password>: Keystone recreated from nothing, with a new password and new fernet keys
  ks_stop
  docker exec ksdb mariadb -uroot -pproof -e "DROP DATABASE keystone; CREATE DATABASE keystone"
  rm -rf "$KS_DIR/fernet-keys" "$KS_DIR/fernet-receipt-keys" "$KS_DIR/credential-keys"
  ks_init "$1"; ks_start
}
ks_token() { # <admin password>
  curl -fsS --max-time 20 -D - -o /dev/null -X POST "$KS_LOCAL/auth/tokens" -H 'Content-Type: application/json' \
    -d '{"auth":{"identity":{"methods":["password"],"password":{"user":{"name":"admin","domain":{"id":"default"},"password":"'"$1"'"}}},"scope":{"project":{"name":"admin","domain":{"id":"default"}}}}}' \
    | tr -d '\r' | awk 'tolower($1)=="x-subject-token:"{print $2}'
}
admin_secret() { # <password>: the OpenStack blueprint's openrc Secret
  kubectl -n "$NS" create secret generic keystone-keystone-admin \
    --from-literal=OS_AUTH_URL="$KS_URL_IN_CLUSTER" --from-literal=OS_REGION_NAME=RegionOne \
    --from-literal=OS_INTERFACE=internal --from-literal=OS_IDENTITY_API_VERSION=3 \
    --from-literal=OS_USERNAME=admin --from-literal=OS_PASSWORD="$1" --from-literal=OS_PROJECT_NAME=admin \
    --from-literal=OS_USER_DOMAIN_NAME=Default --from-literal=OS_PROJECT_DOMAIN_NAME=Default \
    --dry-run=client -o yaml | kubectl apply -f -
}

# ---------- chart rendering ----------
render() { # <chart ref> <template> [helm args]
  local ref=$1 tpl=$2; shift 2
  helm template t "$ref" -n "$NS" -f "$VALUES_FILE" --show-only "templates/$tpl" "$@"
}
# A rendered Job without its wait-loop initContainer (the gate polls for the Deployments of a real child).
apply_job_no_wait() { # stdin: rendered yaml
  python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    if d.get("kind") == "Job":
        d["spec"]["template"]["spec"].pop("initContainers", None)
print(yaml.safe_dump_all(docs))
' | kubectl apply -f -
}
kog_version() { python3 -c "import yaml,sys; print(yaml.safe_load(open('$SRC_CHART_DIR/values.yaml'))['charts']['keystoneKog']['version'])"; }
# helm install/upgrade of the keystone KOG with the values its Composition CR carries (core-provider's job).
kog_apply() { # <published chart version> <CR name>; KOG_CHART_TGZ (set by kog-from-source.sh) wins
  kubectl -n "$NS" get openstackkeystoneoperatorkogs.composition.krateo.io "$2" -o json | jq '.spec' > "$KS_DIR/kog-values.json"
  local ref
  if [ -n "${KOG_CHART_TGZ:-}" ] && [ "$1" = "$(kog_version)" ]; then
    ref=$KOG_CHART_TGZ
    echo "PROOF-KOG used: ${KOG_SOURCE_DESC}"
  else
    ref="oci://ghcr.io/krateo-blueprints/charts/openstack-keystone-operator-kog --version $1"
    echo "PROOF-KOG used: published openstack-keystone-operator-kog $1"
  fi
  helm upgrade --install "$KOG_RELEASE" $ref -n "$NS" -f "$KS_DIR/kog-values.json" --timeout 5m
  # asserted, not assumed: the kinds under test are enabled in the values the release actually has
  helm get values "$KOG_RELEASE" -n "$NS" -a -o json | jq -e '.restdefinitions.domain.enabled==true and .restdefinitions.project.enabled==true' >/dev/null \
    && pass "restdefinitions.domain.enabled and .project.enabled are true in the installed release" \
    || { fail "domain/project RestDefinitions are not enabled in the installed release"; return 1; }
  rdc_assert
}
# Print and assert the versions of the controllers that run the KOG's RestDefinitions.
# oasgen-provider >= 0.58.0 (the KOG's floor); rest-dynamic-controller >= 0.25.0 (item normalisation before matching).
# With RDC_IMAGE_REF set (rdc-1298 arm): every generated rest-dynamic-controller Deployment must run the image built from the PR,
# before any other assertion. A stale Deployment would read as "the fix did not work".
rdc_assert() {
  [ -n "${RDC_IMAGE_REF:-}" ] || return 0
  local end=$(( $(date +%s) + 240 )) imgs bad
  until imgs=$(kubectl -n "$NS" get deploy -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.template.spec.containers[*].image}{"\n"}{end}' | grep -i 'rest-dynamic-controller\|rdc' || true); [ -n "$imgs" ]; do
    [ "$(date +%s)" -lt "$end" ] || { echo "RDC-STALE: no generated rest-dynamic-controller Deployment found"; return 1; }; sleep 5
  done
  echo "PROOF-RDC deployments: $(echo "$imgs" | tr '\n' ';')"
  bad=$(echo "$imgs" | awk -v r="$RDC_IMAGE_REF" '$2!=r')
  if [ -n "$bad" ]; then echo "RDC-STALE: Deployment(s) not running $RDC_IMAGE_REF: $bad"; fail "RDC-STALE"; return 1; fi
  echo "PROOF-RDC every generated controller Deployment runs $RDC_IMAGE_REF image-id=$(docker image inspect --format '{{.Id}}' "$RDC_IMAGE_REF" 2>/dev/null) build-sha=${RDC_BUILD_SHA:-unknown} oasgen-provider-pr=1298 upstream-note=\"the RDC Dockerfile keeps its own go-mod-download retry loop (3 attempts); left as is\""
  pass "all generated rest-dynamic-controller Deployments run the PR build"
}
assert_versions() {
  rdc_assert || return 1
  if [ -n "${RDC_IMAGE_REF:-}" ]; then echo "PROOF-VERSIONS oasgen-provider chart $OASGEN_VERSION, rest-dynamic-controller built from oasgen-provider PR 1298 @ ${RDC_BUILD_SHA:-?} (tag ${RDC_IMAGE_REF##*:})"; return 0; fi
  local end=$(( $(date +%s) + 180 )) tag
  until tag=$(kubectl -n "$NS" get deploy -o jsonpath='{range .items[*]}{.spec.template.spec.containers[*].image}{"\n"}{end}' | grep rest-dynamic-controller | head -1 | sed 's/.*://'); [ -n "$tag" ]; do
    [ "$(date +%s)" -lt "$end" ] || { fail "no rest-dynamic-controller Deployment found"; return 1; }; sleep 5
  done
  echo "PROOF-VERSIONS oasgen-provider chart $OASGEN_VERSION, rest-dynamic-controller image tag $tag"
  [ "$(printf '%s\n0.58.0\n' "$OASGEN_VERSION" | sort -V | head -1)" = 0.58.0 ] || { fail "oasgen-provider $OASGEN_VERSION is older than 0.58.0"; return 1; }
  [ "$(printf '%s\n0.25.0\n' "$tag" | sort -V | head -1)" = 0.25.0 ] || { fail "rest-dynamic-controller $tag is older than 0.25.0"; return 1; }
  pass "oasgen-provider $OASGEN_VERSION >= 0.58.0 and rest-dynamic-controller $tag >= 0.25.0"
}

# ---------- assertions ----------
IDENTITY_KINDS="identitydomains identityprojects identityfederationproviders identitymappings identityfederationprotocols"
cr_states() { # one line per CR: kind/name Ready Synced
  for k in $IDENTITY_KINDS; do
    timeout 30 kubectl -n "$NS" get "$k.identity.openstack.krateo.io" -o json 2>/dev/null \
    | jq -r --arg k "$k" '.items[]|"\($k)/\(.metadata.name) Ready=\((.status.conditions//[])|map(select(.type=="Ready"))|.[0].status//"-") Synced=\((.status.conditions//[])|map(select(.type=="Synced"))|.[0].status//"-") \((.status.conditions//[])|map(select(.status!="True"))|.[0].message//"")"'
  done
}
all_ready() { # exit 0 when all five resource CRs exist and are Ready=True
  local n
  n=$(for k in $IDENTITY_KINDS; do timeout 30 kubectl -n "$NS" get "$k.identity.openstack.krateo.io" -o json 2>/dev/null | jq -r '.items[]|((.status.conditions//[])|map(select(.type=="Ready" and .status=="True"))|length)'; done | grep -c '^1$' || true)
  [ "$n" = 5 ]
}
wait_ready() { # <seconds>
  local end=$(( $(date +%s) + $1 )) n=0
  until all_ready; do
    if [ "$(date +%s)" -ge "$end" ]; then log "wait_ready: timed out"; cr_states; stall_fingerprint || true; bridge_diag || true; return 1; fi
    n=$((n+1)); [ $((n % 6)) = 0 ] && { log "wait_ready: still waiting"; cr_states; }
    sleep 10
  done
}
# What Keystone itself holds: the check that the objects exist where it matters, not only that the CRs say so.
# Prints a JSON snapshot on stdout and fails when any object is missing or wrong.
ks_snapshot() { # <admin password> <domain> <project> <issuer>
  local pw=$1 domain=$2 project=$3 issuer=$4 tok did pid idp map proto
  tok=$(ks_token "$pw") || return 1
  [ -n "$tok" ] || return 1
  g() { curl -fsS --max-time 20 -H "X-Auth-Token: $tok" "$KS_LOCAL$1"; }
  did=$(g "/domains?name=$domain" | jq -r '.domains[0].id // empty'); [ -n "$did" ] || return 1
  pid=$(g "/projects?name=$project&domain_id=$did" | jq -r '.projects[0].id // empty'); [ -n "$pid" ] || return 1
  idp=$(g "/OS-FEDERATION/identity_providers/keycloak"); [ "$(echo "$idp" | jq -r '.identity_provider.domain_id')" = "$did" ] || return 1
  echo "$idp" | jq -e --arg i "$issuer" '.identity_provider.remote_ids|index($i)' >/dev/null || return 1
  map=$(g "/OS-FEDERATION/mappings/keycloak_mapping"); echo "$map" | jq -e --arg p "$project" '.mapping.rules[0].local[1].projects[0].name==$p' >/dev/null || return 1
  proto=$(g "/OS-FEDERATION/identity_providers/keycloak/protocols/openid"); [ "$(echo "$proto" | jq -r '.protocol.mapping_id')" = keycloak_mapping ] || return 1
  jq -n --arg d "$did" --arg p "$pid" '{domain:$d,project:$p,idp:"keycloak",mapping:"keycloak_mapping",protocol:"openid"}'
}
wait_keystone_snapshot() { # <seconds> <pw> <domain> <project> <issuer>
  local end=$(( $(date +%s) + $1 )); shift
  until ks_snapshot "$@" >"$KS_DIR/snapshot.json" 2>/dev/null; do
    [ "$(date +%s)" -lt "$end" ] || return 1
    sleep 10
  done
}
# The auth bridge's state at the moment of a failure: status, restarts, readiness, and the first timeout a controller logged.
runner_load() { echo "RUNNER-LOAD $1 $(date -u +%T) loadavg=[$(cat /proc/loadavg 2>/dev/null)] nproc=$(nproc 2>/dev/null)"; }
bridge_snapshot() { # pod phase/ready/restarts/start time, image digest, last termination, and whether the Service has ready endpoints
  echo "BRIDGE-SNAPSHOT at $(date -u +%T)"; runner_load snapshot; bridge_svc_state; bridge_tcp_probe || true
  local nb; nb=$(kubectl -n "$NS" get pods -l app.kubernetes.io/component=auth-bridge -o name 2>/dev/null | wc -l | tr -d ' ')
  if [ "$nb" = 1 ]; then echo "BRIDGE-POD-CAPTURED pods=1"; else echo "BRIDGE-POD-NOT-CAPTURED pods=$nb (the selector app.kubernetes.io/component=auth-bridge matched $nb pods)"; fi
  kubectl -n "$NS" get pods -l app.kubernetes.io/component=auth-bridge -o json 2>/dev/null | jq -r '.items[]|"BRIDGE-POD \(.metadata.name) phase=\(.status.phase) ready=\([.status.containerStatuses[]?.ready]|all) restarts=\([.status.containerStatuses[]?.restartCount]|add) started=\(.status.startTime) imageID=\(.status.containerStatuses[0].imageID // "none") image=\(.spec.containers[0].image) lastTerminated=\(.status.containerStatuses[0].lastState.terminated // "none"|tojson) state=\(.status.containerStatuses[0].state|keys|join(","))"' || true
  kubectl -n "$NS" get endpoints -o json 2>/dev/null | jq -r '.items[]|select(.metadata.name|test("auth-bri"))|"BRIDGE-ENDPOINTS \(.metadata.name) ready-addresses=\([.subsets[]?.addresses[]?]|length) not-ready=\([.subsets[]?.notReadyAddresses[]?]|length)"' || true
}
bridge_svc_state() { # the bridge Service's ClusterIP, its EndpointSlice addresses, and the IP:port controllers dialled when refused
  echo "BRIDGE-PROBE-PATH GET /_bridge/auth is probed from the runner through 'kubectl proxy' -> kube-apiserver service proxy (it resolves the Service to a pod endpoint; it does NOT dial the ClusterIP and does not go through DNS or kube-proxy)"
  local svc cip eps dials
  svc=$(kubectl -n "$NS" get svc -o name 2>/dev/null | grep -m1 'auth-bri' | sed 's#service/##')
  cip=$(kubectl -n "$NS" get svc "$svc" -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
  echo "BRIDGE-SVC $svc clusterIP=$cip ports=$(kubectl -n "$NS" get svc "$svc" -o jsonpath='{range .spec.ports[*]}{.port}->{.targetPort} {end}' 2>/dev/null)"
  eps=$(kubectl -n "$NS" get endpointslices -l kubernetes.io/service-name="$svc" -o json 2>/dev/null | jq -r '[.items[].endpoints[]?|"\(.addresses|join(","))(ready=\(.conditions.ready))"]|join(" ")')
  echo "BRIDGE-ENDPOINTSLICE addresses=[${eps}] pod-ips=[$(kubectl -n "$NS" get pods -l app.kubernetes.io/component=auth-bridge -o jsonpath='{.items[*].status.podIP}' 2>/dev/null)]"
  dials=$(for d in $(kubectl -n "$NS" get deploy -o name 2>/dev/null); do kubectl -n "$NS" logs "$d" --timestamps 2>/dev/null | grep -m1 -oE 'dial tcp [0-9.]+:[0-9]+: connect: connection refused' | sed "s|^|$d |"; done)
  echo "BRIDGE-REFUSED-DIAL (first per controller): ${dials:-none}"
  local ips; ips=$(echo "$dials" | grep -oE 'dial tcp [0-9.]+' | awk '{print $3}' | sort -u | tr '\n' ' ')
  if [ -z "$ips" ]; then echo "REFUSAL-TARGET none-logged-as-dial-tcp-ip"
  else
    for i in $ips; do
      if [ "$i" = "$cip" ]; then echo "REFUSAL-TARGET $i = current ClusterIP (not stale)"
      elif echo "$eps" | grep -q "$i"; then echo "REFUSAL-TARGET $i = a current endpoint address"
      else echo "STALE-SERVICE-IP refused $i is neither ClusterIP $cip nor a current endpoint"; fi
    done
  fi
  [ -z "$eps" ] && echo "NO-ENDPOINT-AT-REFUSAL no EndpointSlice address at $(date -u +%T)" || true
}
bridge_tcp_probe() { # throwaway pod (the bridge's own image, already on the node) TCP-connects to the ClusterIP and to the endpoint pod IP, 3 s timeout
  local img cip pip
  img=$(kubectl -n "$NS" get pods -l app.kubernetes.io/component=auth-bridge -o jsonpath='{.items[0].spec.containers[0].image}' 2>/dev/null)
  cip=$(kubectl -n "$NS" get svc -o json 2>/dev/null | jq -r '.items[]|select(.metadata.name|test("auth-bri"))|.spec.clusterIP' | head -1)
  pip=$(kubectl -n "$NS" get pods -l app.kubernetes.io/component=auth-bridge -o jsonpath='{.items[0].status.podIP}' 2>/dev/null)
  [ -n "$img" ] && [ -n "$cip" ] || { echo "PROBE-SKIPPED no bridge image/ClusterIP"; return 0; }
  if ! kubectl -n "$NS" get pod proof-probe >/dev/null 2>&1; then
    kubectl -n "$NS" run proof-probe --image="$img" --image-pull-policy=IfNotPresent --restart=Never --command -- sleep 3600 >/dev/null 2>&1
    kubectl -n "$NS" wait --for=condition=Ready pod/proof-probe --timeout=60s >/dev/null 2>&1 || true
  fi
  local t r ip
  for t in "CLUSTERIP $cip" "PODIP $pip"; do
    set -- $t; ip=$2
    r=$(kubectl -n "$NS" exec proof-probe -- python3 -c "import socket,sys
s=socket.socket(); s.settimeout(3)
try:
    s.connect(('$ip',8080)); print('ok')
except ConnectionRefusedError: print('refused')
except Exception as e: print('error:'+type(e).__name__)" 2>&1 | tail -1)
    echo "PROBE-$1 $ip:8080 ${r:-no-output}"
    eval "PR_$1=\"\${r:-no-output}\""
  done
  local ready; ready=$(kubectl -n "$NS" get endpointslices -o json 2>/dev/null | jq -r '[.items[].endpoints[]?|select(.conditions.ready==true)]|length')
  if [ "$PR_CLUSTERIP" = refused ] && [ "$PR_PODIP" = ok ] && [ "${ready:-0}" -gt 0 ]; then echo "KUBE-PROXY-NOT-PROGRAMMED ClusterIP refused, pod IP ok, EndpointSlice ready=$ready"; fi
}
bridge_logs() { # previous and current container logs of the bridge pod(s), tail 50
  local p
  for p in $(kubectl -n "$NS" get pods -l app.kubernetes.io/component=auth-bridge -o name 2>/dev/null); do
    echo "BRIDGE-LOGS-PREVIOUS $p"; kubectl -n "$NS" logs "$p" --previous --tail=50 2>&1 | sed 's/^/BRIDGE-LOG /' | cut -c1-300 || true
    echo "BRIDGE-LOGS-CURRENT $p"; kubectl -n "$NS" logs "$p" --tail=50 2>&1 | sed 's/^/BRIDGE-LOG /' | cut -c1-300 || true
  done
}
bridge_diag() {
  echo "BRIDGE-AUTH-AT-FAILURE $(date -u +%T) code=$(bridge_auth_code) (transitions: $( [ -f "$KS_DIR/bridge-auth.log" ] && tr '\n' ';' < "$KS_DIR/bridge-auth.log" ))"
  bridge_snapshot; bridge_logs
  echo "--- transitions of GET /_bridge/auth and the bridge state at each (first refusal included):"; cat "$KS_DIR/bridge-auth.log" 2>/dev/null || true
  for d in $(kubectl -n "$NS" get deploy -o name 2>/dev/null | grep -i 'identity\|domain\|project\|controller'); do kubectl -n "$NS" logs "$d" --timestamps 2>/dev/null | grep -m1 -E 'Client.Timeout|context deadline|timeout' | sed "s|^|FIRST-TIMEOUT $d |" | cut -c1-420; done || true
}
# Classifier over one CR object on stdin. external-create-pending is stamped before EVERY create attempt (declined ones too)
# and never removed; outcomes are separate later timestamps. So the fingerprint is: Ready=False reason Pending, both annotations
# present, and not-requested >= pending (the create finished and was declined; it is not in flight).
STALL_JQ='def ts: sub("\\.[0-9]+";"") | fromdateiso8601;
  ((.status.conditions//[])|map(select(.type=="Ready"))|.[0]) as $r | (.metadata.annotations//{}) as $a
  | $a["krateo.io/external-create-pending"] as $p | $a["krateo.io/external-create-not-requested"] as $n
  | (if ($r.status=="False" and $r.reason=="Pending" and $p!=null and $n!=null and (($n|ts) >= ($p|ts))) then "STALL-FINGERPRINT" else "STALL-OTHER" end)
    + " \(.kind // "?")/\(.metadata.name) ready=\($r.status//"-") reason=\($r.reason//"-") create-pending=\($p//"absent") create-not-requested=\($n//"absent")"'
stall_planted_control() { # synthetic objects: not-requested newer (must be FINGERPRINT) and pending newer (in flight, must be OTHER)
  echo '{"kind":"Synthetic","metadata":{"name":"declined","annotations":{"krateo.io/external-create-pending":"2026-12-16T23:20:09Z","krateo.io/external-create-not-requested":"2026-12-16T23:20:09.715Z"}},"status":{"conditions":[{"type":"Ready","status":"False","reason":"Pending"}]}}' | jq -r "$STALL_JQ" | sed 's/^/STALL-CONTROL declined-create: /'
  echo '{"kind":"Synthetic","metadata":{"name":"in-flight","annotations":{"krateo.io/external-create-not-requested":"2026-12-16T23:20:09Z","krateo.io/external-create-pending":"2026-12-16T23:20:11Z"}},"status":{"conditions":[{"type":"Ready","status":"False","reason":"Pending"}]}}' | jq -r "$STALL_JQ" | sed 's/^/STALL-CONTROL in-flight: /'
}
stall_fingerprint() { # one line per CR that is not Ready
  stall_planted_control || true
  local k
  for k in $IDENTITY_KINDS; do
    timeout 30 kubectl -n "$NS" get "$k.identity.openstack.krateo.io" -o json 2>/dev/null \
    | jq -r '.items[]|select(((.status.conditions//[])|map(select(.type=="Ready"))|.[0].status//"-")!="True")|'"$STALL_JQ" || true
  done
}
# Waits until job 10 has applied the operator Composition CRs (the Keystone KOG object exists). Bounded: when it does not, say what the Job and
# its pods did, instead of waiting for the workflow's own limit.
wait_preflight_applies() {
  local end=$(( $(date +%s) + ${PREFLIGHT_WAIT_SECONDS:-600} )) p
  until kubectl -n "$NS" get openstackkeystoneoperatorkogs.composition.krateo.io openstack-keystone-kog >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$end" ]; then
      echo "::error::job 10 did not apply the operator Composition CRs within ${PREFLIGHT_WAIT_SECONDS:-600}s"
      kubectl -n "$NS" describe job 2>&1 | grep -v '^$' | tail -40
      for p in $(kubectl -n "$NS" get pod -o name 2>/dev/null | grep csso-preflight); do
        echo "--- $p"; kubectl -n "$NS" describe "$p" 2>&1 | tail -30; kubectl -n "$NS" logs "$p" --all-containers --tail=60 2>&1
      done
      return 1
    fi
    sleep 3
  done
}

dump_state() {
  stall_fingerprint || true
  bridge_diag || true
  print_requests || true
  echo "::group::state"; kubectl get pods -A 2>&1 | tail -40; cr_states || true
  kubectl -n "$NS" get restdefinitions 2>&1 | tail -20
  for d in $(kubectl -n "$NS" get deploy -o name 2>/dev/null | grep -i 'rdc\|identity\|auth-bridge'); do echo "--- $d"; kubectl -n "$NS" logs "$d" --tail=25 2>&1 | tail -25; done
  echo "--- first Keystone errors"; grep -n -m1 -B3 -A40 "Traceback\|ERROR keystone" "$KS_DIR/gunicorn.log" 2>/dev/null | cut -c1-260 | head -80 || true
  echo "--- Keystone request log tail"; grep -E '"(GET|POST|PUT|PATCH|DELETE) ' "$KS_DIR/gunicorn.log" 2>/dev/null | tail -25 || true
  echo "::endgroup::"
}

proxy_arm() { # <mode> <n> [<comma separated paths, default: domains and projects>]
  local pj=null; [ -n "${3:-}" ] && pj=$(printf '%s' "$3" | jq -R 'split(",")')
  curl -fsS --max-time 5 -X POST "http://127.0.0.1:5000/_proxy/arm" -d "{\"mode\":\"$1\",\"n\":$2,\"paths\":$pj}" >/dev/null; }
proxy_stats() { curl -fsS --max-time 5 "http://127.0.0.1:5000/_proxy/stats"; }
ks_count() { # <admin password> <kind domains|projects> <name> [domain_id]: how many objects of that name
  local tok; tok=$(ks_token "$1")
  curl -fsS --max-time 20 -H "X-Auth-Token: $tok" "$KS_LOCAL/$2?name=$3${4:+&domain_id=$4}" | jq ".$2|length"
}

# The three identity assertions, read from Keystone's list API by NAME (never from the resources' status).
# A findby whose identifier mapping is wrong fails silently: nothing matches and a second object is created,
# so ids and counts are what has to be checked.
# <label> <pw> <domain name> <project name> <domain id before|-> <project id before|->
assert_single() {
  local label=$1 pw=$2 dname=$3 pname=$4 bd=$5 bp=$6 tok did pid nd np sd sp
  tok=$(ks_token "$pw")
  nd=$(curl -fsS --max-time 20 -H "X-Auth-Token: $tok" "$KS_LOCAL/domains?name=$dname" | jq '.domains|length')
  did=$(curl -fsS --max-time 20 -H "X-Auth-Token: $tok" "$KS_LOCAL/domains?name=$dname" | jq -r '.domains[0].id // empty')
  np=$(curl -fsS --max-time 20 -H "X-Auth-Token: $tok" "$KS_LOCAL/projects?name=$pname&domain_id=${did:-none}" | jq '.projects|length')
  pid=$(curl -fsS --max-time 20 -H "X-Auth-Token: $tok" "$KS_LOCAL/projects?name=$pname&domain_id=${did:-none}" | jq -r '.projects[0].id // empty')
  if [ "$nd" = 1 ] && [ "$np" = 1 ]; then pass "$label(2): exactly one domain named $dname ($did) and one project named $pname in it ($pid), counted in Keystone by name"
  else fail "$label(2): $nd domains named $dname, $np projects named $pname in it"; fi
  if [ "$bd" = - ] && [ "$bp" = - ]; then log "$label(1): no id existed before (nothing was committed before the fault)"
  elif [ "$bd" = "$did" ] && [ "$bp" = "$pid" ]; then pass "$label(1): the Keystone ids of the domain ($did) and the project ($pid) are the same before and after"
  else fail "$label(1): ids changed: domain $bd -> $did, project $bp -> $pid"; fi
  sd=$(kubectl -n $NS get identitydomains.identity.openstack.krateo.io federation-domain -o jsonpath='{.status.domain.id}' 2>/dev/null || true)
  sp=$(kubectl -n $NS get identityprojects.identity.openstack.krateo.io federation-project -o jsonpath='{.status.project.id}' 2>/dev/null || true)
  if [ -n "$did" ] && [ "$sd" = "$did" ] && [ -n "$pid" ] && [ "$sp" = "$pid" ]; then pass "$label(3): the resources' stored ids equal the single Keystone ids (domain $sd, project $sp)"
  else fail "$label(3): stored ids domain=[$sd] project=[$sp] vs Keystone domain=[$did] project=[$pid]"; fi
  ASSERT_DID=$did; ASSERT_PID=$pid
}
# A control showing the count can see a duplicate. Keystone itself refuses a second project of the same name
# in the same domain (409), so a true duplicate cannot be planted there; what can exist, and what a lookup
# by name alone would wrongly merge, is the same name in ANOTHER domain. Plant that, require the by-name
# count to see 2, require the same-domain create to be refused, then remove it.
count_control() { # <label> <pw> <project name> <domain id>
  local label=$1 pw=$2 pname=$3 did=$4 tok odom opid c409 n
  tok=$(ks_token "$pw")
  c409=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "X-Auth-Token: $tok" -H 'Content-Type: application/json' "$KS_LOCAL/projects" -d '{"project":{"name":"'"$pname"'","domain_id":"'"$did"'"}}')
  [ "$c409" = 409 ] && pass "$label-control: Keystone refuses a second project $pname in the same domain (409), so a same-domain duplicate cannot be planted" || fail "$label-control: same-domain duplicate create answered $c409"
  odom=$(curl -fsS -H "X-Auth-Token: $tok" -H 'Content-Type: application/json' -X POST "$KS_LOCAL/domains" -d '{"domain":{"name":"count-control-'"$RANDOM"'"}}' | jq -r .domain.id)
  opid=$(curl -fsS -H "X-Auth-Token: $tok" -H 'Content-Type: application/json' -X POST "$KS_LOCAL/projects" -d '{"project":{"name":"'"$pname"'","domain_id":"'"$odom"'"}}' | jq -r .project.id)
  n=$(curl -fsS -H "X-Auth-Token: $tok" "$KS_LOCAL/projects?name=$pname" | jq '.projects|length')
  [ "$n" = 2 ] && pass "$label-control: the count by name sees a planted duplicate (2) and the single-object check would fail on it" || fail "$label-control: count by name saw $n, not 2"
  curl -fsS -o /dev/null -X PATCH -H "X-Auth-Token: $tok" -H 'Content-Type: application/json' "$KS_LOCAL/domains/$odom" -d '{"domain":{"enabled":false}}'
  curl -fsS -o /dev/null -X DELETE -H "X-Auth-Token: $tok" "$KS_LOCAL/projects/$opid"
  curl -fsS -o /dev/null -X DELETE -H "X-Auth-Token: $tok" "$KS_LOCAL/domains/$odom"
  n=$(curl -fsS -H "X-Auth-Token: $tok" "$KS_LOCAL/projects?name=$pname" | jq '.projects|length')
  [ "$n" = 1 ] && pass "$label-control: planted duplicate removed, one project of that name again" || fail "$label-control: $n projects after cleanup"
}

# The lookups and creates the controller sent for the domain and the project, as Keystone saw them. A lookup
# without domain_id (wrong-domain adoption) and a response that never maps back (no adoption, a second create)
# look different here.
print_requests() {
  echo "--- calls to /v3/domains and /v3/projects (REQ <method> <url> -> <status>), first 60"
  grep '^REQ ' "$KS_DIR/proxy.log" 2>/dev/null | head -60 | sed 's/^/PROOF-REQ /'
  echo "--- lookup URLs (GET with a query) and how often"
  grep '^REQ GET .*?' "$KS_DIR/proxy.log" 2>/dev/null | sed 's/ -> .*//' | sort | uniq -c | sed 's/^/PROOF-LOOKUP /'
}

# Caller attribution. The Keystone-side proxy only sees the auth bridge, never the controller that asked. So
# a pass-through logger (attr-logger.py, run with the bridge's own image) is put behind the bridge Service:
# the Service selector is pointed at it and it forwards to the real bridge pod unchanged. Controllers keep the
# same URL. It logs the calling pod's address; the job maps it to a pod with kubectl, or says it cannot.
attr_install() { # waits for the bridge Service and Running bridge pod, then interposes; run in the background
  local svc sel img bip end=$(( $(date +%s) + 600 ))
  until svc=$(kubectl -n "$NS" get svc -o name 2>/dev/null | grep auth-bri | head -1); [ -n "$svc" ]; do
    [ "$(date +%s)" -lt "$end" ] || { echo "ATTR no bridge service"; return 1; }; sleep 1; done
  sel=$(kubectl -n "$NS" get "$svc" -o json | jq -r '.spec.selector|to_entries|map(.key+"="+.value)|join(",")')
  until bip=$(kubectl -n "$NS" get pod -l "$sel" --field-selector=status.phase=Running -o jsonpath='{.items[0].status.podIP}' 2>/dev/null); [ -n "$bip" ]; do
    [ "$(date +%s)" -lt "$end" ] || { echo "ATTR no running bridge pod"; return 1; }; sleep 1; done
  img=$(kubectl -n "$NS" get pod -l "$sel" -o jsonpath='{.items[0].spec.containers[0].image}')
  kubectl -n "$NS" create configmap attr-logger --from-file=attr-logger.py="$(dirname "${BASH_SOURCE[0]}")/attr-logger.py" >/dev/null
  kubectl -n "$NS" apply -f - >/dev/null <<EOP
apiVersion: v1
kind: Pod
metadata: {name: attr-logger, labels: {app: attr-logger}}
spec:
  containers:
    - name: l
      image: $img
      imagePullPolicy: IfNotPresent
      command: [python3, /a/attr-logger.py]
      env: [{name: TARGET, value: "$bip:8080"}]
      volumeMounts: [{name: a, mountPath: /a}]
  volumes: [{name: a, configMap: {name: attr-logger}}]
EOP
  kubectl -n "$NS" wait --for=condition=Ready pod/attr-logger --timeout=180s >/dev/null
  kubectl -n "$NS" patch "$svc" --type=json -p '[{"op":"replace","path":"/spec/selector","value":{"app":"attr-logger"}}]' >/dev/null
  echo "ATTR interposed in front of $svc (bridge pod $bip, image $img)"
}
# Print every call to /domains and /projects with the pod that sent it. An address that matches no pod is
# printed as caller=unknown(<ip>), never guessed.
print_attributed() {
  kubectl -n "$NS" get pods -o wide 2>&1 | sed 's/^/PROOF-PODS /'
  kubectl get pods -A -o json | jq -r '.items[]|select(.status.podIP)|"\(.status.podIP) \(.metadata.namespace)/\(.metadata.name) labels=\([.metadata.labels//{}|to_entries[]|"\(.key)=\(.value)"]|join(","))"' > "$KS_DIR/pods.map"
  kubectl -n "$NS" logs attr-logger 2>/dev/null | grep '^CALL ' > "$KS_DIR/calls.log" || true
  python3 -c '
import re,sys,time
pods={}
for l in open(sys.argv[1]):
    ip,rest=l.rstrip("\n").split(" ",1); pods[ip]=rest
paths=sys.argv[3]; since=float(sys.argv[4])
for l in open(sys.argv[2]):
    _,t0,t1,ip,m,path,_,st=l.split()
    if not re.match("/("+paths+")",path) or float(t0)<since: continue
    who=pods.get(ip,"caller=unknown(%s)"%ip)
    f=lambda t:time.strftime("%H:%M:%S",time.gmtime(float(t)))+".%03d"%(float(t)%1*1000)
    print("PROOF-REQ-ATTR %s..%s %s %s /v3%s -> %s"%(f(t0),f(t1),who,m,path,st))
' "$KS_DIR/pods.map" "$KS_DIR/calls.log" "${ATTR_PATHS:-domains|projects}" "${ATTR_SINCE:-0}"
}
# The rest-dynamic-controller owners' prediction for the project: the second domains-by-name lookup comes from the
# IdentityProject controller's CREATE path, and that controller sends NO domains-by-name GET between the start
# of its findby GET /projects?name=... and that request's response. Either outcome is a valid result.
check_prediction() {
  python3 -c '
import re,sys
pods={}
for l in open(sys.argv[1]):
    ip,rest=l.rstrip("\n").split(" ",1); pods[ip]=rest
rows=[]
for l in open(sys.argv[2]):
    _,t0,t1,ip,m,path,_,st=l.split()
    rows.append((float(t0),float(t1),ip,m,path,st,pods.get(ip,"caller=unknown(%s)"%ip)))
dom=[r for r in rows if r[3]=="GET" and re.match(r"/domains\?name=",r[4])]
unk=[r for r in dom if r[6].startswith("caller=unknown")]
isproj=lambda r:"-project-controller-" in r[6]
# the project findby is /projects?name=... on the released rest-dynamic-controller and /projects?domain_id=...&name=... once the
# dependent lookup is resolved on the read path (oasgen-provider #1298): both are the project findby
pf=[r for r in rows if isproj(r) and r[3]=="GET" and re.match(r"/projects\?(?:[a-z_]+=[^&\s]+&)*name=",r[4])]
print("PREDICTION-INPUT domains-by-name GETs: %d, unattributed: %d, project-controller findby GETs: %d (with domain_id on the wire: %d)"%(len(dom),len(unk),len(pf),len([r for r in pf if "domain_id=" in r[4]])))
ok=True; why=[]
if unk: ok=False; why.append("some domains-by-name GET has no caller")
if not pf: ok=False; why.append("no project findby from the project controller found")
# The contract: every project-controller findby carries domain_id. (The order of GETs between controllers is not a contract and is not asserted.)
nodom=[f for f in pf if "domain_id=" not in f[4]]
if nodom: ok=False; why.append("%d project findby request(s) without domain_id: %s"%(len(nodom),nodom[0][4]))
for f in pf:
    inside=[r for r in dom if isproj(r) and r[0]>=f[0] and r[0]<=f[1]]
    if inside: ok=False; why.append("project controller sent a domains-by-name GET inside its findby window")
    print("PREDICTION-WINDOW findby %s %.3f..%.3f -> %s ; domains GETs from the same controller inside the window: %d"%(f[4],f[0],f[1],f[5],len(inside)))
print("PREDICTION-HOLDS" if ok else "PREDICTION-FAILS: "+"; ".join(why))
' "$KS_DIR/pods.map" "$KS_DIR/calls.log"
}

# While a delete is wedged: the object's annotations (names and values, none are secrets), conditions and ALL its events,
# and which code branch they point at: A (the latch: latched-absence-* annotations or an AbsenceLatchedWhileCreatePending
# event) or B (the create refused by the deletion guard: a Created Warning saying the resource is being deleted).
wedge_dump() { # <resource, e.g. identitydomains.identity.openstack.krateo.io/federation-domain>
  local r=$1 name=${1##*/} ann ev
  ann=$(kubectl -n "$NS" get "$r" -o json | jq -c '.metadata.annotations//{}')
  echo "WEDGE-ANNOTATIONS $ann"
  echo "WEDGE-CONDITIONS $(kubectl -n "$NS" get "$r" -o json | jq -c '[(.status.conditions//[])[]|{type,status,reason,message:(.message//""|.[0:240])}]')"
  ev=$(kubectl -n "$NS" get events --field-selector "involvedObject.name=$name" -o json | jq -r '.items[]|"\(.type)\t\(.reason)\t\(.message)\t(x\(.count//1))"')
  echo "$ev" | sed 's/^/WEDGE-EVENT /'
  if echo "$ann" | jq -e 'keys|any(test("latched-absence"))' >/dev/null || echo "$ev" | grep -q "AbsenceLatchedWhileCreatePending"; then echo "WEDGE-BRANCH-A: the latch (latched-absence-* annotation or AbsenceLatchedWhileCreatePending event)"
  elif echo "$ev" | grep -P '^Warning\tCreated\t' | grep -qi "being deleted\|deletion"; then echo "WEDGE-BRANCH-B: a Created Warning says the create was refused because the resource is being deleted"
  else echo "WEDGE-BRANCH-UNKNOWN: no latched-absence-* annotation, no AbsenceLatchedWhileCreatePending event, no Created Warning about deletion"; fi
}

# ---------- auth-bridge /_bridge/auth ----------
# The bridge's readiness means "serving"; GET /_bridge/auth is 503 until Keystone accepts the credentials. Reached through
# kubectl proxy so it survives a pod restart.
bridge_proxy_start() {
  [ -f "$KS_DIR/kproxy.pid" ] && kill -0 "$(cat "$KS_DIR/kproxy.pid")" 2>/dev/null && return 0
  nohup kubectl proxy --port 18001 >"$KS_DIR/kproxy.log" 2>&1 & echo $! > "$KS_DIR/kproxy.pid"; sleep 2
}
bridge_auth_code() { # prints the HTTP status of GET /_bridge/auth ("000" when unreachable)
  local svc; svc=$(kubectl -n "$NS" get svc -o name 2>/dev/null | grep -m1 'auth-bri' | sed 's#service/##')
  [ -n "$svc" ] || { echo 000; return; }
  curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://127.0.0.1:18001/api/v1/namespaces/$NS/services/$svc:8080/proxy/_bridge/auth" || true
}
bridge_auth_wait() { # <seconds>: wait for 200, logging BRIDGE-AUTH <code> <elapsed>s on every poll
  bridge_proxy_start
  local t0=$SECONDS end=$(( SECONDS + $1 )) c
  while :; do
    c=$(bridge_auth_code); echo "BRIDGE-AUTH $c $((SECONDS-t0))s"
    [ "$c" = 200 ] && return 0
    [ $SECONDS -lt $end ] || return 1
    sleep 5
  done
}
bridge_auth_watch_start() { # background poller, one line per change, kept for bridge_diag
  bridge_proxy_start
  ( last=''; while :; do c=$(bridge_auth_code); [ "$c" != "$last" ] && { { echo "BRIDGE-AUTH-TRANSITION $(date -u +%T) code=$c"; bridge_snapshot; bridge_logs; } >> "$KS_DIR/bridge-auth.log" 2>&1; last=$c; }; sleep 3; done ) >/dev/null 2>&1 &
  echo $! > "$KS_DIR/bridge-watch.pid"
}

# Every generated controller's full log with timestamps, and what the two error wrappers and PendingReferent count to, with the
# first timestamp of each, per controller. CLOG lines are the raw log, CWRAP lines the counts.
controller_logs_dump() {
  echo "BRIDGE-AT-END"; bridge_snapshot; bridge_logs
  echo "--- bridge /_bridge/auth transitions:"; cat "$KS_DIR/bridge-auth.log" 2>/dev/null || true
  local d name f
  mkdir -p "$KS_DIR/clogs"
  for d in $(kubectl -n "$NS" get deploy -o name 2>/dev/null | grep -i 'controller'); do
    name=${d#*/}; f="$KS_DIR/clogs/$name.log"
    kubectl -n "$NS" logs "$d" --timestamps --all-containers=true --tail=-1 > "$f" 2>&1 || true
    sed "s|^|CLOG $name |" "$f" | cut -c1-600
    local w1 w2 w3 c4
    w1=$(grep -c 'resolving request fields for' "$f" || true); w2=$(grep -c 'running dependent lookups:' "$f" || true)
    w3=$(grep -c 'PendingReferent' "$f" || true); c4=$(grep -ci 'creat' "$f" || true)
    echo "CWRAP $name resolving-request-fields-for=$w1 (first: $(grep -m1 'resolving request fields for' "$f" | cut -c1-30)) running-dependent-lookups=$w2 (first: $(grep -m1 'running dependent lookups:' "$f" | cut -c1-30)) PendingReferent=$w3 (first: $(grep -m1 'PendingReferent' "$f" | cut -c1-30)) create-mentions=$c4 (first: $(grep -mi1 'creat' "$f" | cut -c1-200))"
  done
}
