set -eu
# Takes the tenant OpenStack service user away again after openstack.tenantServiceUser.enabled went from true to false.
# It removes NO network, volume or order. While any is left it removes nothing, names them in the log and waits:
# the provider that deletes them in OpenStack needs the service user. An order that arrives after that is named too, and nothing that it
# needs is taken away before it is gone. Order, each step only after the one before it is done:
#   1. the Jobs of the switched-on state are gone, pods included (they would create again what is removed here);
#   2. no object of the tenant provider groups and no order that uses them is left, in two reads one after the other;
#   3. the RestDefinitions of the two tenant providers, while their bridges and controllers still run. Each one is held as long as an object
#      of its kind exists, so an order of the last moment can still be deleted. The Compositions are told to put nothing back first;
#   4. the two tenant provider Compositions;
#   5. the provider Configurations and the CompositionDefinitions (neutron's stays while the platform instance uses it);
#   6. the Keystone user, only one this chart created;
#   7. the providers' token (and the Secret tenant-kog-token), the clouds Secret and, last, the password Secret (its presence is what makes the chart render this Job).
# Where it stands is in the ConfigMap <STATUS> (state, orders, objects, message) and, while it waits for orders or can't read them, in a Warning
# event of the Job. Both carry numbers; names are only in the log.
# An answer that is neither "there" nor "NotFound" is never read as "gone": the step is repeated. Every step can run again.
# No command below prints a password or a token.
umask 077
W=$(mktemp -d)
trap 'rm -rf "$W"; exit 143' TERM INT
POLL=${CSSO_POLL_SECONDS:-30}
LAST=""; SAME=0
log() { echo "[tenant-removal] $*"; }
# say: log a waiting line when it changes, and every 20th time when it does not
say() { if [ "$*" = "$LAST" ]; then SAME=$((SAME+1)); else SAME=0; fi; LAST="$*"; if [ $((SAME % 20)) -eq 0 ]; then log "$*"; fi; }
# status STATE ORDERS OBJECTS MESSAGE: written when it changes, and every 30 minutes again so that the event is still there (events expire)
SAID=""; SAID_AT=0
status() {
  now=$(date +%s); [ "$*" != "$SAID" ] || [ $((now - SAID_AT)) -ge 1800 ] || return 0
  jq -n --arg s "$1" --arg o "$2" --arg b "$3" --arg m "$4" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{data:{state:$s,orders:$o,objects:$b,message:$m,time:$t}}' > "$W/status.json"
  kubectl -n "$NS" patch configmap "$STATUS" --type merge --patch-file "$W/status.json" >/dev/null 2>"$W/status.err" || { log "the status could not be written: $(head -c 200 "$W/status.err")"; return 0; }
  SAID="$*"; SAID_AT=$now
  case "$1" in waiting-for-orders|orders-unreadable|late-orders) ;; *) return 0 ;; esac
  jq -n --arg n "$NS" --arg j "$JOB" --arg u "$JOB_UID" --arg r "$1" --arg m "$4" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{apiVersion:"v1",kind:"Event",metadata:{generateName:($j+"."),namespace:$n},
    involvedObject:{apiVersion:"batch/v1",kind:"Job",name:$j,namespace:$n,uid:$u},type:"Warning",reason:({"waiting-for-orders":"OrdersLeft","orders-unreadable":"OrdersUnreadable","late-orders":"LateOrders"}[$r]),
    message:$m,source:{component:"tenant-removal"},firstTimestamp:$t,lastTimestamp:$t,count:1}' | kubectl -n "$NS" create -f - >/dev/null 2>"$W/status.err" || log "the event could not be written: $(head -c 200 "$W/status.err")"
}
count() { ORDERS=$(grep -cE '^(openstacknetworks|openstackvolumes) ' "$W/left" || true); OBJECTS=$(( $(wc -l < "$W/left") - ORDERS )); }
pause() { sleep "$POLL" & wait $! || true; }
until_done() { until "$@"; do pause; done; }
# k: kubectl with the output in $W/out. 0 = done, 1 = NotFound, 2 = any other answer
k() {
  if kubectl "$@" > "$W/out" 2> "$W/err"; then return 0; fi
  if grep -q '(NotFound)' "$W/err"; then return 1; fi
  say "no usable answer from the cluster, repeating: $(head -c 300 "$W/err" | tr '\n' ' ')"; return 2
}
# del RESOURCE NAME: delete it in $NS and report whether it is gone. 0 = gone, 1 = not yet
del() {
  rc=0; k -n "$NS" delete "$1" "$2" --wait=false || rc=$?
  case $rc in 1) return 0 ;; 2) return 1 ;; esac
  rc=0; k -n "$NS" get "$1" "$2" -o name || rc=$?
  if [ $rc = 1 ]; then return 0; fi
  if [ $rc = 0 ]; then say "waiting until $1 $2 is gone"; fi
  return 1
}
# del_served RESOURCE.GROUP NAME: del, for a kind that may not exist (no CustomResourceDefinition: no object of it)
del_served() {
  rc=0; k get customresourcedefinitions.apiextensions.k8s.io "$1" -o name || rc=$?
  case $rc in 1) return 0 ;; 2) return 1 ;; esac
  del "$1" "$2"
}
# list GROUP: "<version> <resource>" for every listable resource of an API group, in $W/res. A group that is not served has none.
list() {
  : > "$W/res"; rc=0; k get --raw "/apis/$1" || rc=$?
  case $rc in 1) return 0 ;; 2) return 1 ;; esac
  jq -r '.versions[].version' "$W/out" > "$W/versions" || return 1
  while read -r v; do
    rc=0; k get --raw "/apis/$1/$v" || rc=$?
    case $rc in 1) continue ;; 2) return 1 ;; esac
    jq -r --arg v "$v" '.resources[] | select((.name | contains("/") | not) and ((.verbs // []) | index("list"))) | "\($v) \(.name)"' "$W/out" >> "$W/res" || return 1
  done < "$W/versions"
  # one served version is enough: a list answers every object whatever version it was written in
  awk '!seen[$2]++' "$W/res" > "$W/res1"; mv "$W/res1" "$W/res"
}

