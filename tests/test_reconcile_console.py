"""files/reconcile-console.sh, csso_reconcile_console: the console's second factor on an EXISTING Openstack object, against a stand-in kubectl.

The stand-in holds one object. `apply --server-side` merges the applied object into it leaf by leaf (as server-side apply does for the fields
named); `patch --type=json` runs test and remove. The text under test is the Keystone site that files/openstack-cr-external.yaml really carries.
Needs jq.
"""
import json, os, re, shutil, stat, subprocess, tempfile, unittest
import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FILES = os.path.join(ROOT, "helm", "child-sso-federation", "files")
TOK = ["openstack_auth.plugin.token.TokenPlugin"]

KUBECTL = r'''#!/usr/bin/env python3
import json, os, sys
st = os.environ["STATE"]; a = sys.argv[1:]
if a[:1] == ["-n"]: a = a[2:]
obj = json.load(open(st))
# a cluster that serves two versions: the short name answers in the OLD one, which has no spec.console.requiresAcr; only the
# version-qualified resource answers in the new one
RES = "openstacks.v0-3-83.composition.krateo.io"
if len(a) > 1 and a[0] in ("get", "patch") and a[1].startswith("openstack") and a[1] != RES:
    print("the short name answers in an older version: refused by this stand-in", file=sys.stderr); sys.exit(1)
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
if a[0] == "get" and os.environ.get("BUMP_RV") and "jsonpath={.metadata.resourceVersion}" in a:
    save()
if a[0] == "get":
    if "jsonpath={.metadata.resourceVersion}" in a: print(obj["metadata"]["resourceVersion"], end=""); sys.exit(0)
    print(json.dumps(obj)); sys.exit(0)
if a[0] == "apply":
    if os.environ.get("FAIL_APPLY"): print("Error from server (Forbidden): cannot apply", file=sys.stderr); sys.exit(1)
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
        else: del d[keys[-1]]
    save(); sys.exit(0)
sys.exit(2)
'''


def external_cr():
    txt = open(os.path.join(FILES, "openstack-cr-external.yaml")).read().replace("__HORIZON_CA__", "")
    return yaml.safe_load(txt)


def obj_from(cr):
    o = {"apiVersion": "composition.krateo.io/v0-3-82", "kind": "Openstack", "metadata": {"name": "openstack", "namespace": "n", "resourceVersion": "10"}, "spec": cr["spec"]}
    return o


