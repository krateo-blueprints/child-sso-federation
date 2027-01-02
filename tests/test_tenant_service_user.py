import base64, json, os, re, pathlib, shutil, subprocess, tempfile, threading, unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import yaml

D = pathlib.Path(__file__).resolve().parents[1] / "helm/child-sso-federation/files/tenant-service-user"
PID, MID = "proj-1", "role-member"


def offending(assignments):
    out = subprocess.run(["jq", "-c", "--arg", "pid", PID, "--arg", "mid", MID, "-f", str(D / "check-assignments.jq")],
                         input=json.dumps({"role_assignments": assignments}), capture_output=True, text=True, check=True).stdout
    return [json.loads(l) for l in out.splitlines()]


def a(role, scope, rid=None):
    return {"role": {"id": rid or role, "name": role}, "scope": scope, "user": {"id": "u"}}


@unittest.skipUnless(shutil.which("jq"), "jq not installed")
class RoleCheck(unittest.TestCase):
    def test_no_assignments_is_clean(self):
        self.assertEqual(offending([]), [])

    def test_member_on_the_tenant_project_is_the_only_allowed_one(self):
        self.assertEqual(offending([a("member", {"project": {"id": PID}}, MID)]), [])

    def test_member_on_another_project_is_refused(self):
        self.assertEqual(offending([a("member", {"project": {"id": "other"}}, MID)]),
                         [{"role": "member", "scope": "project:other"}])

    def test_another_role_on_the_tenant_project_is_refused(self):
        self.assertEqual(offending([a("admin", {"project": {"id": PID}}, "role-admin")]),
                         [{"role": "admin", "scope": "project:" + PID}])

    def test_domain_and_system_scope_are_refused(self):
        got = offending([a("member", {"domain": {"id": "d"}}, MID), a("admin", {"system": {"all": True}}, "role-admin")])
        self.assertEqual(got, [{"role": "member", "scope": "domain:d"}, {"role": "admin", "scope": "system:all"}])

    def test_every_extra_assignment_is_reported_alongside_the_allowed_one(self):
        got = offending([a("member", {"project": {"id": PID}}, MID), a("reader", {"project": {"id": PID}}, "role-reader")])
        self.assertEqual(got, [{"role": "reader", "scope": "project:" + PID}])


class Script(unittest.TestCase):
    src = (D / "ensure.sh").read_text()

    def test_parses(self):
        subprocess.run(["sh", "-n", str(D / "ensure.sh")], check=True)

    def test_never_prints_the_password(self):
        pat = re.compile(r'(echo|log) +"[^"]*\$\{?(PW|OS_PASS|CUR)\b')
        for line in self.src.splitlines():
            self.assertIsNone(pat.search(line), line)

    def test_keystone_is_changed_before_the_clouds_secret(self):
        self.assertLess(self.src.index('api PATCH "/users/$UID_"'), self.src.index('kubectl -n "$NS" create secret generic "$CLOUDS_SECRET"'))

    def test_refuses_before_assigning_member(self):
        self.assertLess(self.src.index("REFUSED"), self.src.index('api PUT "/projects/$PID/users'))


# What the OpenStack blueprint writes into keystone-keystone-admin. None of these values is a default of the script, so a key that is not read shows.
ADMIN = {"OS_USERNAME": "root-admin", "OS_PASSWORD": "admin-pw", "OS_PROJECT_NAME": "admin-project", "OS_USER_DOMAIN_NAME": "AdminUsers",
         "OS_PROJECT_DOMAIN_NAME": "AdminProjects"}

