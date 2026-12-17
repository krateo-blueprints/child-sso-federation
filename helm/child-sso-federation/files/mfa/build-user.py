#!/usr/bin/env python3
import json, os, urllib.parse, urllib.request, urllib.error

def normalize_group_path(name):
    """Return the canonical Keycloak group path for a bare name or a path.
    "x" and "/x" both give "/x"; "/a/b" stays "/a/b". Empty names, empty segments
    ("//") and a bare "/" are refused."""
    p = (name or "").strip()
    if p.endswith("/") and len(p) > 1: p = p.rstrip("/")
    if not p.startswith("/"): p = "/" + p
    segs = p.split("/")[1:]
    if not segs or any(not x for x in segs):
        raise ValueError(f"invalid group path {name!r}")
    return "/" + "/".join(segs)

def _by_path(call, path):
    enc = "/".join(urllib.parse.quote(x, safe="") for x in path.split("/")[1:])
    s, b, _ = call("GET", f"/group-by-path/{enc}")
    return b["id"] if s == 200 and isinstance(b, dict) and b.get("id") else None

def resolve_group(call, name):
    """Resolve the group by PATH (GET /group-by-path), creating it when missing.
    A missing top-level group is created, as before. A missing nested group is created
    only when its parent exists; otherwise this raises, naming the parent."""
    path = normalize_group_path(name)
    gid = _by_path(call, path)
    if gid: return gid
    parent, _, leaf = path.rpartition("/")
    if parent:
        pid = _by_path(call, parent)
        if not pid:
            raise SystemExit(f"parent group {parent} of {path} does not exist; create it first (only top-level groups are created automatically)")
        s, b, loc = call("POST", f"/groups/{pid}/children", {"name": leaf})
    else:
        s, b, loc = call("POST", "/groups", {"name": leaf})
    print(f"create group {path} -> {s}")
    if s >= 300 or not loc: raise SystemExit(f"cannot create group {path}: {s} {b}")
    return loc.rstrip("/").split("/")[-1]

def main():
    BASE=os.environ["KC_BASE"].rstrip("/"); REALM=os.environ.get("REALM","krateo")
    TOKEN=os.environ["ADMIN_TOKEN"]; PW=os.environ["KC_PASS"]; TOTP=os.environ["TOTP_SECRET"]
    # No fallbacks: the user and group are run-specific inputs; fail loudly if absent.
    USER=os.environ.get("KC_USER",""); GROUP=os.environ.get("GROUP_NAME","")
    if not USER or not GROUP: raise SystemExit("KC_USER and GROUP_NAME are required (mfa.username, mfa.adminGroup)")
    EMAIL=os.environ.get("KC_EMAIL",""); FIRST=os.environ.get("KC_FIRST_NAME","") or USER; LAST=os.environ.get("KC_LAST_NAME","") or USER
    R=f"{BASE}/admin/realms/{REALM}"; H={"Authorization":f"Bearer {TOKEN}","Content-Type":"application/json"}
    def call(m,p,b=None):
        url=p if p.startswith("http") else R+p
        data=json.dumps(b).encode() if b is not None else None
        req=urllib.request.Request(url,data=data,headers=H,method=m)
        try:
            with urllib.request.urlopen(req) as r:
                raw=r.read(); return r.status,(json.loads(raw) if raw.strip() else None),r.headers.get("Location")
        except urllib.error.HTTPError as e:
            return e.code,e.read().decode(),None

    # --- group (by path; a bare name is the top-level group of that name) ---
    gid=resolve_group(call,GROUP)
    print("group id:",gid)

    # --- user (create if missing) ---
    s,users,_=call("GET",f"/users?username={USER}&exact=true")
    uid=users[0]["id"] if isinstance(users,list) and users else None
    if not uid:
        s,b,loc=call("POST","/users",dict({"username":USER,"enabled":True,"firstName":FIRST,"lastName":LAST},
            **({"email":EMAIL,"emailVerified":True} if EMAIL else {}))); print(f"create user {USER} -> {s}")
        if s>=300: raise SystemExit(b)
        uid=loc.rstrip("/").split("/")[-1]
    print("user id:",uid)

    # --- this script is the SINGLE owner of the tenant's credentials ---
    #
    # 0.1.19 handed ownership to the KeycloakUser CR (child-sso-identity) on the premise that
    # the CR would write both credentials in one request. That premise is false: the KOG
    # silently ignored `credentials[]` entirely (keycloak-provider-kog#15), so the
    # user was created with NO password and NO OTP and every login failed. Ownership is back
    # here, because this is the writer that demonstrably works. Fixed in keycloak-config-kog 0.4.5,
    # but this chart pins 0.4.3, and a fixed KOG re-sends the password on every update of the user.
    #
    # The one-writer rule still holds and still matters: a PUT /users/{id} carrying
    # `credentials:[...]` REPLACES the entire credential array, so two writers wipe each other.
    # child-sso-identity therefore declares its credential block only when
    # `credentialsOwnedByCR=true`, which stays false.
    #
    # Order is load-bearing: OTP FIRST via PUT (which replaces the array), then the password via
    # /reset-password, which ADDS a password credential WITHOUT touching the OTP. Reversing these
    # two silently drops the OTP. requiredActions is cleared so no pending CONFIGURE_TOTP or
    # UPDATE_PASSWORD screen blocks the unattended login path.
    cred={"type":"otp","userLabel":"stepup-totp",
          "secretData":json.dumps({"value":TOTP}),
          "credentialData":json.dumps({"subType":"totp","digits":6,"period":30,"algorithm":"HmacSHA1"})}
    s,creds,_=call("GET",f"/users/{uid}/credentials")
    if isinstance(creds,list):
        for c in creds:
            if c["type"]=="otp": call("DELETE",f"/users/{uid}/credentials/{c['id']}")
    s,b,_=call("PUT",f"/users/{uid}",{"credentials":[cred],"requiredActions":[]})
    print(f"enrol OTP -> {s}")

    s,b,_=call("PUT",f"/users/{uid}/reset-password",{"type":"password","value":PW,"temporary":False})
    print(f"set password -> {s}")

    # --- group membership ---
    s,b,_=call("PUT",f"/users/{uid}/groups/{gid}")
    print(f"add to group -> {s}")

    # --- report ---
    s,creds,_=call("GET",f"/users/{uid}/credentials")
    print("credential types:",[c["type"] for c in creds] if isinstance(creds,list) else creds)
    s,mg,_=call("GET",f"/users/{uid}/groups")
    print("groups:",[g["path"] for g in mg] if isinstance(mg,list) else mg)

if __name__ == "__main__":
    main()
