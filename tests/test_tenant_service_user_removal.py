"""files/tenant-service-user/remove.sh against a stand-in kubectl and a stand-in curl. The stand-in keeps the objects in one JSON file and writes every
delete to a log, so the tests can read what was removed and in which order. A script that waits is stopped after a few seconds: waiting is an answer.
Needs jq."""
import base64, json, os, pathlib, shutil, subprocess, tempfile, unittest

F = pathlib.Path(__file__).resolve().parents[1] / "helm/child-sso-federation/files/tenant-service-user/remove.sh"
NG, CG = "tenant.network.openstack.krateo.io", "tenant.blockstorage.openstack.krateo.io"
DESC = "Tenant OpenStack service user (member on one project)"

KUBECTL = r'''#!/usr/bin/env python3
import json, os, sys
d = os.environ["STATE"]; a = sys.argv[1:]
st = json.load(open(d + "/state.json"))
def save(): json.dump(st, open(d + "/state.json", "w"))
def log(x): open(d + "/log", "a").write(x + "\n")
def die(m): print(m, file=sys.stderr); sys.exit(1)
def notfound(x): die('Error from server (NotFound): %s not found' % x)
if a[:1] == ["-n"]: a = a[2:]
line = " ".join(a)
for pat, left in list(st["fail"].items()):
    if pat in line and left:
        st["fail"][pat] = left - 1; save(); die("Error from server (InternalError): planted")
if a[:2] == ["get", "--raw"]:
    if line.endswith("restdefinitions"):
        print(json.dumps({"items": st["rds"]})); sys.exit(0)
    p = a[2].split("/")[2:]
    g = st["groups"].get(p[0])
    if g is None: notfound("the server could not find the requested resource")
    if len(p) == 1: print(json.dumps({"versions": [{"version": v} for v in g["versions"]]}))
    elif len(p) == 2:
        print(json.dumps({"resources": [{"name": r, "verbs": ["get", "list"]} for r in g["resources"]] + [{"name": r + "/status", "verbs": ["get"]} for r in g["resources"]]}))
    else:
        items = g["resources"][p[2]]; print(json.dumps({"items": items}))
        # "goes": the order is gone after so many reads
        if p[2] in st.get("goes", {}):
            st["goes"][p[2]] -= 1
            if st["goes"][p[2]] <= 0: g["resources"][p[2]] = []
            save()
    sys.exit(0)
if a[0] == "get" and a[1] == "jobs,pods":
    print(json.dumps({"items": st["jobs"]}))
    if st.get("jobs_go"): st["jobs"] = []; save()
    sys.exit(0)
if a[0] == "get" and a[1].startswith("customresourcedefinitions"):
    r, g = a[2].split(".", 1)
    if r in st["groups"].get(g, {"resources": {}})["resources"]: print(a[2]); sys.exit(0)
    notfound(a[2])
if a[0] == "patch" and a[1:3] == ["configmap", "csso-tenant-removal-status"]:
    open(d + "/status", "a").write(json.dumps(json.load(open(a[a.index("--patch-file") + 1]))["data"]) + "\n"); sys.exit(0)
if a[:3] == ["create", "-f", "-"]:
    open(d + "/events", "a").write(json.dumps(json.load(sys.stdin)) + "\n"); sys.exit(0)
if a[0] == "annotate":
    if a[1] + "/" + a[2] not in st["objects"]: notfound(a[2])
    if a[2] not in st["held"]: st["held"].append(a[2]); save()
    log("hold/" + a[2] + "/" + a[3]); sys.exit(0)
if a[0] == "delete" and a[1].startswith("restdefinitions") and "--dry-run=server" in a:
    log("ask/" + a[2])
    if st["fence"] > 0: st["fence"] -= 1; save(); print("deleted (server dry run)"); sys.exit(0)
    die('Error from server (Forbidden): ' + st["refusal"])
if a[0] == "delete" and a[1].startswith("restdefinitions"):
    rd = [r for r in st["rds"] if r["metadata"]["name"] == a[2]]
    if not rd: notfound(a[2])
    log("rd/" + a[2]); g = rd[0]["spec"]["resourceGroup"]
    if st.pop("comes", 0): st["groups"]["CG"]["resources"]["volumes"] = [{"metadata": {"namespace": "team-a", "name": "late"}, "spec": {}}]
    # held while an object of its group exists; and put back by the platform unless it was told not to
    left = any(v for k, v in st["groups"].get(g, {"resources": {}})["resources"].items() if not k.endswith("configurations"))
    if not left and not st.get("rds_stay") and len(st["held"]) == 2: st["rds"] = [r for r in st["rds"] if r["metadata"]["name"] != a[2]]
    save(); sys.exit(0)
key = a[1] + "/" + a[2]
if key not in st["objects"]: notfound(key)
if a[0] == "delete":
    log(key)
    if key in st["stuck"]: sys.exit(0)
    del st["objects"][key]
    save(); sys.exit(0)
print(json.dumps(st["objects"][key]) if "json" in a else key)
'''.replace('"NG"', repr(NG)).replace('"CG"', repr(CG))

