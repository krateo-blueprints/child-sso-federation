# The console link (openstack.console.websso.enabled) on an EXISTING Openstack object, only with openstack.console.websso.reconcile. Set before this
# function runs (a prelude of the Job script): OS_RES (openstacks.<version>.composition.krateo.io), WS_ON (true or false), WS_JSON (the four Horizon
# settings as this chart writes them for the version of the object: a JSON object), WS_URL_OFF (the console.url this chart writes; empty when it writes none, then the address is removed), WS_URL_PREFIX
# (https://<horizon>/auth/switch/, the start of the address an earlier release wrote there).
#   ON  : the four settings under spec.componentValues.horizon.conf.horizon.local_settings.config.raw are set (server-side apply, only when one differs).
#   OFF : console.url goes back to WS_URL_OFF, but only while it still holds an address of ours (it starts with WS_URL_PREFIX); then each of the four
#         settings is removed, but only while it still holds exactly the value this chart writes (anything else is left alone, and said so).
# Nothing of ours in the object and OFF: nothing is written, the resourceVersion stays.
csso_reconcile_websso() {
  _ns=$NS; _nm=openstack; _mgr=child-sso-federation-console-link
  _base=/spec/componentValues/horizon/conf/horizon/local_settings/config/raw
  _cur=$(kubectl -n "$_ns" get "$OS_RES" "$_nm" -o json) || { echo "[console-link] cannot read the Openstack CR $_nm in $_ns" >&2; return 1; }
  if [ "$WS_ON" = true ]; then
    _calc=$(printf '%s' "$_cur" | jq -c --argjson w "$WS_JSON" '
      (.spec.componentValues.horizon.conf.horizon.local_settings.config.raw // {}) as $raw
      | {n: ($w | to_entries | map(select($raw[.key] != .value)) | length),
         obj: ({apiVersion: .apiVersion, kind: .kind, metadata: {name: .metadata.name, namespace: .metadata.namespace}}
               | .spec.componentValues.horizon.conf.horizon.local_settings.config.raw = $w)}') || { echo "[console-link] cannot compute the change" >&2; return 1; }
    if [ "$(printf '%s' "$_calc" | jq -r .n)" = 0 ]; then echo "[console-link] the four Horizon settings are already as wanted, nothing to do"; return 0; fi
    if ! _out=$(printf '%s' "$_calc" | jq -c .obj | kubectl apply --server-side --field-manager="$_mgr" --force-conflicts -f - 2>&1); then
      echo "[console-link] the server refused the apply: $_out" >&2; return 1
    fi
    echo "[console-link] the four Horizon settings were set"
    return 0
  fi
  _url=$(printf '%s' "$_cur" | jq -r '.spec.console.url // ""')
  case "$_url" in
    "$WS_URL_PREFIX"*)
      if _o=$(kubectl -n "$_ns" patch "$OS_RES" "$_nm" --field-manager="$_mgr" --type=json -p "$(jq -nc --arg v "$_url" --arg n "$WS_URL_OFF" '[{op: "test", path: "/spec/console/url", value: $v}] + (if $n == "" then [{op: "remove", path: "/spec/console/url"}] else [{op: "replace", path: "/spec/console/url", value: $n}] end)')" 2>&1)
      then echo "[console-link] console.url is the address this chart writes again"
      else
        case "$_o" in
          *"test failed"*|*"the server rejected our request"*)
            _re=$(kubectl -n "$_ns" get "$OS_RES" "$_nm" -o json 2>/dev/null) && [ -n "$_re" ] || { echo "[console-link] putting console.url back FAILED: the server refused and the object could not be read again: $_o" >&2; return 1; }
            _now=$(printf '%s' "$_re" | jq -r '.spec.console.url // ""')
            if [ "$_now" = "$_url" ]; then echo "[console-link] putting console.url back FAILED: the server refused and the value is still ours: $_o" >&2; return 1; fi
            echo "[console-link] console.url changed while this Job ran: left alone" ;;
          *) echo "[console-link] putting console.url back FAILED: $_o" >&2; return 1 ;;
        esac
      fi ;;
    *) echo "[console-link] console.url is not an address of ours: left alone" ;;
  esac
  for _k in $(printf '%s' "$WS_JSON" | jq -r 'keys[]'); do
    _want=$(printf '%s' "$WS_JSON" | jq -c --arg k "$_k" '.[$k]')
    _have=$(printf '%s' "$_cur" | jq -c --arg k "$_k" '.spec.componentValues.horizon.conf.horizon.local_settings.config.raw[$k] // null')
    if [ "$_have" = null ]; then continue; fi
    if [ "$_have" != "$_want" ]; then echo "[console-link] $_k holds a value this chart did not write: left alone"; continue; fi
    if _o=$(kubectl -n "$_ns" patch "$OS_RES" "$_nm" --field-manager="$_mgr" --type=json -p "$(jq -nc --arg ptr "$_base/$_k" --argjson v "$_want" '[{op: "test", path: $ptr, value: $v}, {op: "remove", path: $ptr}]')" 2>&1)
    then echo "[console-link] $_k removed"
    else
      case "$_o" in
        *"test failed"*|*"the server rejected our request"*)
          _re=$(kubectl -n "$_ns" get "$OS_RES" "$_nm" -o json 2>/dev/null) && [ -n "$_re" ] || { echo "[console-link] removing $_k FAILED: the server refused and the object could not be read again: $_o" >&2; return 1; }
          _now=$(printf '%s' "$_re" | jq -c --arg k "$_k" '.spec.componentValues.horizon.conf.horizon.local_settings.config.raw[$k] // null')
          if [ "$_now" = "$_want" ]; then echo "[console-link] removing $_k FAILED: the server refused and the value is still ours: $_o" >&2; return 1; fi
          echo "[console-link] $_k changed while this Job ran: left alone" ;;
        *) echo "[console-link] removing $_k FAILED: $_o" >&2; return 1 ;;
      esac
    fi
  done
  return 0
}