KUBECTL = r"""#!/usr/bin/env python3
import base64, json, os, re, sys
p = os.environ["STATE"] + "/secrets.json"; st = json.load(open(p)); a = sys.argv[1:]
if a[0] == "-n": a = a[2:]
def save(name, data): st[name] = data; json.dump(st, open(p, "w"))
if a[:2] == ["get", "pods"]: print(os.environ.get("REMOVAL_POD", ""), end=""); sys.exit(0)
if a[:2] == ["get", "secret"]:
    if a[2] not in st: sys.exit('Error from server (NotFound): secrets "%s" not found' % a[2])
    j = [x for x in a if x.startswith("jsonpath=")]
    if j: print(st[a[2]].get(re.fullmatch(r"jsonpath=\{\.data\.(.*)\}", j[0])[1].replace("\\", ""), ""), end="")
elif a[:3] == ["create", "secret", "generic"]:
    k, f = [x for x in a if x.startswith("--from-file=")][0][12:].split("=", 1)
    d = {k: base64.b64encode(open(f, "rb").read()).decode()}
    if "--dry-run=client" in a: print(json.dumps({"name": a[3], "data": d}))
    else: save(a[3], d)
elif a[0] == "apply": o = json.load(sys.stdin); save(o["name"], o["data"])
elif a[:2] == ["get", "deploy"]: print("deployment.apps/bridge")
elif a[:2] == ["get", "deployment.apps/bridge"]: print("tenant-openstack-clouds", end="")
elif a[:2] == ["rollout", "restart"]: save("restarted", {"x": a[2]})
else: sys.exit("unexpected: " + " ".join(a))
"""


class Keystone(BaseHTTPRequestHandler):
    """Signs in the administrator only with all five values of the Secret, and the service user only with the password it was made with."""
    def log_message(self, *a): pass

    def out(self, code, body, **h):
        b = json.dumps(body).encode(); self.send_response(code)
        for k, v in h.items(): self.send_header(k.replace("_", "-"), v)
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)

    def do_GET(self):
        if self.headers.get("X-Auth-Token") != "admin-token": return self.out(401, {})
        p = self.path.split("?")[0]; u = self.server.user
        if p.endswith("/groups"): return self.out(200, {"groups": []})
        self.out(200, {"/v3/domains": {"domains": [{"id": "d1"}]}, "/v3/projects": {"projects": [{"id": "p1"}]}, "/v3/roles": {"roles": [{"id": "r1"}]},
                       "/v3/users": {"users": [{"id": "u1"}] if u else []}, "/v3/role_assignments": {"role_assignments": []}}[p])

    def do_POST(self):
        d = json.loads(self.rfile.read(int(self.headers["Content-Length"]))); s = self.server
        if self.path == "/v3/users":
            if self.headers.get("X-Auth-Token") != "admin-token": return self.out(401, {})
            s.user = d["user"]; return self.out(201, {"user": {"id": "u1"}})
        u = d["auth"]["identity"]["password"]["user"]; p = d["auth"]["scope"]["project"]
        got = (u["name"], u["password"], p["name"], u["domain"]["name"], p["domain"]["name"])
        if got == tuple(ADMIN.values()): return self.out(201, {"token": {"roles": [{"name": "admin"}]}}, X_Subject_Token="admin-token")
        if s.user and s.member and got[:2] == (s.user["name"], s.user["password"]): return self.out(201, {"token": {"roles": [{"name": "member"}]}}, X_Subject_Token="t")
        self.out(401, {})

    def do_PUT(self): self.server.member = self.path == "/v3/projects/p1/users/u1/roles/r1"; self.out(200, {})


MODES = {"own": ["tenantUser.username=u"],
         "external": ["identityProvider.mode=external", "identityProvider.external.issuer=https://sso.example.test/realms/main", "identityProvider.external.clientId=c",
                      "identityProvider.external.group=/g", "identityProvider.external.sessionSeconds=1800"]}


