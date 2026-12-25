# csso_old_definition_check NAMESPACE RELEASE
#   Runs first in the preflight Job, before it changes anything. Render time looked at the cluster once; this looks again, because something may have
#   changed in between. An "own old definition" is the CompositionDefinition keycloak-operator-blueprint, or one for the chart .../keycloak or
#   .../keycloak-config-kog that carries the Helm release annotation of this release. If an application (Keycloak, KeycloakConfigKog) in this
#   namespace still carries the label krateo.io/composition-definition-name of such a definition, at any version the kind serves, the Job stops.
#   If the applications of a kind can't be read, it stops too: not being able to tell is not the same as none. Returns 0 only when nothing belongs.
csso_old_definition_check() {
  _n=$1; _rel=$2
  # The CRD is read by its name: NotFound is a definite answer (no definition of an earlier release can exist), any other answer is not, and refuses.
  if _crd=$(kubectl get crd compositiondefinitions.core.krateo.io -o name 2>&1); then :
  else
    case "$_crd" in
      *NotFound*) echo "[preflight] the CRD compositiondefinitions.core.krateo.io does not exist: no definition of an earlier release can exist, nothing to check" >&2; return 0 ;;
      *) echo "[preflight] cannot read the CRD compositiondefinitions.core.krateo.io, so it can't tell whether an application still belongs to an earlier definition of this release: $(echo "$_crd" | head -n 1 | cut -c1-200)" >&2; return 1 ;;
    esac
  fi
  _defs=$(kubectl -n "$_n" get compositiondefinitions.core.krateo.io -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.spec.chart.url}{"|"}{.metadata.annotations.meta\.helm\.sh/release-name}{"\n"}{end}' 2>&1) || { echo "[preflight] cannot read the CompositionDefinitions in $_n, so it can't tell whether an application still belongs to an earlier definition of this release: $(echo "$_defs" | head -n 1 | cut -c1-200)" >&2; return 1; }
  for _kind in keycloaks keycloakconfigkogs; do
    _old=""
    for _l in $_defs; do
      _name=${_l%%|*}; _rest=${_l#*|}; _url=${_rest%%|*}; _relname=${_rest#*|}
      case "$_kind:$_url" in
        keycloaks:*/keycloak|keycloakconfigkogs:*/keycloak-config-kog) ;;
        *) continue ;;
      esac
      if { [ "$_kind" = keycloaks ] && [ "$_name" = keycloak-operator-blueprint ]; } || [ "$_relname" = "$_rel" ]; then _old="$_old $_name"; fi
    done
    [ -n "$_old" ] || continue
    _vers=$(kubectl get crd "$_kind.composition.krateo.io" -o jsonpath='{range .spec.versions[?(@.served==true)]}{.name}{"\n"}{end}' 2>/dev/null | grep -v '^vacuum$') || _vers=""
    if [ -z "$_vers" ]; then
      echo "[preflight] the earlier definition(s)$_old of this release still exist and the kind $_kind is served at no version, so it can't tell whether an application still belongs to it. Nothing is changed. Move the application to the platform installer's definition with the selfservice handover step first." >&2
      return 1
    fi
    for _v in $_vers; do
      _apps=$(kubectl -n "$_n" get "$_kind.$_v.composition.krateo.io" -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.labels.krateo\.io/composition-definition-name}{"\n"}{end}' 2>&1) || { echo "[preflight] cannot read $_kind at $_v in $_n, so it can't tell whether an application still belongs to the earlier definition(s)$_old: $(echo "$_apps" | head -n 1 | cut -c1-200)" >&2; return 1; }
      for _a in $_apps; do
        for _o in $_old; do
          if [ "${_a#*|}" = "$_o" ]; then
            echo "[preflight] the $_kind ${_a%%|*} ($_v) still belongs to the definition $_o of an earlier release of this chart. It has to be moved to the platform installer's definition by the selfservice handover step first (the verified copy of the database is taken before anything moves). Nothing is changed." >&2
            return 1
          fi
        done
      done
    done
  done
  return 0
}
