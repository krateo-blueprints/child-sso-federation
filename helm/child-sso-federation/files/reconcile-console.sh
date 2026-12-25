# The console's second factor (openstack.consoleRequiresAcr) on an EXISTING Openstack CR, only with openstack.reconcileConsole. Two fields, set or put back:
#   1. spec.componentValues.keystone.conf.wsgi_keystone: ONE text (Keystone's Apache site). It is never replaced by a text of this chart: in the two
#      browser locations (a path with /websso) the ONE active `Require` line is changed in the text the object holds now, `Require valid-user` <-> `Require
#      claim acr:<level>`. So emptying the level gives back exactly the text the object had before (every other character untouched). A comment line
#      (first character after blanks is #) does not count. The redirect_uri location is never touched.
#      A location is judged as a whole (Apache reads several Require lines in one block as OR). The check is "exactly two such locations, each with exactly ONE active Require line, and it is the claim
#      with the wanted level". Anything else is an error, never a silent skip.
#   2. spec.componentValues.horizon.conf.horizon.local_settings.config.raw.AUTHENTICATION_PLUGINS: set to the token plugin only; removed again
#      only when it still holds exactly that value (a value somebody else put there is left alone, and said so).
# Own field manager (not the one of reconcile-owned.sh): a server-side apply drops what the SAME manager applied before and leaves out now, so two
# steps sharing a manager would remove each other's fields. The removals of an emptied level come BEFORE the apply, for the same reason.
# The object is always addressed by the resource the caller names (the 4th argument, openstacks.<version>.composition.krateo.io), never by the short
# name: on a cluster that serves several versions the short name may answer in an older one.
# LEVEL empty and nothing of ours in the object: nothing is written, the resourceVersion stays.
csso_reconcile_console() {
  _lvl=$1; _ns=$2; _nm=$3; _res=${4:-openstack}; _mgr=child-sso-federation-console
  _tok='["openstack_auth.plugin.token.TokenPlugin"]'
  _cur=$(kubectl -n "$_ns" get "$_res" "$_nm" -o json) || { echo "[console] cannot read the Openstack CR $_nm in $_ns" >&2; return 1; }
  _rv0=$(printf '%s' "$_cur" | jq -r .metadata.resourceVersion)
  _have_pl=$(printf '%s' "$_cur" | jq -cS '.spec.componentValues.horizon.conf.horizon.local_settings.config.raw.AUTHENTICATION_PLUGINS // null')
  # Everything is computed INSIDE jq on the object read just now, so the text keeps every character, a trailing newline included.
  _calc=$(printf '%s' "$_cur" | jq -c --arg l "$_lvl" --argjson tok "$_tok" '
    def blocks: [match("(?s)<Location(?:Match)?\\s+(?:~\\s+)?\"[^\"]*websso[^\"]*\"\\s*>(.*?)</Location(?:Match)?>"; "g") | .captures[0].string];
    def active: split("\n") | map(select(test("^\\s*#") | not) | select(test("^\\s*Require\\s"))) | map(sub("^\\s*Require\\s+"; "") | sub("\\s+$"; ""));
    def levelOf: blocks as $b | if ($b | length) == 2 then ([$b[] | active]) as $a
        | if all($a[]; length == 1) then ($a | map(.[0])) as $r
          | if ($r | unique | length) == 1 and ($r[0] | test("^claim\\s+acr:[A-Za-z0-9._-]+$")) then ($r[0] | sub("^claim\\s+acr:"; "")) else null end
          else null end
        else null end;
    def lines(f): split("\n") | map(if test("^\\s*#") then . else f end) | join("\n");
    (.spec.componentValues.keystone.conf.wsgi_keystone // "") as $h
    | (.spec.console.requiresAcr // "") as $cur
    | (if $h == "" then ""
       elif $l == "" then ($h | gsub("(?s)(?<o><Location(?:Match)?\\s+(?:~\\s+)?\"[^\"]*websso[^\"]*\"\\s*>)(?<b>.*?)(?<c></Location(?:Match)?>)";
              .o + (.b | lines(sub("^(?<i>\\s*)Require\\s+claim\\s+acr:\\S+\\s*$"; "\(.i)Require valid-user"))) + .c))
       else ($h | gsub("(?s)(?<o><Location(?:Match)?\\s+(?:~\\s+)?\"[^\"]*websso[^\"]*\"\\s*>)(?<b>.*?)(?<c></Location(?:Match)?>)";
              .o + (.b | lines(sub("^(?<i>\\s*)Require\\s+(valid-user|claim\\s+acr:\\S+)\\s*$"; "\(.i)Require claim acr:" + $l))) + .c)) end) as $w
    | {hasText: ($h != ""), changed: ($h != $w), settingChanged: ($cur != $l), cur: $cur, got: ($w | levelOf), had: ($h | levelOf),
       obj: ({apiVersion: .apiVersion, kind: .kind, metadata: {name: .metadata.name, namespace: .metadata.namespace}}
             | (if $h != "" then .spec.componentValues.keystone.conf.wsgi_keystone = $w else . end)
             | (if $l != "" then .spec.componentValues.horizon.conf.horizon.local_settings.config.raw.AUTHENTICATION_PLUGINS = $tok else . end)
             | (if $l != "" then .spec.console.requiresAcr = $l else . end))}') || { echo "[console] cannot compute the change" >&2; return 1; }
  _sc=$(printf '%s' "$_calc" | jq -r .settingChanged); _scur=$(printf '%s' "$_calc" | jq -r .cur)
  _has=$(printf '%s' "$_calc" | jq -r .hasText); _ch=$(printf '%s' "$_calc" | jq -r .changed); _got=$(printf '%s' "$_calc" | jq -r '.got // ""')
  if [ "$_has" != true ]; then
    if [ -n "$_lvl" ]; then echo "[console] the Openstack CR holds no wsgi_keystone text (spec.componentValues.keystone.conf.wsgi_keystone): the level $_lvl was NOT applied" >&2; return 1; fi
    echo "[console] the Openstack CR holds no wsgi_keystone text and no level is wanted: nothing to do"
  elif [ -n "$_lvl" ] && [ "$_got" != "$_lvl" ]; then
    echo "[console] after the change the Keystone text does not ask for $_lvl in exactly two browser locations with exactly one active Require line each: NOT applied; the text is not the one this chart writes" >&2; return 1
  fi
  _chg=0; _wrote=0
  if [ "$_has" = true ] && [ "$_ch" = true ]; then
    _chg=1
    if [ -n "$_lvl" ]; then echo "[console] wsgi_keystone: the two browser locations will ask for acr:$_lvl"; else echo "[console] wsgi_keystone: the two browser locations go back to Require valid-user"; fi
  elif [ "$_has" = true ]; then echo "[console] wsgi_keystone: already as wanted, nothing to do"; fi
  if [ "$_sc" = true ] && [ -n "$_lvl" ]; then _chg=1; echo "[console] spec.console.requiresAcr: will be \"$_lvl\""; fi
  if [ -n "$_lvl" ]; then
    if [ "$_have_pl" = "$_tok" ]; then echo "[console] AUTHENTICATION_PLUGINS: already the token plugin only, nothing to do"
    else _chg=1; echo "[console] AUTHENTICATION_PLUGINS: is $_have_pl, will be $_tok"; fi
  fi
  if [ -z "$_lvl" ] && [ -n "$_scur" ]; then
    _sp='/spec/console/requiresAcr'
    if _o=$(kubectl -n "$_ns" patch "$_res" "$_nm" --field-manager="$_mgr" --type=json -p "$(jq -nc --arg ptr "$_sp" --arg v "$_scur" '[{op: "test", path: $ptr, value: $v}, {op: "remove", path: $ptr}]')" 2>&1)
    then echo "[console] spec.console.requiresAcr: removed (it held $_scur)"; _wrote=1
    else
      case "$_o" in
        *"test failed"*|*"the server rejected our request"*)
          _re=$(kubectl -n "$_ns" get "$_res" "$_nm" -o json 2>/dev/null) && [ -n "$_re" ] || { echo "[console] removing spec.console.requiresAcr FAILED: the server refused and the object could not be read again: $_o" >&2; return 1; }
          _now=$(printf '%s' "$_re" | jq -r '.spec.console.requiresAcr // ""')
          if [ "$_now" = "$_scur" ]; then echo "[console] removing spec.console.requiresAcr FAILED: the server refused and the value is still ours: $_o" >&2; return 1; fi
          echo "[console] spec.console.requiresAcr: left alone, the value changed while the Job ran" ;;
        *) echo "[console] removing spec.console.requiresAcr FAILED: $_o" >&2; return 1 ;;
      esac
    fi
  fi
  if [ -z "$_lvl" ] && [ "$_have_pl" != "null" ]; then
    if [ "$_have_pl" = "$_tok" ]; then
      _ptr='/spec/componentValues/horizon/conf/horizon/local_settings/config/raw/AUTHENTICATION_PLUGINS'
      if _o=$(kubectl -n "$_ns" patch "$_res" "$_nm" --field-manager="$_mgr" --type=json -p "$(jq -nc --arg ptr "$_ptr" --argjson v "$_tok" '[{op: "test", path: $ptr, value: $v}, {op: "remove", path: $ptr}]')" 2>&1)
      then echo "[console] AUTHENTICATION_PLUGINS: removed (it still was the token plugin only)"; _wrote=1
      else
        case "$_o" in
          *"test failed"*|*"the server rejected our request"*)
            _re=$(kubectl -n "$_ns" get "$_res" "$_nm" -o json 2>/dev/null) && [ -n "$_re" ] || { echo "[console] removing AUTHENTICATION_PLUGINS FAILED: the server refused and the object could not be read again: $_o" >&2; return 1; }
            _now=$(printf '%s' "$_re" | jq -cS '.spec.componentValues.horizon.conf.horizon.local_settings.config.raw.AUTHENTICATION_PLUGINS // null')
            if [ "$_now" = "$_tok" ]; then echo "[console] removing AUTHENTICATION_PLUGINS FAILED, the server refused and the value is still the token plugin only: $_o" >&2; return 1; fi
            echo "[console] AUTHENTICATION_PLUGINS: left alone, the value changed while the Job ran" ;;
          *) echo "[console] removing AUTHENTICATION_PLUGINS FAILED, Horizon still accepts only the token: $_o" >&2; return 1 ;;
        esac
      fi
    else echo "[console] AUTHENTICATION_PLUGINS: left alone, it is $_have_pl and not the token plugin only (somebody else's)"; fi
  fi
  if [ "$_chg" = 1 ]; then
    if ! _out=$(printf '%s' "$_calc" | jq -c .obj | kubectl apply --server-side --field-manager="$_mgr" --force-conflicts -f - 2>&1); then
      echo "[console] the server refused the apply: $_out" >&2; return 1
    fi
  fi
  _rv1=$(kubectl -n "$_ns" get "$_res" "$_nm" -o jsonpath='{.metadata.resourceVersion}')
  if [ "$_chg" != 1 ] && [ "$_wrote" != 1 ]; then echo "[console] nothing to change: this step changed nothing (the object's resourceVersion is $_rv1; a controller may move it by itself)"
  else echo "[console] the Openstack CR was changed (resourceVersion $_rv0 -> $_rv1): Keystone and Horizon restart once; open Horizon sessions survive it and end with their Keystone token or when the session at the identity provider is ended"; fi
}
