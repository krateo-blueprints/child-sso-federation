"""The console link on an EXISTING Openstack object: files/reconcile-websso.sh (csso_reconcile_websso) and the link Job (templates/75-job-console-project.yaml),
against a stand-in kubectl. The stand-in holds one object; `apply --server-side` merges the applied object into it leaf by leaf, `patch --type=json` runs
test, remove and replace, and only the version-qualified resource name is answered (a cluster that serves several versions answers the short name in
an older one). Needs jq and helm (the Job test renders the chart)."""
import json, os, re, shutil, stat, subprocess, tempfile, unittest
import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHART = os.path.join(ROOT, "helm", "child-sso-federation")
FILES = os.path.join(CHART, "files")
RES = "openstacks.v0-3-83.composition.krateo.io"
URL_OFF = "https://keystone.example.test/v3/auth/OS-FEDERATION/identity_providers/platform/protocols/openid/websso?origin=x"
PREFIX = "https://horizon.example.test/auth/switch/"
JSON_FORM = {"WEBSSO_DEFAULT_REDIRECT": True, "WEBSSO_DEFAULT_REDIRECT_PROTOCOL": "openid",
             "WEBSSO_DEFAULT_REDIRECT_REGION": "https://keystone.example.test/v3", "WEBSSO_DEFAULT_REDIRECT_LOGOUT": "https://portal.example.test/"}
PY_FORM = {"WEBSSO_DEFAULT_REDIRECT": "True", "WEBSSO_DEFAULT_REDIRECT_PROTOCOL": "'openid'",
           "WEBSSO_DEFAULT_REDIRECT_REGION": "'https://keystone.example.test/v3'", "WEBSSO_DEFAULT_REDIRECT_LOGOUT": "'https://portal.example.test/'"}

KUBECTL = r'''#!/usr/bin/env python3
import json, os, sys
st = os.environ["STATE"]; a = sys.argv[1:]
if a[:1] == ["-n"]: a = a[2:]
RES = "openstacks.v0-3-83.composition.krateo.io"
if len(a) > 1 and a[0] in ("get", "patch") and a[1].startswith("openstack") and a[1] != RES:
    print("the short name answers in an older version: refused by this stand-in", file=sys.stderr); sys.exit(1)
obj = json.load(open(st))
def save():
    obj["metadata"]["resourceVersion"] = str(int(obj["metadata"]["resourceVersion"]) + 1); json.dump(obj, open(st, "w"))
def merge(dst, src):
    for k, v in src.items():
        if isinstance(v, dict) and isinstance(dst.get(k), dict): merge(dst[k], v)
        else: dst[k] = v
def _pass_first():
    n = int(open(st + ".n").read()) if os.path.exists(st + ".n") else 0
    open(st + ".n", "w").write(str(n + 1))
    return n >= int(os.environ.get("PASS_FIRST", "0"))
if a[0] == "patch" and os.environ.get("FAIL_PATCH") and _pass_first():
    ops = json.loads(a[a.index("-p") + 1]); keys = [k.replace("~1", "/").replace("~0", "~") for k in ops[0]["path"].split("/")[1:]]
    if os.environ["FAIL_PATCH"] == "reject_changed":
        d = obj
        for k in keys[:-1]: d = d[k]
        d[keys[-1]] = "somebody-else"; save()
    if os.environ.get("REREAD_FAIL"): open(st + ".rej", "w").write("x")
    print("The request is invalid: the server rejected our request: testing value failed", file=sys.stderr); sys.exit(1)
if a[0] == "get" and os.path.exists(st + ".rej"):
    print("Unable to connect to the server: the second read fails", file=sys.stderr); sys.exit(1)
if a[0] == "get":
    if "jsonpath={.metadata.resourceVersion}" in a: print(obj["metadata"]["resourceVersion"], end=""); sys.exit(0)
    print(json.dumps(obj)); sys.exit(0)
if a[0] == "apply":
    new = json.load(sys.stdin); before = json.dumps(obj, sort_keys=True)
    merge(obj, {k: v for k, v in new.items() if k != "metadata"})
    if json.dumps(obj, sort_keys=True) != before: save()
    sys.exit(0)
if a[0] == "patch":
    ops = json.loads(a[a.index("-p") + 1])
    for op in ops:
        keys = [k.replace("~1", "/").replace("~0", "~") for k in op["path"].split("/")[1:]]
        d = obj
        for k in keys[:-1]: d = d[k]
        if op["op"] == "test":
            if d.get(keys[-1]) != op["value"]: print("test failed", file=sys.stderr); sys.exit(1)
        elif op["op"] == "replace": d[keys[-1]] = op["value"]
        else: del d[keys[-1]]
    save(); sys.exit(0)
sys.exit(2)
'''


