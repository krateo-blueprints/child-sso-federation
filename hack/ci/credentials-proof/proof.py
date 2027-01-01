#!/usr/bin/env python3
"""The cases of run.sh: proof.py setup | member | default | older. Prints one PASS/FAIL line per case, exits 1 if one failed. No credential is printed.

setup    the identities: a tenant project whose members and administrators get their role through a group, as the sign-in does it, and Heat's own
member   Keystone with openstack.memberLastingCredentials true: the member creates every kind
default  the same Keystone with the chart's default
older    the same again with the sign-in methods an older Openstack object has: no application_credential
"""
import base64, datetime, hashlib, hmac, json, os, subprocess, sys, time
import urllib.parse as up
import requests

KS, HEAT = "http://keystone:5000/v3", "http://heat-api:8004/v1"
PW = {"admin": os.environ["ADMIN_PASSWORD"], "mia": os.environ["USER_PASSWORD"], "ada": os.environ["USER_PASSWORD"]}
SERVICE_PW = os.environ["SERVICE_PASSWORD"]
STATE = os.environ["STATE"]
END = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=2)).strftime("%Y-%m-%dT%H:%M:%S.000000Z")
failed = 0


def result(ok, text):
    global failed
    failed += not ok
    print(("PASS  " if ok else "FAIL  ") + text, flush=True)


def token(user, project="tenant-project", domain="keycloak"):
    r = requests.post(KS + "/auth/tokens", timeout=30, json={"auth": {"identity": {"methods": ["password"], "password": {"user": {
        "name": user, "domain": {"name": domain}, "password": PW[user]}}}, "scope": {"project": {"name": project, "domain": {"name": domain}}}}})
    r.raise_for_status()
    return r.headers["X-Subject-Token"]


def root():
    return token("admin", "admin", "Default")


def call(method, path, tok, body=None, base=KS):
    return requests.request(method, base + path, headers={"X-Auth-Token": tok}, json=body, timeout=60)


def must(method, path, tok, body=None, base=KS):
    r = call(method, path, tok, body, base)
    assert r.status_code < 300, "%s %s: %s %s" % (method, path, r.status_code, r.text[:300])
    return r.json() if r.content else None


def setup():
    t = root()
    def domain(n): return must("POST", "/domains", t, {"domain": {"name": n}})["domain"]["id"]
    def project(n, d): return must("POST", "/projects", t, {"project": {"name": n, "domain_id": d}})["project"]["id"]
    def user(n, d, pw): return must("POST", "/users", t, {"user": {"name": n, "domain_id": d, "password": pw}})["user"]["id"]
    role = {r["name"]: r["id"] for r in must("GET", "/roles", t)["roles"]}
    must("POST", "/roles", t, {"role": {"name": "heat_stack_user"}})
    dom = domain("keycloak"); proj = project("tenant-project", dom)
    ids = {"project": proj}
    for person, group, r in (("mia", "own-member", "member"), ("ada", "own-admin", "admin")):
        ids[person] = user(person, dom, PW[person])
        g = must("POST", "/groups", t, {"group": {"name": group, "domain_id": dom}})["group"]["id"]
        must("PUT", "/groups/%s/users/%s" % (g, ids[person]), t)
        must("PUT", "/projects/%s/groups/%s/roles/%s" % (proj, g, role[r]), t)
    # Heat's identities, as the blueprint's Heat chart creates them (endpoints.identity.auth)
    sdom = domain("service"); sproj = project("service", sdom)
    for n in ("heat", "heat-trust"):
        must("PUT", "/projects/%s/users/%s/roles/%s" % (sproj, user(n, sdom, SERVICE_PW), role["admin"]), t)
    hdom = domain("heat")
    must("PUT", "/domains/%s/users/%s/roles/%s" % (hdom, user("heat-domain", hdom, SERVICE_PW), role["admin"]), t)
    for typ, url in (("orchestration", "http://heat-api:8004/v1/%(tenant_id)s"), ("cloudformation", "http://heat-cfn:8000/v1")):
        s = must("POST", "/services", t, {"service": {"type": typ, "name": typ}})["service"]["id"]
        for i in ("public", "internal", "admin"):
            must("POST", "/endpoints", t, {"endpoint": {"service_id": s, "interface": i, "url": url, "region_id": "RegionOne"}})
    save({"ids": ids})
    print("identities created")