jobs_gone() {
  k -n "$NS" get jobs,pods -o json || return 1
  jq -r '.items[] | select(.metadata.name | test("^csso-tenant-(service-user|kogs)-")) | "\(.kind)/\(.metadata.name)"' "$W/out" > "$W/old" || return 1
  [ -s "$W/old" ] || return 0
  say "waiting for the Jobs of the switched-on state to go: $(tr '\n' ' ' < "$W/old")"; return 1
}

# orders: what still needs the providers, one per line in $W/left. 1 = could not be read completely
orders() {
  : > "$W/left"
  for g in "$NG" "$CG"; do
    list "$g" || return 1
    grep -v 'configurations$' "$W/res" > "$W/kinds" || true
    while read -r v r; do
      rc=0; k get --raw "/apis/$g/$v/$r" || rc=$?
      case $rc in 1) continue ;; 2) return 1 ;; esac
      jq -r --arg r "$r" '.items[] | "\($r) \(.metadata.namespace)/\(.metadata.name)"' "$W/out" >> "$W/left" || return 1
    done < "$W/kinds"
  done
  list composition.krateo.io || return 1
  grep -E ' (openstacknetworks|openstackvolumes)$' "$W/res" > "$W/kinds" || true
  while read -r v r; do
    rc=0; k get --raw "/apis/composition.krateo.io/$v/$r" || rc=$?
    case $rc in 1) continue ;; 2) return 1 ;; esac
    # an order that names another provider group does not use the service user; one that names none gets the tenant group by default
    jq -r --arg r "$r" --arg n "$NG" --arg c "$CG" '.items[] | (.spec.kog.resourceGroup // "") as $g | select($g == "" or $g == $n or $g == $c) | "\($r) \(.metadata.namespace)/\(.metadata.name)"' "$W/out" >> "$W/left" || return 1
  done < "$W/kinds"
}
no_orders() {
  for n in 1 2; do
    orders || { status orders-unreadable unknown unknown "The list of network and volume orders can't be read completely. Nothing is removed until it can."; return 1; }
    if [ -s "$W/left" ]; then
      count; status waiting-for-orders "$ORDERS" "$OBJECTS" "$ORDERS network or volume order(s) and $OBJECTS object(s) of the providers still need the service user, and nothing is removed while they are there. Delete the orders; this goes on by itself."
      say "NOTHING REMOVED: $(wc -l < "$W/left" | tr -d ' ') object(s) still need the service user, delete these orders first: $(head -n 20 "$W/left" | tr '\n' ';')"
      return 1
    fi
    if [ "$n" = 1 ]; then pause; fi
  done
}

