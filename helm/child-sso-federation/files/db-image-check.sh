# The database image the chart is given against the database that already runs (files/db-image-check.sh, included by the preflight Job).
#
# A CloudNativePG Cluster whose image names a higher PostgreSQL major version than the one it runs starts an offline in-place major
# upgrade by itself; a lower one cannot be applied. So before the Keycloak object carries the image, the Job compares it with the
# existing Cluster's image: the same major version, the same or a newer patch, and the same OS variant when both tags name one (bookworm, trixie...; a running tag with none, like 17.5, is let through with a log line) (PostgreSQL 10 and later: <major>.<minor>, read
# from the tag, the digest is ignored). No Cluster, or no Cluster kind yet, is a database that does not exist: nothing to compare.
#
# csso_db_image_check NAMESPACE CLUSTER TARGET_IMAGE
#   0  nothing to refuse (no Cluster, or the image is acceptable)
#   1  refused: older patch, another major version, a tag that carries no version, or the Cluster cannot be read (never assumed absent)
csso_pg_version() { # prints "<major> <minor>" of an image reference, nothing when its tag carries none
  _csso_t="${1%@*}"; _csso_t="${_csso_t##*:}"
  printf '%s\n' "$_csso_t" | sed -n 's/^\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p'
}
csso_pg_variant() { # prints the OS variant of an image tag (17.12-system-bookworm -> bookworm), nothing when the tag names none (17.5)
  _csso_t="${1%@*}"; _csso_t="${_csso_t##*:}"
  printf '%s\n' "$_csso_t" | sed -e 's/^[0-9][0-9]*\.[0-9][0-9]*//' -e 's/^-system//' -e 's/^-standard//' -e 's/^-minimal//' | sed -n 's/^-\([a-z][a-z0-9]*\)$/\1/p'
}
csso_db_image_check() {
  _csso_ns="$1"; _csso_cl="$2"; _csso_tgt="$3"
  if ! _csso_err=$(kubectl -n "$_csso_ns" get clusters.postgresql.cnpg.io "$_csso_cl" -o name 2>&1 >/dev/null); then
    case "$_csso_err" in
      *NotFound*|*"doesn't have a resource type"*|*"no matches for kind"*|*"could not find the requested resource"*)
        echo "[preflight] no database $_csso_cl yet: nothing to compare the image with"; return 0 ;;
      *) echo "[preflight] REFUSED: the database $_csso_cl could not be read ($(printf '%s' "$_csso_err" | head -n 1)); not changing its image" >&2; return 1 ;;
    esac
  fi
  _csso_run=$(kubectl -n "$_csso_ns" get clusters.postgresql.cnpg.io "$_csso_cl" -o jsonpath='{.spec.imageName}') || _csso_run=""
  if [ -z "$_csso_run" ]; then
    _csso_run=$(kubectl -n "$_csso_ns" get clusters.postgresql.cnpg.io "$_csso_cl" -o jsonpath='{.status.image}') || _csso_run=""
  fi
  [ -n "$_csso_run" ] || { echo "[preflight] REFUSED: the database $_csso_cl reports no image yet; not changing it" >&2; return 1; }
  _csso_rv=$(csso_pg_version "$_csso_run"); _csso_tv=$(csso_pg_version "$_csso_tgt")
  [ -n "$_csso_rv" ] || { echo "[preflight] REFUSED: cannot read the PostgreSQL version from the image the database runs ($_csso_run)" >&2; return 1; }
  [ -n "$_csso_tv" ] || { echo "[preflight] REFUSED: cannot read the PostgreSQL version from keycloakDatabase.imageName ($_csso_tgt)" >&2; return 1; }
  set -- $_csso_rv; _csso_rmaj=$1; _csso_rmin=$2
  set -- $_csso_tv; _csso_tmaj=$1; _csso_tmin=$2
  if [ "$_csso_tmaj" -ne "$_csso_rmaj" ]; then
    echo "[preflight] REFUSED: keycloakDatabase.imageName is PostgreSQL $_csso_tmaj, the database $_csso_cl runs $_csso_rmaj; set it to the image the database runs or a newer patch of $_csso_rmaj" >&2; return 1
  fi
  if [ "$_csso_tmin" -lt "$_csso_rmin" ]; then
    echo "[preflight] REFUSED: keycloakDatabase.imageName is PostgreSQL $_csso_tmaj.$_csso_tmin, older than the $_csso_rmaj.$_csso_rmin the database $_csso_cl runs; set it to $_csso_rmaj.$_csso_rmin or a newer patch" >&2; return 1
  fi
  _csso_ros=$(csso_pg_variant "$_csso_run"); _csso_tos=$(csso_pg_variant "$_csso_tgt")
  if [ -n "$_csso_ros" ] && [ -n "$_csso_tos" ] && [ "$_csso_ros" != "$_csso_tos" ]; then
    echo "[preflight] REFUSED: keycloakDatabase.imageName is built on $_csso_tos, the database $_csso_cl runs an image built on $_csso_ros: another OS variant can change text sorting and damage indexes, so it is a step to take on purpose; set the image of the same variant ($_csso_ros)" >&2; return 1
  fi
  if [ -z "$_csso_ros" ] && [ -z "$_csso_tos" ]; then echo "[preflight] OS variant of neither image known, not compared"
  elif [ -z "$_csso_ros" ]; then echo "[preflight] OS variant of the running image unknown, not compared"
  elif [ -z "$_csso_tos" ]; then echo "[preflight] OS variant of the target image unknown, not compared"; fi
  echo "[preflight] database image accepted: $_csso_tmaj.$_csso_tmin against the running $_csso_rmaj.$_csso_rmin"
}