CURL = r'''#!/usr/bin/env python3
import json, os, sys
d = os.environ["STATE"]; a = sys.argv[1:]
st = json.load(open(d + "/state.json"))
if st["keystone"] == "down": print("000", end=""); sys.exit(7)
m = a[a.index("-X") + 1]; url = [x for x in a if x.startswith("http")][0]
def out(code, body):
    o = a[a.index("-o") + 1]
    if o != "/dev/null": json.dump(body, open(o, "w"))
    print(code, end=""); sys.exit(0)
if url.endswith("/auth/tokens"):
    body = json.load(open(a[a.index("-d") + 1][1:]))
    if body["auth"]["identity"]["password"]["user"]["password"] != "admin-pw": out(401, {})
    open(a[a.index("-D") + 1], "w").write("HTTP/1.1 201 CREATED\r\nX-Subject-Token: tok\r\n\r\n"); out(201, {})
if "X-Auth-Token: tok" not in open(a[a.index("-H") + 1][1:]).read(): out(401, {})
if "/domains" in url: out(200, {"domains": [{"id": "d1"}]})
if m == "DELETE":
    if st["keystone"] == "refuses": out(403, {})
    open(d + "/log", "a").write("user/" + url.rsplit("/", 1)[1] + "\n"); st["users"] = []; json.dump(st, open(d + "/state.json", "w")); out(204, {})
out(200, {"users": st["users"]})
'''


def order(ns, name, **spec): return {"metadata": {"namespace": ns, "name": name}, "spec": spec}


def state():
    b = lambda s: base64.b64encode(s.encode()).decode()
    return {
        "fail": {}, "stuck": [], "held": [], "fence": 0, "refusal": "ValidatingAdmissionPolicy denied request: the removal of the tenant service user deletes only definitions of the two tenant groups", "jobs": [], "keystone": "up", "users": [{"id": "u1", "name": "acme-svc", "description": DESC}],
        "rds": [{"metadata": {"namespace": "n", "name": "t-network"}, "spec": {"resourceGroup": NG}}, {"metadata": {"namespace": "n", "name": "t-volume"}, "spec": {"resourceGroup": CG}},
                {"metadata": {"namespace": "n", "name": "platform-network"}, "spec": {"resourceGroup": "network.openstack.krateo.io"}}],
        "groups": {
            NG: {"versions": ["v2-0", "v1alpha1"], "resources": {"neutronnetworks": [], "neutronnetworkconfigurations": [order("n", "neutron-config")]}},
            CG: {"versions": ["v3-0"], "resources": {"volumes": [], "volumeconfigurations": [order("n", "cinder-config")]}},
            "composition.krateo.io": {"versions": ["v0-1-5", "v0-1-6"], "resources": {
                "openstacknetworks": [], "openstackvolumes": [], "openstacks": [order("n", "openstack")], "openstackneutronoperatorkogs": [], "openstackcinderproviderkogs": []}}},
        "objects": {
            "openstackneutronoperatorkogs.composition.krateo.io/tenant-neutron-kog": {}, "openstackcinderproviderkogs.composition.krateo.io/tenant-cinder-kog": {},
            "neutronnetworkconfigurations.%s/neutron-config" % NG: {}, "volumeconfigurations.%s/cinder-config" % CG: {},
            "compositiondefinitions.core.krateo.io/openstack-cinder-provider-kog": {"metadata": {"annotations": {"meta.helm.sh/release-name": "csso"}}},
            "compositiondefinitions.core.krateo.io/openstack-neutron-operator-kog": {"metadata": {"annotations": {"meta.helm.sh/release-name": "csso"}}},
            "secrets/keystone-admin": {"data": {"OS_PASSWORD": b("admin-pw")}}, "deployment.apps/keystone-api": {},
            "secrets/tenant-kog-token": {}, "secrets/tenant-openstack-clouds-caller-token": {}, "secrets/tenant-openstack-clouds": {}, "secrets/acme-svc-password": {}},
    }