# hold RESOURCE.GROUP NAME: the platform keeps the Composition's release and can still remove it, but puts nothing back that is missing
hold() {
  rc=0; k get customresourcedefinitions.apiextensions.k8s.io "$1" -o name || rc=$?
  case $rc in 1) return 0 ;; 2) return 1 ;; esac
  rc=0; k -n "$NS" annotate "$1" "$2" krateo.io/management-policy=observe-delete --overwrite || rc=$?
  [ $rc != 2 ]
}
# rds: the RestDefinitions of the two tenant providers in $W/rds. 1 = could not be read
rds() {
  : > "$W/rds"; rc=0; k get --raw "/apis/ogen.krateo.io/v1alpha1/namespaces/$NS/restdefinitions" || rc=$?
  case $rc in 1) return 0 ;; 2) return 1 ;; esac
  jq -r --arg n "$NG" --arg c "$CG" '.items[] | select(.spec.resourceGroup == $n or .spec.resourceGroup == $c) | .metadata.name' "$W/out" > "$W/rds"
}
# fenced: asks, without deleting, for a definition that is not the tenant's. Only when the cluster refuses that by the policy of this chart are
# definitions deleted. Where there is no other definition, there is nothing to protect.
fenced() {
  rc=0; k get --raw "/apis/ogen.krateo.io/v1alpha1/namespaces/$NS/restdefinitions" || rc=$?
  case $rc in 1) return 0 ;; 2) return 1 ;; esac
  other=$(jq -r --arg n "$NG" --arg c "$CG" '[.items[] | select(.spec.resourceGroup != $n and .spec.resourceGroup != $c) | .metadata.name][0] // ""' "$W/out") || return 1
  [ -n "$other" ] || return 0
  if kubectl -n "$NS" delete restdefinitions.ogen.krateo.io "$other" --dry-run=server --wait=false >/dev/null 2>"$W/err"; then
    say "no definition is deleted yet: the policy that protects the other definitions isn't in force"; return 1
  fi
  if grep -q 'deletes only definitions of the two tenant groups' "$W/err"; then return 0; fi
  say "no definition is deleted yet: no usable answer about the policy, repeating: $(head -c 300 "$W/err" | tr '\n' ' ')"; return 1
}
rds_gone() {
  fenced || return 1
  hold openstackneutronoperatorkogs.composition.krateo.io "$NKOG" || return 1
  hold openstackcinderproviderkogs.composition.krateo.io "$CKOG" || return 1
  rds || return 1
  while read -r rd; do rc=0; k -n "$NS" delete restdefinitions.ogen.krateo.io "$rd" --wait=false || rc=$?; [ $rc != 2 ] || return 1; done < "$W/rds"
  rds || return 1
  [ -s "$W/rds" ] || return 0
  if orders && [ -s "$W/left" ]; then
    count; status late-orders "$ORDERS" "$OBJECTS" "$ORDERS order(s) and $OBJECTS object(s) of the providers arrived after the last check. The providers stay until they are gone. Delete the orders; this goes on by itself."
    say "orders arrived after the last check; delete them, this goes on by itself: $(head -n 20 "$W/left" | tr '\n' ';')"
  else say "waiting for the provider definitions to go: $(tr '\n' ' ' < "$W/rds")"; fi
  return 1
}
kogs_gone() {
  del_served openstackneutronoperatorkogs.composition.krateo.io "$NKOG" || return 1
  del_served openstackcinderproviderkogs.composition.krateo.io "$CKOG" || return 1
  rds || return 1
  [ -s "$W/rds" ] || return 0
  rds_gone
}

definitions_gone() {
  for g in "$NG" "$CG"; do
    list "$g" || return 1
    name=$NCFG; [ "$g" = "$NG" ] || name=$CCFG
    grep 'configurations$' "$W/res" > "$W/kinds" || true
    while read -r v r; do del_served "$r.$g" "$name" || return 1; done < "$W/kinds"
  done
  for cd in $DEFINITIONS; do
    # only the definition this release registered: the name is shared with any other install of the same provider
    rc=0; k -n "$NS" get compositiondefinitions.core.krateo.io "$cd" -o json || rc=$?
    case $rc in 1) continue ;; 2) return 1 ;; esac
    owner=$(jq -r '.metadata.annotations["meta.helm.sh/release-name"] // ""' "$W/out") || return 1
    if [ "$owner" != "$RELEASE" ]; then log "CompositionDefinition $cd belongs to another install: left as it is"; continue; fi
    del compositiondefinitions.core.krateo.io "$cd" || return 1
  done
}

