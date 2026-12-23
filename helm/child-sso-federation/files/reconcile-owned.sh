# Keeps an EXISTING Openstack CR in step with the fields this chart declares in it (files/owned-fields.json: a list of {path, value}).
# Used by the Openstack instantiate Job (61) only when openstack.reconcileOwnedFields is true and the CR carries the marker label.
#
#   csso_reconcile_owned on|off OWNED_JSON NAMESPACE NAME
#
# on : server-side apply of an object that holds ONLY the owned paths, as field manager child-sso-federation-owned, with --force-conflicts.
#      Nothing else in the CR is named, so nothing else is touched. Repeating it changes nothing.
# off: each owned path that is present is removed by a JSON patch guarded by a `test` of the declared value: a path whose value is no
#      longer the declared one is somebody else's now and is left alone and said so. The removal goes key by key (never a whole parent map),
#      and a parent map is removed only when it has become empty. No server-side apply without the paths: that would delete a whole map
#      our manager created together with anything somebody else put inside it.
# Every change and every skip is written in words. Needs kubectl and jq.
csso_reconcile_owned() {
  _w=$1; _f=$2; _ns=$3; _nm=$4; _mgr=child-sso-federation-owned
  _cur=$(kubectl -n "$_ns" get openstack "$_nm" -o json) || { echo "[reconcile] cannot read the Openstack CR $_nm in $_ns" >&2; return 1; }
  _rv0=$(printf '%s' "$_cur" | jq -r .metadata.resourceVersion)
  _n=$(jq length "$_f")
  case "$_w" in
    on)
      _i=0; _chg=0
      while [ "$_i" -lt "$_n" ]; do
        _name=$(jq -r ".[$_i].path | .[4:] | map(tostring) | join(\".\")" "$_f")
        _want=$(jq -cS ".[$_i].value" "$_f")
        _have=$(printf '%s' "$_cur" | jq -cS --argjson p "$(jq -cS ".[$_i].path" "$_f")" 'getpath($p)')
        if [ "$_have" = "$_want" ]; then echo "[reconcile] $_name: already $_want, nothing to do"
        elif [ "$_have" = "null" ]; then echo "[reconcile] $_name: absent, will set $_want"; _chg=1
        else echo "[reconcile] $_name: is $_have, will set $_want"; _chg=1; fi
        _i=$((_i + 1))
      done
      _obj=$(printf '%s' "$_cur" | jq -cS --slurpfile o "$_f" '
        reduce $o[0][] as $e ({apiVersion: .apiVersion, kind: .kind, metadata: {name: .metadata.name, namespace: .metadata.namespace}}; setpath($e.path; $e.value))')
      if ! _out=$(printf '%s' "$_obj" | kubectl apply --server-side --field-manager="$_mgr" --force-conflicts -f - 2>&1); then
        echo "[reconcile] the server refused the apply of the owned fields: $_out" >&2; return 1
      fi
      _rv1=$(kubectl -n "$_ns" get openstack "$_nm" -o jsonpath='{.metadata.resourceVersion}')
      if [ "$_rv0" = "$_rv1" ]; then echo "[reconcile] the Openstack CR was not changed (resourceVersion $_rv1)"
      elif [ "$_chg" = 1 ]; then echo "[reconcile] the Openstack CR was changed (resourceVersion $_rv0 -> $_rv1): Keystone will roll one pod and the control plane restarts once"
      else echo "[reconcile] only the record of who owns which field was updated (resourceVersion $_rv0 -> $_rv1); no setting changed, nothing rolls"; fi
      ;;
    off)
      _present=0; _i=0
      while [ "$_i" -lt "$_n" ]; do
        _have=$(printf '%s' "$_cur" | jq -cS --argjson p "$(jq -cS ".[$_i].path" "$_f")" 'getpath($p)')
        [ "$_have" = "null" ] || _present=1
        _i=$((_i + 1))
      done
      if [ "$_present" = 0 ]; then echo "[reconcile] none of the owned fields is present, nothing to remove"; return 0; fi
      # The removal is by guarded JSON patch only. A server-side apply WITHOUT the paths would release them too, but it removes a whole map our manager
      # created, with whatever somebody else put inside it (measured on the real CRD): that is not ours to delete.
      # Each path that is present is removed only when it still is what we declared
      _i=0
      while [ "$_i" -lt "$_n" ]; do
        _p=$(jq -cS ".[$_i].path" "$_f"); _name=$(jq -r ".[$_i].path | .[4:] | map(tostring) | join(\".\")" "$_f")
        _want=$(jq -cS ".[$_i].value" "$_f"); _have=$(printf '%s' "$_cur" | jq -cS --argjson p "$_p" 'getpath($p)')
        if [ "$_have" = "null" ]; then echo "[reconcile] $_name: absent, nothing to remove"
        elif [ "$_have" = "$_want" ]; then
          _ptr=$(printf '%s' "$_p" | jq -r 'map(tostring | gsub("~"; "~0") | gsub("/"; "~1")) | "/" + join("/")')
          if kubectl -n "$_ns" patch openstack "$_nm" --field-manager="$_mgr" --type=json -p "$(jq -nc --arg ptr "$_ptr" --argjson v "$_want" '[{op: "test", path: $ptr, value: $v}, {op: "remove", path: $ptr}]')" >/dev/null 2>&1
          then echo "[reconcile] $_name: removed (it still was $_want)"
          else echo "[reconcile] $_name: NOT removed, the guarded removal was refused (the value changed meanwhile); left alone" >&2; fi
        else echo "[reconcile] $_name: left alone, it is $_have and not the declared $_want (somebody else's now)"; fi
        _i=$((_i + 1))
      done
      # 3. parents the removal emptied, innermost first, each only when empty now
      _cur=$(kubectl -n "$_ns" get openstack "$_nm" -o json) || return 1
      for _pp in 'conf keystone DEFAULT' 'conf keystone oslo_messaging_notifications' 'conf logging loggers' 'conf logging'; do
        _pa=$(printf 'spec componentValues keystone %s' "$_pp" | jq -Rc 'split(" ")')
        if [ "$(printf '%s' "$_cur" | jq -cS --argjson p "$_pa" 'getpath($p)')" = "{}" ]; then
          _ptr=$(printf '%s' "$_pa" | jq -r '"/" + join("/")')
          if kubectl -n "$_ns" patch openstack "$_nm" --field-manager="$_mgr" --type=json -p "[{\"op\":\"test\",\"path\":\"$_ptr\",\"value\":{}},{\"op\":\"remove\",\"path\":\"$_ptr\"}]" >/dev/null 2>&1
          then echo "[reconcile] the map $_pp is empty now and was removed"; _cur=$(kubectl -n "$_ns" get openstack "$_nm" -o json) || return 1
          else echo "[reconcile] the map $_pp is empty but could not be removed; left as it is" >&2; fi
        fi
      done
      _rv1=$(kubectl -n "$_ns" get openstack "$_nm" -o jsonpath='{.metadata.resourceVersion}')
      echo "[reconcile] the Openstack CR was changed (resourceVersion $_rv0 -> $_rv1): Keystone will roll one pod and the control plane restarts once"
      ;;
    *) echo "[reconcile] unknown mode '$_w'" >&2; return 1 ;;
  esac
}