FULL = ["openstackneutronoperatorkogs.composition.krateo.io/tenant-neutron-kog", "openstackcinderproviderkogs.composition.krateo.io/tenant-cinder-kog",
        "neutronnetworkconfigurations.%s/neutron-config" % NG, "volumeconfigurations.%s/cinder-config" % CG,
        "compositiondefinitions.core.krateo.io/openstack-cinder-provider-kog", "compositiondefinitions.core.krateo.io/openstack-neutron-operator-kog",
        "user/u1", "secrets/tenant-kog-token", "secrets/tenant-openstack-clouds-caller-token", "secrets/tenant-openstack-clouds", "secrets/acme-svc-password"]


@unittest.skipUnless(shutil.which("jq"), "jq not installed")
class Removal(unittest.TestCase):
    def run_it(self, st, wait=False, definitions="openstack-cinder-provider-kog openstack-neutron-operator-kog"):
        """wait=True: the script must still be running after a few seconds. Returns (output, log of deletes)."""
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d, True)
        os.mkdir(d + "/bin"); json.dump(st, open(d + "/state.json", "w")); [open(d + "/" + f, "w").close() for f in ("log", "status", "events")]
        for n, t in (("kubectl", KUBECTL), ("curl", CURL)):
            open(d + "/bin/" + n, "w").write(t); os.chmod(d + "/bin/" + n, 0o755)
        env = dict(os.environ, PATH=d + "/bin:" + os.environ["PATH"], STATE=d, CSSO_POLL_SECONDS="0", NS="n", JOB="csso-tenant-removal-0", JOB_UID="u-0", STATUS="csso-tenant-removal-status", RELEASE="csso", KS="http://ks/v3", DOMAIN="keycloak",
                   ADMIN_SECRET="keystone-admin", K_USER="OS_USERNAME", K_PASS="OS_PASSWORD", K_PROJ="OS_PROJECT_NAME", K_UDOM="OS_USER_DOMAIN_NAME", K_PDOM="OS_PROJECT_DOMAIN_NAME",
                   SVC_NAME="acme-svc", USER_DESCRIPTION=DESC, PW_SECRET="acme-svc-password", CLOUDS_SECRET="tenant-openstack-clouds", TOKEN_SECRET="tenant-openstack-clouds-caller-token", NG=NG, CG=CG,
                   NKOG="tenant-neutron-kog", CKOG="tenant-cinder-kog", NCFG="neutron-config", CCFG="cinder-config", DEFINITIONS=definitions)
        with open(d + "/out", "w") as o:
            p = subprocess.Popen(["sh", str(F)], env=env, stdout=o, stderr=subprocess.STDOUT)
            try: rc = p.wait(timeout=8 if wait else 60)
            except subprocess.TimeoutExpired: rc = None; p.terminate(); p.wait()
        out = open(d + "/out").read(); done = open(d + "/log").read().split(); self.all = done
        done = [x for x in done if not x.startswith(("ask/", "hold/", "rd/"))]   # the definitions' part has its own tests
        self.assertEqual(rc, None if wait else 0, out)
        self.assertNotIn("admin-pw", out)
        self.status, self.events = ([json.loads(x) for x in open(d + "/" + f)] for f in ("status", "events"))
        return out, done

    def test_everything_goes_in_order_and_the_password_secret_last(self):
        out, done = self.run_it(state())
        self.assertEqual(done, FULL, out); self.assertEqual(self.all, ["ask/platform-network", "hold/tenant-neutron-kog/krateo.io/management-policy=observe-delete", "hold/tenant-cinder-kog/krateo.io/management-policy=observe-delete", "rd/t-network", "rd/t-volume"] + FULL)
        self.assertEqual([x["state"] for x in self.status], ["starting", "removing", "removing", "done"]); self.assertEqual(self.events, [])

    def test_an_order_left_means_nothing_is_removed_and_it_is_named(self):
        for group, kind in ((NG, "neutronnetworks"), (CG, "volumes"), ("composition.krateo.io", "openstacknetworks"), ("composition.krateo.io", "openstackvolumes")):
            with self.subTest(kind=kind):
                st = state(); st["groups"][group]["resources"][kind] = [order("team-a", "one")]
                out, done = self.run_it(st, wait=True)
                self.assertEqual(done, []); self.assertIn("NOTHING REMOVED", out); self.assertIn(kind + " team-a/one", out)
                last = self.status[-1]; n = ("1", "0") if kind.startswith("openstack") else ("0", "1")
                self.assertEqual((last["state"], last["orders"], last["objects"]), ("waiting-for-orders",) + n)
                self.assertEqual([(e["reason"], e["type"], e["involvedObject"]["name"]) for e in self.events], [("OrdersLeft", "Warning", "csso-tenant-removal-0")])
                self.assertNotIn("team-a", json.dumps(self.status + self.events), "names belong in the log only")

    def test_it_goes_on_by_itself_when_the_last_order_is_gone(self):
        st = state(); st["groups"][CG]["resources"]["volumes"] = [order("team-a", "one")]; st["goes"] = {"volumes": 2}
        out, done = self.run_it(st)
        self.assertIn("NOTHING REMOVED", out); self.assertEqual(done, FULL)

    def test_an_order_of_another_provider_group_does_not_hold_it(self):
        st = state(); st["groups"]["composition.krateo.io"]["resources"]["openstacknetworks"] = [order("n", "p", kog={"resourceGroup": "network.openstack.krateo.io"})]
        self.assertEqual(self.run_it(st)[1], FULL)

    def test_an_order_that_names_the_tenant_group_holds_it(self):
        st = state(); st["groups"]["composition.krateo.io"]["resources"]["openstacknetworks"] = [order("n", "p", kog={"resourceGroup": NG})]
        self.assertEqual(self.run_it(st, wait=True)[1], [])

    def test_a_failed_read_is_never_no_orders(self):
        for pat in ("/apis/" + NG, "/apis/%s/v3-0/volumes" % CG, "/apis/composition.krateo.io/v0-1-5/openstackvolumes"):
            with self.subTest(read=pat):
                st = state(); st["fail"] = {pat: 10 ** 6}
                out, done = self.run_it(st, wait=True)
                self.assertEqual(done, []); self.assertIn("no usable answer", out)
                self.assertEqual((self.status[-1]["state"], self.status[-1]["orders"]), ("orders-unreadable", "unknown")); self.assertEqual(self.events[-1]["reason"], "OrdersUnreadable")

    def test_a_read_that_fails_for_a_while_is_repeated(self):
        st = state(); st["fail"] = {"/apis/" + NG: 2, "get secrets keystone-admin": 1, "delete secrets": 1}
        self.assertEqual(self.run_it(st)[1], FULL)

    def test_it_waits_for_the_jobs_that_would_make_it_again(self):
        job = {"kind": "Pod", "metadata": {"name": "csso-tenant-kogs-0a1b2c3d-x"}}
        st = state(); st["jobs"] = [job]
        out, done = self.run_it(st, wait=True)
        self.assertEqual(done, []); self.assertIn("Pod/csso-tenant-kogs-0a1b2c3d-x", out)
        st = state(); st["jobs"] = [job]; st["jobs_go"] = True
        self.assertEqual(self.run_it(st)[1], FULL)

    def test_a_composition_or_a_provider_definition_that_stays_holds_the_user_and_the_secrets(self):
        st = state(); st["stuck"] = [FULL[1]]
        self.assertEqual(set(self.run_it(st, wait=True)[1]), set(FULL[:2]))
        st = state(); st["rds_stay"] = True
        out, done = self.run_it(st, wait=True)
        self.assertEqual(done, [], "the providers stay while a definition does"); self.assertIn("t-network t-volume", out); self.assertNotIn("rd/platform-network", self.all)

    def test_no_definition_is_deleted_before_the_policy_is_in_force(self):
        st = state(); st["fence"] = 10 ** 6
        out, done = self.run_it(st, wait=True)
        self.assertEqual(set(self.all), {"ask/platform-network"}); self.assertIn("isn't in force", out)
        st = state(); st["refusal"] = "something else"
        self.run_it(st, wait=True); self.assertEqual(set(self.all), {"ask/platform-network"})
        st = state(); st["fence"] = 2
        self.assertEqual(self.run_it(st)[1], FULL)

    def test_an_answer_that_is_unclear_never_lets_the_providers_go(self):
        for pat in ("delete restdefinitions", "annotate", "/namespaces/n/restdefinitions"):
            with self.subTest(what=pat):
                st = state(); st["fail"] = {pat: 10 ** 6}
                self.assertEqual(self.run_it(st, wait=True)[1], [])

    def test_an_order_that_arrives_after_the_last_check_keeps_its_provider_and_is_named(self):
        st = state(); st["comes"] = 1
        out, done = self.run_it(st, wait=True)
        self.assertEqual(done, []); self.assertEqual((self.status[-1]["state"], self.status[-1]["orders"], self.status[-1]["objects"]), ("late-orders", "0", "1"))
        self.assertEqual(self.events[-1]["reason"], "LateOrders"); self.assertIn("delete them, this goes on by itself: volumes team-a/late", out); self.assertNotIn("team-a", json.dumps(self.status + self.events))
        st = state(); st["comes"] = 1; st["goes"] = {"volumes": 4}
        self.assertEqual(self.run_it(st)[1], FULL); self.assertIn("late-orders", [x["state"] for x in self.status])

    def test_keystone_that_does_not_answer_or_refuses_keeps_the_secrets(self):
        for how in ("down", "refuses"):
            with self.subTest(keystone=how):
                st = state(); st["keystone"] = how
                self.assertEqual(self.run_it(st, wait=True)[1], FULL[:6])

    def test_keystone_gone_altogether_does_not_hold_it(self):
        st = state(); st["keystone"] = "down"; del st["objects"]["deployment.apps/keystone-api"], st["objects"]["secrets/keystone-admin"]
        self.assertEqual(self.run_it(st)[1], FULL[:6] + FULL[7:])

    def test_the_admin_secret_missing_while_keystone_is_there_holds_it(self):
        st = state(); del st["objects"]["secrets/keystone-admin"]
        self.assertEqual(self.run_it(st, wait=True)[1], FULL[:6])

    def test_a_user_of_that_name_made_by_somebody_else_stays(self):
        st = state(); st["users"][0]["description"] = "mine"
        out, done = self.run_it(st)
        self.assertNotIn("user/u1", done); self.assertIn("was not created by this chart", out)

    def test_definitions_of_another_install_and_of_the_platform_instance_stay(self):
        st = state(); st["objects"][FULL[4]]["metadata"]["annotations"]["meta.helm.sh/release-name"] = "other"
        out, done = self.run_it(st, definitions="openstack-cinder-provider-kog")
        self.assertEqual(done, FULL[:4] + FULL[6:]); self.assertIn("belongs to another install", out)

    def test_a_second_run_after_a_stop_in_the_middle_finishes(self):
        st = state(); st["users"] = []; st["rds"] = []; del st["groups"][NG], st["groups"][CG]
        for k in FULL[:6] + FULL[7:-1]: del st["objects"][k]
        self.assertEqual(self.run_it(st)[1], ["secrets/acme-svc-password"])


if __name__ == "__main__":
    unittest.main()