# field KEY DEFAULT: one field of the admin Secret read into $W/admin.json
field() { jq -r --arg k "$1" --arg d "$2" '(.data[$k] // "") | if . == "" then $d else @base64d end' "$W/admin.json"; }
# ks METHOD PATH: the answer's body in $W/body, its status code in $CODE ("000" = no answer)
ks() { CODE=$(curl -sS -o "$W/body" -w '%{http_code}' -H @"$W/auth" -X "$1" "$KS$2" 2>/dev/null) || CODE=000; }
user_gone() {
  rc=0; k -n "$NS" get secrets "$ADMIN_SECRET" -o json || rc=$?
  if [ $rc = 2 ]; then return 1; fi
  if [ $rc = 1 ]; then
    rc=0; k -n "$NS" get deployment.apps keystone-api -o name || rc=$?
    if [ $rc = 1 ]; then log "no Keystone in this namespace any more, its users went with it"; return 0; fi
    if [ $rc = 0 ]; then say "Keystone is there but its admin Secret $ADMIN_SECRET is not: waiting"; fi
    return 1
  fi
  mv "$W/out" "$W/admin.json"
  jq -n --arg u "$(field "$K_USER" admin)" --arg d "$(field "$K_UDOM" Default)" --arg p "$(field "$K_PASS" "")" --arg pr "$(field "$K_PROJ" admin)" --arg pd "$(field "$K_PDOM" Default)" \
    '{auth:{identity:{methods:["password"],password:{user:{name:$u,domain:{name:$d},password:$p}}},scope:{project:{name:$pr,domain:{name:$pd}}}}}' > "$W/req.json"
  rm -f "$W/admin.json"
  CODE=$(curl -sS -D "$W/head" -o /dev/null -w '%{http_code}' -X POST "$KS/auth/tokens" -H 'Content-Type: application/json' -d @"$W/req.json" 2>/dev/null) || CODE=000
  rm -f "$W/req.json"
  if [ "$CODE" != 201 ]; then say "Keystone gives no admin token (status $CODE): waiting"; return 1; fi
  printf 'X-Auth-Token: %s\n' "$(tr -d '\r' < "$W/head" | awk 'tolower($1)=="x-subject-token:"{print $2}')" > "$W/auth"; rm -f "$W/head"
  ks GET "/domains?name=$DOMAIN"; [ "$CODE" = 200 ] || { say "Keystone did not list the domain (status $CODE): waiting"; return 1; }
  did=$(jq -r '.domains[0].id // ""' "$W/body") || return 1
  if [ -z "$did" ]; then log "domain $DOMAIN is gone, its users went with it"; return 0; fi
  ks GET "/users?name=$SVC_NAME&domain_id=$did"; [ "$CODE" = 200 ] || { say "Keystone did not list the user (status $CODE): waiting"; return 1; }
  uid=$(jq -r '.users[0].id // ""' "$W/body") || return 1
  if [ -z "$uid" ]; then log "user $SVC_NAME is gone"; return 0; fi
  if [ "$(jq -r '.users[0].description // ""' "$W/body")" != "$USER_DESCRIPTION" ]; then
    log "user $SVC_NAME was not created by this chart: left in Keystone, only the Secrets of this chart are removed"; return 0
  fi
  ks DELETE "/users/$uid"
  case "$CODE" in 204|404) ;; *) say "Keystone did not delete user $SVC_NAME (status $CODE): waiting"; return 1 ;; esac
  log "user $SVC_NAME deleted"
}
secrets_gone() { for s in tenant-kog-token "$TOKEN_SECRET" "$CLOUDS_SECRET" "$PW_SECRET"; do del secrets "$s" || return 1; done; }

status starting unknown unknown "Waiting for the Jobs of the switched-on state to go."
until_done jobs_gone;        log "1/7 no Job of the switched-on state is left"
until_done no_orders;        log "2/7 no order uses the service user"; status removing 0 0 "No order is left. The providers, the user and its Secrets are being removed."
until_done rds_gone;         log "3/7 the definitions of the tenant providers are gone"; status removing 0 0 "The definitions of the tenant providers are gone. The providers, the user and its Secrets are being removed."
until_done kogs_gone;        log "4/7 the tenant providers are gone"
until_done definitions_gone; log "5/7 their Configurations and definitions are gone"
until_done user_gone;        rm -f "$W/auth"; log "6/7 the Keystone user is dealt with"
until_done secrets_gone;     log "7/7 the Secrets are gone"; status done 0 0 "The service user, its Secrets and the tenant providers are removed."
rm -rf "$W"
log "done"