@unittest.skipUnless(os.environ.get("CI") or (shutil.which("helm") and shutil.which("jq")), "helm or jq is not installed")
class TheRenderedJobRuns(unittest.TestCase):
    """The script of the rendered ConfigMap with the environment of the rendered Job, as the cluster would run it: a value that the chart no longer
    has is an empty variable, which neither a render nor a test with its own variables notices."""
    def run_job(self, mode, change=None, **more):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d, True)
        srv = ThreadingHTTPServer(("127.0.0.1", 0), Keystone); srv.user = None; srv.member = False
        threading.Thread(target=srv.serve_forever, daemon=True).start(); self.addCleanup(srv.server_close); self.addCleanup(srv.shutdown)
        chart = shutil.copytree(D.parents[1], d + "/chart"); c = pathlib.Path(chart, "Chart.yaml"); c.write_text(c.read_text().replace("CHART_VERSION", "0.0.0"))
        job = pathlib.Path(chart, "templates/72-job-tenant-service-user.yaml")
        if change: self.assertIn(change[0], job.read_text()); job.write_text(job.read_text().replace(*change))
        sets = ["baseHost=tenant.example.com", "keycloakDatabase.imageName=registry.example.test/postgresql:17@sha256:" + "0" * 64, "openstack.project=acme",
                "openstack.compositionVersion=0.3.83", "openstack.osInterface=internal", "openstack.underlayMTU=1460", "mfa.username=u", "mfa.adminGroup=g",
                "openstack.tenantServiceUser.enabled=true", "inCluster.keystoneAuthUrl=http://127.0.0.1:%d/v3" % srv.server_port] + MODES[mode]
        r = subprocess.run(["helm", "template", "t", chart, "-s", "templates/72-job-tenant-service-user.yaml"] + [x for s in sets for x in ("--set", s)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        docs = {x["kind"]: x for x in yaml.safe_load_all(r.stdout) if x}
        for n, t in docs["ConfigMap"]["data"].items(): pathlib.Path(d, n).write_text(t.replace("/scripts/", d + "/"))
        os.mkdir(d + "/bin"); k = pathlib.Path(d, "bin/kubectl"); k.write_text(KUBECTL); k.chmod(0o755)
        b = lambda s: base64.b64encode(s.encode()).decode()
        pathlib.Path(d, "secrets.json").write_text(json.dumps({"keystone-keystone-admin": {x: b(y) for x, y in ADMIN.items()}}))
        env = {e["name"]: e.get("value") or "" for e in docs["Job"]["spec"]["template"]["spec"]["containers"][0]["env"]}
        p = subprocess.run(["sh", d + "/ensure.sh"], env=dict(env, PATH=d + "/bin:" + os.environ["PATH"], STATE=d, **more), capture_output=True, text=True, timeout=120)
        return p.returncode, p.stdout + p.stderr, srv, json.loads(pathlib.Path(d, "secrets.json").read_text())

    def test_it_makes_the_user_and_its_clouds_file(self):
        for mode in MODES:
            with self.subTest(mode=mode):
                rc, out, srv, secrets = self.run_job(mode)
                self.assertEqual(rc, 0, out); self.assertTrue(srv.member); self.assertIn("verified: project-scoped token with roles [member]", out)
                clouds = yaml.safe_load(base64.b64decode(secrets["tenant-openstack-clouds"]["clouds.yaml"]))["clouds"]
                auth = list(clouds.values())[0]["auth"]
                self.assertEqual((auth["username"], auth["password"], auth["project_name"]), (srv.user["name"], srv.user["password"], "acme"))
                self.assertRegex(srv.user["password"], r"\A[A-Za-z0-9]{32,}\Z")
                self.assertEqual(secrets["restarted"], {"x": "deployment.apps/bridge"})
                for secret in (ADMIN["OS_PASSWORD"], auth["password"]): self.assertNotIn(secret, out)

    def test_a_removal_that_does_not_stop_ends_the_job_with_the_reason(self):
        rc, out, srv, secrets = self.run_job("external", REMOVAL_POD="pod/csso-tenant-removal-x", WAIT_SECONDS="0")
        self.assertEqual(rc, 1, out); self.assertIsNone(srv.user); self.assertEqual(list(secrets), ["keystone-keystone-admin"])
        self.assertIn("TIMEOUT after 0 s: the removal's pod is not gone: pod/csso-tenant-removal-x", out.splitlines()[-1])

    def test_every_key_name_is_needed(self):
        for var, key in (("K_USER", "OS_USERNAME"), ("K_PASS", "OS_PASSWORD"), ("K_PROJ", "OS_PROJECT_NAME"), ("K_UDOM", "OS_USER_DOMAIN_NAME"), ("K_PDOM", "OS_PROJECT_DOMAIN_NAME")):
            with self.subTest(var=var):
                rc, out, srv, _ = self.run_job("external", ("{ name: %s, value: %s }" % (var, key), '{ name: %s, value: "" }' % var))
                self.assertNotEqual(rc, 0, out); self.assertIsNone(srv.user)
                if var == "K_PASS": self.assertIn("no admin password in keystone-keystone-admin", out)


if __name__ == "__main__":
    unittest.main()