class Console(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, self.dir)
        os.mkdir(os.path.join(self.dir, "bin"))
        k = os.path.join(self.dir, "bin", "kubectl")
        with open(k, "w") as f: f.write(KUBECTL)
        os.chmod(k, os.stat(k).st_mode | stat.S_IEXEC)
        self.state = os.path.join(self.dir, "state.json")
        self.base = obj_from(external_cr())
        self.ws0 = self.base["spec"]["componentValues"]["keystone"]["conf"]["wsgi_keystone"]

    def run_console(self, obj, level, **env):
        with open(self.state, "w") as f: json.dump(obj, f)
        e = dict(os.environ, PATH=os.path.join(self.dir, "bin") + ":" + os.environ["PATH"], STATE=self.state, **env)
        r = subprocess.run(["/bin/sh", "-c", '. %s\ncsso_reconcile_console "$1" n openstack openstacks.v0-3-83.composition.krateo.io' % os.path.join(FILES, "reconcile-console.sh"), "sh", level],
                           capture_output=True, text=True, env=e, timeout=60)
        return r, json.load(open(self.state))

    @staticmethod
    def ws(o): return o["spec"]["componentValues"]["keystone"]["conf"]["wsgi_keystone"]

    @staticmethod
    def raw(o): return o["spec"]["componentValues"]["horizon"]["conf"]["horizon"]["local_settings"]["config"]["raw"]

    def test_empty_level_and_nothing_of_ours_changes_nothing(self):
        r, after = self.run_console(self.base, "")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(after["metadata"]["resourceVersion"], "10")
        self.assertIn("changed nothing", r.stdout)
        self.assertEqual(after, self.base)

    def test_set_later_arrives_in_two_locations_only(self):
        r, after = self.run_console(self.base, "gold")
        self.assertEqual(r.returncode, 0, r.stderr)
        w = self.ws(after)
        self.assertEqual(len(re.findall(r"Require claim acr:gold\n", w)), 2)
        # the redirect_uri location keeps valid-user
        m = re.search(r'<Location ~ "[^"]*/redirect_uri">\s*\n\s*Require valid-user', w)
        self.assertIsNotNone(m)
        self.assertEqual(self.raw(after)["AUTHENTICATION_PLUGINS"], TOK)
        self.assertEqual(self.raw(after)["WEBSSO_USE_HTTP_REFERER"], 0)
        self.assertIn("was changed", r.stdout)
        # every other character of the text is the old one
        self.assertEqual(w.replace("Require claim acr:gold", "Require valid-user", 2), self.ws0)

    def test_emptied_gives_back_exactly_the_old_text(self):
        r, marked = self.run_console(self.base, "gold")
        self.assertEqual(r.returncode, 0, r.stderr)
        r, after = self.run_console(marked, "")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.ws(after), self.ws0)                       # byte for byte, trailing newline included
        self.assertNotIn("AUTHENTICATION_PLUGINS", self.raw(after))
        self.assertEqual(self.raw(after), {"WEBSSO_USE_HTTP_REFERER": 0})
        self.assertEqual(after["spec"], self.base["spec"])

    def test_level_change_replaces_the_old_level(self):
        _, a = self.run_console(self.base, "gold")
        r, b = self.run_console(a, "platinum")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(re.findall(r"Require claim acr:platinum\n", self.ws(b))), 2)
        self.assertNotIn("gold", self.ws(b))

    def test_set_twice_is_quiet(self):
        _, a = self.run_console(self.base, "gold")
        rv = a["metadata"]["resourceVersion"]
        r, b = self.run_console(a, "gold")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(b["metadata"]["resourceVersion"], rv)
        self.assertIn("already", r.stdout); self.assertIn("changed nothing", r.stdout)

    def test_text_that_is_not_ours_is_an_error_not_a_silent_skip(self):
        o = json.loads(json.dumps(self.base))
        o["spec"]["componentValues"]["keystone"]["conf"]["wsgi_keystone"] = "<VirtualHost *:5000>\n</VirtualHost>\n"
        r, after = self.run_console(o, "gold")
        self.assertEqual(r.returncode, 1)
        self.assertIn("NOT applied", r.stderr)
        self.assertEqual(after["metadata"]["resourceVersion"], "10")

    def test_no_text_with_a_level_is_an_error(self):
        o = json.loads(json.dumps(self.base)); del o["spec"]["componentValues"]["keystone"]["conf"]["wsgi_keystone"]
        r, _ = self.run_console(o, "gold")
        self.assertEqual(r.returncode, 1); self.assertIn("NOT applied", r.stderr)

    def test_a_refused_apply_ends_with_1(self):
        r, after = self.run_console(self.base, "gold", FAIL_APPLY="1")
        self.assertEqual(r.returncode, 1); self.assertIn("refused", r.stderr)
        self.assertEqual(after["metadata"]["resourceVersion"], "10")

    def test_somebody_elses_plugins_value_is_left_alone_when_emptied(self):
        _, a = self.run_console(self.base, "gold")
        self.raw(a)["AUTHENTICATION_PLUGINS"] = ["x.Other"]
        r, b = self.run_console(a, "")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.raw(b)["AUTHENTICATION_PLUGINS"], ["x.Other"]); self.assertIn("somebody else's", r.stdout)
        self.assertEqual(self.ws(b), self.ws0)

    def test_a_level_with_a_dot_counts_its_locations(self):
        r, after = self.run_console(self.base, "gold.v2")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(re.findall(r"Require claim acr:gold\.v2\n", self.ws(after))), 2)

    def test_other_text_of_the_site_survives(self):
        o = json.loads(json.dumps(self.base))
        o["spec"]["componentValues"]["keystone"]["conf"]["wsgi_keystone"] = self.ws0 + "# added by somebody\n"
        _, a = self.run_console(o, "gold")
        r, b = self.run_console(a, "")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.ws(b), self.ws0 + "# added by somebody\n")

    # ---- a location is judged as a whole (Apache reads several Require lines of one block as OR)
    def test_a_block_with_the_claim_and_valid_user_is_an_error(self):
        o = json.loads(json.dumps(self.base))
        w = self.ws0.replace("Require valid-user", "Require valid-user\n    Require valid-user", 1)   # the first browser block now has two active lines
        o["spec"]["componentValues"]["keystone"]["conf"]["wsgi_keystone"] = w
        r, after = self.run_console(o, "gold")
        self.assertEqual(r.returncode, 1); self.assertIn("NOT applied", r.stderr)
        self.assertEqual(after["metadata"]["resourceVersion"], "10")

    def test_a_third_websso_location_is_an_error(self):
        o = json.loads(json.dumps(self.base))
        w = self.ws0.replace("</VirtualHost>", '  <Location ~ "/v3/auth/OS-FEDERATION/websso/other">\n    Require valid-user\n  </Location>\n</VirtualHost>')
        o["spec"]["componentValues"]["keystone"]["conf"]["wsgi_keystone"] = w
        r, _ = self.run_console(o, "gold")
        self.assertEqual(r.returncode, 1); self.assertIn("NOT applied", r.stderr)

    def test_a_commented_require_line_does_not_count(self):
        o = json.loads(json.dumps(self.base))
        w = self.ws0.replace("Require valid-user", "# Require all granted\n              Require valid-user", 1)
        o["spec"]["componentValues"]["keystone"]["conf"]["wsgi_keystone"] = w
        r, a = self.run_console(o, "gold")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("# Require all granted", self.ws(a))      # the comment stays as it is
        r, b = self.run_console(a, "")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.ws(b), w)                          # and the old text, comment included, comes back exactly

    def test_emptying_a_block_with_two_lines_takes_every_claim_away(self):
        _, a = self.run_console(self.base, "gold")
        w = self.ws(a).replace("Require claim acr:gold", "Require claim acr:gold\n    Require valid-user", 1)
        a["spec"]["componentValues"]["keystone"]["conf"]["wsgi_keystone"] = w
        r, b = self.run_console(a, "")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("claim acr", self.ws(b))

    # ---- the same value as an ordinary setting of the object
    def test_the_setting_follows_the_level_and_is_emptied_with_it(self):
        r, a = self.run_console(self.base, "gold")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(a["spec"]["console"]["requiresAcr"], "gold")
        self.assertEqual(a["spec"]["console"]["label"], self.base["spec"]["console"]["label"])
        r, b = self.run_console(a, "")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("requiresAcr", b["spec"]["console"])

    def test_no_level_and_no_setting_leaves_the_setting_absent(self):
        r, a = self.run_console(self.base, "")
        self.assertNotIn("requiresAcr", a["spec"]["console"])

    def test_a_changed_level_changes_the_setting_with_the_lines(self):
        r, a = self.run_console(self.base, "gold")
        r, b = self.run_console(a, "silver")
        self.assertEqual(b["spec"]["console"]["requiresAcr"], "silver")
        self.assertEqual(len(re.findall(r"Require claim acr:silver\n", self.ws(b))), 2)

    def test_the_short_name_is_never_used(self):
        # called the old way (no resource given) the stand-in, which serves two versions, refuses: the step must be told the versioned resource
        with open(self.state, "w") as f: json.dump(self.base, f)
        e = dict(os.environ, PATH=os.path.join(self.dir, "bin") + ":" + os.environ["PATH"], STATE=self.state)
        r = subprocess.run(["/bin/sh", "-c", '. %s\ncsso_reconcile_console gold n openstack' % os.path.join(FILES, "reconcile-console.sh")],
                           capture_output=True, text=True, env=e, timeout=60)
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(json.load(open(self.state)), self.base)

    def test_a_refused_removal_that_leaves_the_value_ours_is_a_failure(self):
        r, a = self.run_console(self.base, "gold")
        r, b = self.run_console(a, "", FAIL_PATCH="reject")
        self.assertEqual(r.returncode, 1)
        self.assertIn("FAILED", r.stderr); self.assertIn("still", r.stderr)

    def test_a_refused_removal_after_somebody_changed_the_value_is_left_alone(self):
        r, a = self.run_console(self.base, "gold")
        r, b = self.run_console(a, "", FAIL_PATCH="reject_changed")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("left alone", r.stdout)

    def test_a_refused_removal_whose_second_read_fails_is_a_failure_not_a_change_by_somebody_else(self):
        r, a = self.run_console(self.base, "gold")
        r, b = self.run_console(a, "", FAIL_PATCH="reject", REREAD_FAIL="1")
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not be read again", r.stderr)
        self.assertNotIn("left alone", r.stdout)

    def test_the_plugin_removal_whose_second_read_fails_is_a_failure(self):
        r, a = self.run_console(self.base, "gold")
        r, b = self.run_console(a, "", FAIL_PATCH="reject", REREAD_FAIL="1", PASS_FIRST="1")
        self.assertEqual(r.returncode, 1)
        self.assertIn("AUTHENTICATION_PLUGINS FAILED", r.stderr); self.assertIn("could not be read again", r.stderr)

    def test_a_quiet_pass_does_not_claim_a_change_when_something_else_moves_the_resource_version(self):
        r, a = self.run_console(self.base, "gold")
        r, b = self.run_console(a, "gold", BUMP_RV="1")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("this step changed nothing", r.stdout)
        self.assertNotIn("was changed", r.stdout); self.assertNotIn("restart", r.stdout)


if __name__ == "__main__":
    unittest.main()