def base_obj(raw=None, url=URL_OFF):
    return {"apiVersion": "composition.krateo.io/v0-3-83", "kind": "Openstack", "metadata": {"name": "openstack", "namespace": "n", "resourceVersion": "10"},
            "spec": {"console": ({"url": url, "label": "Open"} if url is not None else {"label": "Open"}),
                     "componentValues": {"horizon": {"conf": {"horizon": {"local_settings": {"config": {"raw": dict({"WEBSSO_USE_HTTP_REFERER": 0}, **(raw or {}))}}}}}}}}


class Websso(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, self.dir)
        os.mkdir(os.path.join(self.dir, "bin"))
        k = os.path.join(self.dir, "bin", "kubectl")
        with open(k, "w") as f: f.write(KUBECTL)
        os.chmod(k, os.stat(k).st_mode | stat.S_IEXEC)
        self.state = os.path.join(self.dir, "state.json")

    def run_ws(self, obj, on, form=JSON_FORM, url_off=URL_OFF, **extra):
        with open(self.state, "w") as f: json.dump(obj, f)
        env = dict(os.environ, PATH=os.path.join(self.dir, "bin") + ":" + os.environ["PATH"], STATE=self.state, NS="n", OS_RES=RES,
                   WS_ON="true" if on else "false", WS_JSON=json.dumps(form), WS_URL_OFF=url_off, WS_URL_PREFIX=PREFIX, **extra)
        r = subprocess.run(["/bin/sh", "-c", ". %s\ncsso_reconcile_websso" % os.path.join(FILES, "reconcile-websso.sh")], capture_output=True, text=True, env=env, timeout=60)
        return r, json.load(open(self.state))

    @staticmethod
    def raw(o): return o["spec"]["componentValues"]["horizon"]["conf"]["horizon"]["local_settings"]["config"]["raw"]

    def test_on_sets_the_four_settings_and_keeps_the_rest(self):
        r, a = self.run_ws(base_obj(), True)
        self.assertEqual(r.returncode, 0, r.stderr)
        for k, v in JSON_FORM.items(): self.assertEqual(self.raw(a)[k], v)
        self.assertEqual(self.raw(a)["WEBSSO_USE_HTTP_REFERER"], 0)
        self.assertNotEqual(a["metadata"]["resourceVersion"], "10")
        self.assertEqual(a["spec"]["console"]["url"], URL_OFF)

    def test_on_again_is_quiet(self):
        r, a = self.run_ws(base_obj(JSON_FORM), True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(a["metadata"]["resourceVersion"], "10")
        self.assertIn("already as wanted", r.stdout)

    def test_on_with_the_python_text_form(self):
        r, a = self.run_ws(base_obj(), True, form=PY_FORM)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.raw(a)["WEBSSO_DEFAULT_REDIRECT"], "True")
        self.assertEqual(self.raw(a)["WEBSSO_DEFAULT_REDIRECT_PROTOCOL"], "'openid'")

    def test_off_puts_back_the_address_and_removes_the_four_settings(self):
        o = base_obj(JSON_FORM, url=PREFIX + "abc123/")
        r, a = self.run_ws(o, False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(a["spec"]["console"]["url"], URL_OFF)
        self.assertEqual(self.raw(a), {"WEBSSO_USE_HTTP_REFERER": 0})

    def test_off_leaves_an_address_that_is_not_ours(self):
        o = base_obj(JSON_FORM, url="https://elsewhere.example.test/x")
        r, a = self.run_ws(o, False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(a["spec"]["console"]["url"], "https://elsewhere.example.test/x")
        self.assertIn("not an address of ours", r.stdout)
        self.assertEqual(self.raw(a), {"WEBSSO_USE_HTTP_REFERER": 0})

    def test_off_leaves_a_setting_that_holds_another_value(self):
        raw = dict(JSON_FORM, WEBSSO_DEFAULT_REDIRECT_LOGOUT="https://someone-else.example.test/")
        r, a = self.run_ws(base_obj(raw, url=PREFIX + "abc123/"), False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.raw(a), {"WEBSSO_USE_HTTP_REFERER": 0, "WEBSSO_DEFAULT_REDIRECT_LOGOUT": "https://someone-else.example.test/"})
        self.assertIn("WEBSSO_DEFAULT_REDIRECT_LOGOUT holds a value this chart did not write", r.stdout)

    def test_off_with_nothing_of_ours_writes_nothing(self):
        r, a = self.run_ws(base_obj(), False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(a["metadata"]["resourceVersion"], "10")
        self.assertEqual(a, base_obj())

    def test_off_where_the_chart_writes_no_address_removes_ours(self):
        r, a = self.run_ws(base_obj(JSON_FORM, url=PREFIX + "abc123/"), False, url_off="")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("url", a["spec"]["console"])

    def test_the_short_name_is_refused_by_the_stand_in(self):
        with open(self.state, "w") as f: json.dump(base_obj(), f)
        env = dict(os.environ, PATH=os.path.join(self.dir, "bin") + ":" + os.environ["PATH"], STATE=self.state, NS="n", OS_RES="openstack",
                   WS_ON="true", WS_JSON=json.dumps(JSON_FORM), WS_URL_OFF=URL_OFF, WS_URL_PREFIX=PREFIX)
        r = subprocess.run(["/bin/sh", "-c", ". %s\ncsso_reconcile_websso" % os.path.join(FILES, "reconcile-websso.sh")], capture_output=True, text=True, env=env, timeout=60)
        self.assertNotEqual(r.returncode, 0)

    def test_a_refused_removal_that_leaves_the_value_ours_is_a_failure(self):
        r, a = self.run_ws(base_obj(JSON_FORM, url=PREFIX + "abc123/"), False, FAIL_PATCH="reject")
        self.assertEqual(r.returncode, 1)
        self.assertIn("still ours", r.stderr)

    def test_a_refused_removal_after_somebody_changed_the_value_is_left_alone(self):
        r, a = self.run_ws(base_obj(JSON_FORM, url=PREFIX + "abc123/"), False, FAIL_PATCH="reject_changed")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("changed while this Job ran: left alone", r.stdout)

    def test_a_refused_removal_whose_second_read_fails_is_a_failure_not_a_change_by_somebody_else(self):
        r, a = self.run_ws(base_obj(JSON_FORM, url=PREFIX + "abc123/"), False, FAIL_PATCH="reject", REREAD_FAIL="1")
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not be read again", r.stderr)
        self.assertNotIn("left alone", r.stdout)

    def test_a_setting_removal_whose_second_read_fails_is_a_failure(self):
        r, a = self.run_ws(base_obj(JSON_FORM, url="https://other.example/"), False, FAIL_PATCH="reject", REREAD_FAIL="1")
        self.assertEqual(r.returncode, 1)
        self.assertIn("removing WEBSSO_DEFAULT", r.stderr); self.assertIn("could not be read again", r.stderr)


LINK_KUBECTL = r'''#!/bin/sh
echo "$@" >> "$LOG"
c=$(cat "$COUNT" 2>/dev/null || echo 0)
case "$*" in
 *identityprojects*) c=$((c+1)); echo $c > "$COUNT"; if [ "$c" -ge "${ID_AFTER:-1}" ]; then printf '%s' "$PID"; fi; exit 0;;
 *WEBSSO_DEFAULT_REDIRECT*) printf '%s' "$REDIR"; exit 0;;
 *"jsonpath={.spec.console.url}"*) printf '%s' "$HAVE"; exit 0;;
esac
exit 0'''


def render_link_script():
    base = ["--set", "keycloakDatabase.imageName=registry.example.test/postgresql:17@sha256:" + "0" * 64, "--set", "baseHost=tenant.example.com",
            "--set", "openstack.project=p", "--set", "openstack.osInterface=internal", "--set", "openstack.underlayMTU=1460",
            "--set", "openstack.compositionVersion=0.3.80", "--set", "mfa.username=u", "--set", "mfa.adminGroup=g",
            "--set", "openstack.console.websso.enabled=true"]
    d = tempfile.mkdtemp()
    shutil.copytree(CHART, os.path.join(d, "c"))
    cy = os.path.join(d, "c", "Chart.yaml"); t = open(cy).read().replace("CHART_VERSION", "0.0.0"); open(cy, "w").write(t)
    out = subprocess.run(["helm", "template", "t", os.path.join(d, "c")] + base, capture_output=True, text=True)
    shutil.rmtree(d)
    assert out.returncode == 0, out.stderr[:300]
    for doc in yaml.safe_load_all(out.stdout):
        if doc and doc["kind"] == "ConfigMap" and "[console-link]" in (doc.get("data") or {}).get("run.sh", ""): return doc["data"]["run.sh"]
    raise AssertionError("no link script in the render")


class LinkJob(unittest.TestCase):
    @classmethod
    def setUpClass(cls): cls.script = render_link_script()

    def run_job(self, pid, redir, have, id_after=1):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d)
        k = os.path.join(d, "kubectl"); open(k, "w").write(LINK_KUBECTL); os.chmod(k, 0o755)
        log = os.path.join(d, "log"); open(log, "w").close()
        open(os.path.join(d, "s.sh"), "w").write(self.script.replace("sleep 5", "sleep 0"))
        env = dict(os.environ, PATH=d + ":" + os.environ["PATH"], LOG=log, COUNT=os.path.join(d, "count"), PID=pid, REDIR=redir, HAVE=have, ID_AFTER=str(id_after))
        r = subprocess.run(["sh", os.path.join(d, "s.sh")], capture_output=True, text=True, env=env, timeout=120)
        patches = [x for x in open(log).read().splitlines() if " patch " in " " + x + " "]
        return r, patches

    def test_the_id_is_there_later_and_gets_written(self):
        r, p = self.run_job("abc123", "true", "", id_after=4)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(p), 1); self.assertIn("/auth/switch/abc123/", p[0])

    def test_the_id_never_comes_ends_quietly_and_says_it_runs_again_when_the_id_appears(self):
        r, p = self.run_job("", "true", "")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(p, [])
        self.assertIn("runs again when the project's id appears", r.stdout)

    def test_without_the_redirect_settings_nothing_is_written(self):
        r, p = self.run_job("abc123", "", "")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(p, [])
        self.assertIn("does not hold the Horizon redirect settings", r.stdout)

    def test_the_same_value_is_not_patched(self):
        r, p = self.run_job("abc123", "true", "https://horizon.tenant.example.com/auth/switch/abc123/")
        self.assertEqual(p, [])

    def test_another_value_is_patched(self):
        r, p = self.run_job("abc123", "true", "https://horizon.tenant.example.com/auth/switch/old/")
        self.assertEqual(len(p), 1)


if __name__ == "__main__":
    unittest.main()