def save(s):
    with open(os.open(STATE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump(s, f)


def attempts(tok, uid, proj):
    """Every kind, without and with an end date. Only an application credential has an end date in Keystone's API; for the two others the field is
    sent all the same, so that a request with it is measured too."""
    out = {}
    for end in (False, True):
        w = "with an end date" if end else "without an end date"
        x = {"expires_at": END} if end else {}
        out["application, " + w] = call("POST", "/users/%s/application_credentials" % uid, tok, {"application_credential": dict(x, name="c" + os.urandom(4).hex())})
        out["EC2, " + w] = call("POST", "/users/%s/credentials/OS-EC2" % uid, tok, dict(x, tenant_id=proj))
        out["general, " + w] = call("POST", "/credentials", tok, {"credential": dict(x, user_id=uid, type="cert", project_id=proj, blob="proof-" + os.urandom(4).hex())})
    return out


def codes(a):
    return {k: r.status_code for k, r in a.items()}


def refused(a):
    """Every attempt got Keystone's own refusal of this action, not some other error."""
    return all(r.status_code == 403 and "not authorized to perform the requested action" in r.text and "credential" in r.text for r in a.values())


def ec2_path(ec2):
    return "/credentials/" + hashlib.sha256(ec2["access"].encode()).hexdigest()   # the id Keystone gives an EC2 credential


def changes(tok, s):
    """Replace the content of an existing general credential, and the secret of an existing EC2 credential."""
    return {"general": call("PATCH", "/credentials/" + s["general"], tok, {"credential": {"blob": "changed"}}),
            "EC2": call("PATCH", ec2_path(s["ec2"]), tok, {"credential": {"blob": json.dumps({"access": s["ec2"]["access"], "secret": "f" * 32})}})}


def app_signin(ac):
    return requests.post(KS + "/auth/tokens", timeout=30, json={"auth": {"identity": {"methods": ["application_credential"],
        "application_credential": {"id": ac["id"], "secret": ac["secret"]}}}})


def app_login(ac):
    return app_signin(ac).status_code


def ec2_login(ec2, tok=None):
    """A request signed with the EC2 secret, checked by Keystone as a service does it (or for the holder of another token)."""
    p = {"SignatureVersion": "2", "SignatureMethod": "HmacSHA256", "AWSAccessKeyId": ec2["access"],
         "Timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
    q = "&".join("%s=%s" % (up.quote(k, safe=""), up.quote(p[k], safe="-_~")) for k in sorted(p))
    sig = base64.b64encode(hmac.new(ec2["secret"].encode(), ("GET\nproof.test\n/\n" + q).encode(), hashlib.sha256).digest()).decode()
    return call("POST", "/ec2tokens", tok or root(), {"credentials": {"access": ec2["access"], "signature": sig, "host": "proof.test", "verb": "GET", "path": "/", "params": p}})


def listed(tok, uid):
    return {"application": sorted(c["id"] for c in must("GET", "/users/%s/application_credentials" % uid, tok)["application_credentials"]),
            "EC2": sorted(c["access"] for c in must("GET", "/users/%s/credentials/OS-EC2" % uid, tok)["credentials"]),
            "general": sorted(c["id"] for c in must("GET", "/credentials?user_id=%s&type=cert" % uid, tok)["credentials"])}


def rows(uid):
    """The member's rows in Keystone's database, as one checksum and a count."""
    q = ("select * from application_credential where user_id='{0}' order by id; select * from credential where user_id='{0}' order by id; "
         "select r.* from application_credential_role r join application_credential a on a.internal_id=r.application_credential_id where a.user_id='{0}' order by 1,2;").format(uid)
    o = subprocess.run(["docker", "exec", "-e", "MYSQL_PWD", "mariadb", "mariadb", "-N", "-uroot", "keystone", "-e", q], capture_output=True,
                       env=dict(os.environ, MYSQL_PWD=os.environ["DB_PASSWORD"]))
    assert o.returncode == 0, o.stderr.decode()[:300]
    return [hashlib.sha256(o.stdout).hexdigest(), len(o.stdout.splitlines())]


TEMPLATE = {"heat_template_version": "2018-08-31", "resources": {
    "group": {"type": "OS::Heat::AutoScalingGroup", "properties": {"min_size": 1, "desired_capacity": 1, "max_size": 5, "cooldown": 1, "resource": {"type": "OS::Heat::RandomString"}}},
    "up": {"type": "OS::Heat::ScalingPolicy", "properties": {"adjustment_type": "change_in_capacity", "auto_scaling_group_id": {"get_resource": "group"}, "scaling_adjustment": 1, "cooldown": 1}}},
    "outputs": {"url": {"value": {"get_attr": ["up", "alarm_url"]}}, "size": {"value": {"get_attr": ["group", "current_size"]}}}}


def trusts(uid):
    return {t["id"]: t for t in must("GET", "/OS-TRUST/trusts?trustor_user_id=" + uid, token("mia"))["trusts"]}


def outputs(stack):
    s = must("GET", stack, token("mia"), base=HEAT)["stack"]
    return s["stack_status"], {o["output_key"]: o.get("output_value") for o in s.get("outputs", [])}, s.get("stack_status_reason", "")


def create_stack(name, ids):
    """The member creates a stack that scales by itself. Returns its path and the trust Heat got for it."""
    before = trusts(ids["mia"])
    s = must("POST", "/%s/stacks" % ids["project"], token("mia"), {"stack_name": name, "template": TEMPLATE, "timeout_mins": 5}, base=HEAT)["stack"]
    path = "/%s/stacks/%s/%s" % (ids["project"], name, s["id"])
    for _ in range(60):
        status, out, why = outputs(path)
        if status != "CREATE_IN_PROGRESS":
            break
        time.sleep(2)
    new = [t for i, t in trusts(ids["mia"]).items() if i not in before]
    ok = status == "CREATE_COMPLETE" and len(new) == 1 and int(out["size"]) == 1
    result(ok, "the member's stack '%s': %s, size %s, trusts Heat got from the member: %d %s" % (name, status, out.get("size"), len(new), "" if ok else why))
    return path, (new[0]["id"] if new else None)


def scale(path, want, timeout=40):
    """Call the address an alarm calls: signed for a user of Heat's own domain that has no role in the project, so Heat can act only through the
    owner's trust. Returns the size before, the answer and the size after."""
    time.sleep(3)   # longer than the cooldown of the group and the policy
    _, out, _ = outputs(path)
    a = int(out["size"])
    r = requests.post(out["url"], timeout=60)
    for _ in range(timeout // 2):
        b = int(outputs(path)[1]["size"])
        if b == want(a):
            break
        time.sleep(2)
    return a, r.status_code, b


def scales(path, what):
    a, code, b = scale(path, lambda n: n + 1)
    result(b == a + 1, "%s: an alarm's call (HTTP %s) grows the group from %d to %d through the owner's trust" % (what, code, a, b))


def member():
    s = json.load(open(STATE)); ids = s["ids"]; uid = ids["mia"]
    a = attempts(token("mia"), uid, ids["project"])
    result(all(c == 201 for c in codes(a).values()), "setting true: the member creates every kind: %s" % codes(a))
    result(not refused(a), "control: the check 'every kind is refused' is false here")
    app = [a["application, " + w].json()["application_credential"] for w in ("without an end date", "with an end date")]
    result(app[0]["expires_at"] is None and bool(app[1]["expires_at"]), "one application credential has no end date, the other one has")
    for k in ("EC2", "general"):
        b = a[k + ", with an end date"].json()["credential"]
        print("MEASURED  %s: the answer to a request with an end date %s one" % (k, "names" if b.get("expires_at") else "does not name"))
    ec2 = a["EC2, without an end date"].json()["credential"]
    r = [app_login(c) for c in app]
    result(r == [201, 201], "the member signs in with them: %s" % r)
    r = ec2_login(ec2)
    result(r.status_code == 200, "the EC2 credential's signature is accepted: %s" % r.status_code)
    k = r.headers.get("X-Subject-Token", "")
    print("MEASURED  the token Keystone gives for that signature: lists projects %s, reads the member's own account %s" % (call("GET", "/auth/projects", k).status_code, call("GET", "/users/" + uid, k).status_code))
    print("MEASURED  the member asks for that check themselves: %s" % ec2_login(ec2, token("mia")).status_code)
    other = {"general": a["general, with an end date"].json()["credential"]["id"], "ec2": a["EC2, with an end date"].json()["credential"]}
    c = changes(token("mia"), other)
    result(set(codes(c).values()) == {200}, "setting true: the member changes an existing general and EC2 credential: %s" % codes(c))
    result([ec2_login(other["ec2"]).status_code, ec2_login(dict(other["ec2"], secret="f" * 32)).status_code] == [401, 200], "... and Keystone then accepts the new EC2 secret, no longer the old one")
    stack, _ = create_stack("before", ids)
    scales(stack, "stack 'before', setting true")
    s.update(app=[{k: c[k] for k in ("id", "secret")} for c in app], ec2={k: ec2[k] for k in ("access", "secret")},
             general=a["general, without an end date"].json()["credential"]["id"], listed=listed(token("mia"), uid), stack=stack)
    s["rows"] = rows(uid)
    save(s)
    print("existing credentials of the member: %s, database rows %d" % ({k: len(v) for k, v in s["listed"].items()}, s["rows"][1]))


def default():
    s = json.load(open(STATE)); ids = s["ids"]; uid = ids["mia"]; proj = ids["project"]; t = token("mia")
    a = attempts(t, uid, proj)
    result(refused(a), "the member is refused every kind, with and without an end date: %s" % codes(a))
    c = changes(t, s)
    result(refused(c), "the member is refused a change of an existing general and EC2 credential: %s" % codes(c))
    now = listed(t, uid)
    result(now == s["listed"] and all(len(v) == 2 for v in now.values()), "the member's existing credentials are listed as before: %s" % {k: len(v) for k, v in now.items()})
    n = rows(uid)
    result(n == s["rows"] and n[1] >= 6, "their rows in Keystone's database are the same as before (%d rows, one checksum)" % n[1])
    r = [app_login(c) for c in s["app"]]
    result(r == [201, 201], "the existing application credentials still sign in: %s" % r)
    r = ec2_login(s["ec2"]).status_code
    result(r == 200, "the existing EC2 credential's signature is still accepted: %s" % r)
    result(call("GET", "/auth/projects", t).status_code == 200, "ordinary use: the member signs in and reads their projects")

    ta = token("ada")
    a = attempts(ta, ids["ada"], proj)
    result(all(c == 201 for c in codes(a).values()), "an administrator creates every kind: %s" % codes(a))
    own = a["application, without an end date"].json()["application_credential"]
    r = app_signin(own); j = r.json().get("token", {}); roles = [x["name"] for x in j.get("roles", [])]
    result(r.status_code == 201 and j["project"]["id"] == proj and j["user"]["id"] == ids["ada"] and "admin" in roles,
           "the administrator signs in with a new application credential: %s, as themselves, in the project, roles %s" % (r.status_code, sorted(roles)))
    k = r.headers.get("X-Subject-Token", "")
    result([call("GET", "/projects/" + proj, k).status_code, call("GET", "/projects/" + proj, "0" * 32).status_code] == [200, 401], "... and that token reads the project; a made-up one does not")
    r = app_login(dict(own, secret="f" * 32))
    result(r == 401, "... with a wrong secret nobody signs in: %s" % r)
    r = ec2_login(a["EC2, with an end date"].json()["credential"]).status_code
    result(r == 200, "the administrator's EC2 signature is accepted: %s" % r)
    s["own"] = {k: own[k] for k in ("id", "secret")}; save(s)
    mine = {"general": a["general, without an end date"].json()["credential"]["id"], "ec2": a["EC2, without an end date"].json()["credential"]}
    c = changes(ta, mine)
    result(set(codes(c).values()) == {200}, "an administrator changes an existing general and EC2 credential: %s" % codes(c))
    a = attempts(ta, uid, proj)
    print("MEASURED  an administrator, for the member's account: %s" % codes(a))

    r = call("POST", "/OS-TRUST/trusts", t, {"trust": {"trustor_user_id": uid, "trustee_user_id": ids["ada"], "project_id": proj, "impersonation": True, "roles": [{"name": "member"}]}})
    result(r.status_code == 201, "the member creates a trust: %s" % r.status_code)
    scales(s["stack"], "stack 'before', made before the change")
    stack, trust = create_stack("after", ids)
    scales(stack, "stack 'after'")
    # control: without the trust the same call does nothing, so it was the trust that carried the calls above
    must("DELETE", "/OS-TRUST/trusts/" + str(trust), token("mia"))
    x, code, y = scale(stack, lambda n: n + 1, timeout=20)
    result(x == y, "control: with the trust deleted the same call (HTTP %s) leaves the group at %d (now %d)" % (code, x, y))

    d = [call("DELETE", "/users/%s/application_credentials/%s" % (uid, s["app"][0]["id"]), token("mia")).status_code,
         call("DELETE", "/users/%s/credentials/OS-EC2/%s" % (uid, s["ec2"]["access"]), token("mia")).status_code,
         call("DELETE", "/credentials/" + s["general"], token("mia")).status_code]
    result(d == [204, 204, 204], "the member deletes their own existing credentials: %s" % d)
    r = [app_login(c) for c in s["app"]]
    result(r[0] in (401, 404) and r[1] == 201, "the deleted application credential does not sign in, the one that is left does: %s" % r)


def older():
    s = json.load(open(STATE)); ids = s["ids"]
    r = [app_login(s["own"]), app_login(s["app"][1])]
    result(r == [401, 401], "control: without the method neither the administrator's nor the member's application credential signs in: %s" % r)
    a = attempts(token("mia"), ids["mia"], ids["project"])
    result(refused(a), "the member is still refused every kind: %s" % codes(a))


{"setup": setup, "member": member, "default": default, "older": older}[sys.argv[1]]()
sys.exit(1 if failed else 0)
