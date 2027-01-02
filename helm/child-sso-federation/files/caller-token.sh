# The token the OpenStack providers need. One text, included by the Jobs 10, 73 and 74.
#
# csso_caller_token NAMESPACE SECRET
#   Makes SECRET with a random token (key `token`) when it isn't there; an update writes a new value where one is needed and keeps it from
#   then on. The value is never printed and is in no argument of a command. A Secret that somebody else makes in the same moment is kept. An answer that isn't clear is not taken as "not there": it returns 1 and the Job starts again.
csso_caller_token() {
  if _csso_old=$(kubectl -n "$1" get secret "$2" -o jsonpath='{.data.token}' 2>/tmp/csso-token.err); then
    _csso_old=$(printf '%s' "$_csso_old" | base64 -d) || { echo "[token] Secret $2: the key token can't be decoded" >&2; return 1; }
    case "$_csso_old" in
      ""|proxy-injects-real-token) _csso_why="has a new value" ;;
      *) unset _csso_old; echo "[token] Secret $2: its token stays as it is"; return 0 ;;
    esac
  elif grep -q NotFound /tmp/csso-token.err; then
    _csso_why="made"
  else
    echo "[token] Secret $2 can't be read: $(cat /tmp/csso-token.err)" >&2; return 1
  fi
  _csso_new=$(od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n')
  [ "${#_csso_new}" = 64 ] || { echo "[token] no random value" >&2; return 1; }
  _csso_how="apply --server-side --force-conflicts"; [ "$_csso_why" != made ] || _csso_how=create
  if ! printf 'apiVersion: v1\nkind: Secret\nmetadata: {name: %s, namespace: %s}\ntype: Opaque\nstringData: {token: "%s"}\n' "$2" "$1" "$_csso_new" \
    | kubectl $_csso_how -f - >/dev/null 2>/tmp/csso-token.err; then
    if [ "$_csso_how" = create ] && grep -q AlreadyExists /tmp/csso-token.err; then _csso_why="was made in the same moment: it stays as it is"
    else echo "[token] Secret $2 can't be written: $(cat /tmp/csso-token.err)" >&2; return 1; fi
  fi
  unset _csso_old _csso_new
  echo "[token] Secret $2 $_csso_why"
}
