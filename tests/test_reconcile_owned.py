"""files/reconcile-owned.sh, switching the audit fields OFF, against a stand-in kubectl that holds one Openstack object.

The stand-in applies JSON patches (test + remove) to a state file. FAIL_PATCH makes every patch answer with an error: "forbidden" (a missing
right) or "testfail" (the guard's test failed, as the API server reports it). The Job must end with 1 on every error other than a failed test,
and must say honestly whether the object was changed. Needs jq.
"""
import json, os, shutil, stat, subprocess, tempfile, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FILES = os.path.join(ROOT, "helm", "child-sso-federation", "files")

KUBECTL = r'''#!/usr/bin/env python3
import json, os, sys
st = os.environ["STATE"]; a = sys.argv[1:]
if a[:1] == ["-n"]: a = a[2:]
obj = json.load(open(st))
# a cluster that serves two versions: with STRICT_RES the short name answers in an OLD version, which refuses the write
if os.environ.get("STRICT_RES") and len(a) > 1 and a[0] in ("get", "patch") and a[1].startswith("openstack") and a[1] != os.environ["STRICT_RES"]:
    print("the short name answers in an older version: refused by this stand-in", file=sys.stderr); sys.exit(1)
def save():
    obj["metadata"]["resourceVersion"] = str(int(obj["metadata"]["resourceVersion"]) + 1); json.dump(obj, open(st, "w"))
if a[0] == "get":
    if "jsonpath={.metadata.resourceVersion}" in a: print(obj["metadata"]["resourceVersion"], end=""); sys.exit(0)
    print(json.dumps(obj)); sys.exit(0)
if a[0] == "patch":
    mode = os.environ.get("FAIL_PATCH", "")
    if mode == "forbidden": print('Error from server (Forbidden): openstacks is forbidden: User cannot patch resource', file=sys.stderr); sys.exit(1)
    if mode == "testfail": print('The request is invalid: the server rejected our request: testing value /spec/x failed: test failed', file=sys.stderr); sys.exit(1)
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


def declared():
    return json.load(open(os.path.join(FILES, "owned-fields.json")))


def obj_with(fields, extra=None):
    o = {"apiVersion": "composition.krateo.io/v0-3-77", "kind": "Openstack", "metadata": {"name": "openstack", "namespace": "n", "resourceVersion": "10"}, "spec": {"componentValues": {"keystone": {"conf": {}}}}}
    for f in fields:
        d = o
        for k in f["path"][:-1]: d = d.setdefault(k, {})
        d[f["path"][-1]] = f["value"]
    if extra: o["spec"]["componentValues"]["keystone"]["conf"].setdefault("keystone", {}).setdefault("DEFAULT", {}).update(extra)
    return o


class Off(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, self.dir)
        os.mkdir(os.path.join(self.dir, "bin"))
        k = os.path.join(self.dir, "bin", "kubectl")
        with open(k, "w") as f: f.write(KUBECTL)
        os.chmod(k, os.stat(k).st_mode | stat.S_IEXEC)
        self.state = os.path.join(self.dir, "state.json")

    def run_off(self, obj, res="", **env):
        with open(self.state, "w") as f: json.dump(obj, f)
        e = dict(os.environ, PATH=os.path.join(self.dir, "bin") + ":" + os.environ["PATH"], STATE=self.state, **env)
        r = subprocess.run(["/bin/sh", "-c", ". %s\ncsso_reconcile_owned off %s n openstack %s" % (os.path.join(FILES, "reconcile-owned.sh"), os.path.join(FILES, "owned-fields.json"), res)],
                           capture_output=True, text=True, env=e, timeout=60)
        return r, json.load(open(self.state))

    def test_all_removed_exit_0_and_says_changed(self):
        r, after = self.run_off(obj_with(declared()))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("was changed", r.stdout)
        self.assertNotIn("logging", json.dumps(after)); self.assertNotIn("notification_format", json.dumps(after))

    def test_the_versioned_resource_is_the_one_used(self):
        res = "openstacks.v0-3-83.composition.krateo.io"
        r, after = self.run_off(obj_with(declared()), res=res, STRICT_RES=res)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("notification_format", json.dumps(after))

    def test_the_short_name_is_refused_where_several_versions_are_served(self):
        r, after = self.run_off(obj_with(declared()), STRICT_RES="openstacks.v0-3-83.composition.krateo.io")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(after, obj_with(declared()))

    def test_forbidden_ends_with_1_and_names_it(self):
        r, after = self.run_off(obj_with(declared()), FAIL_PATCH="forbidden")
        self.assertEqual(r.returncode, 1)
        self.assertIn("FAILED", r.stderr); self.assertIn("Forbidden", r.stderr)
        self.assertIn("NOT switched off", r.stderr)
        self.assertIn("changed nothing", r.stdout)       # the honest last line: nothing was removed

    def test_failed_test_is_left_alone_exit_0_and_named(self):
        # the object looks removable when read, the guard's test then fails (the value changed meanwhile), and the re-read shows the declared value
        # changed by then: simulate by a state whose values differ from the declared ones
        o = obj_with(declared()); o["spec"]["componentValues"]["keystone"]["conf"]["keystone"]["DEFAULT"]["notification_format"] = "json"
        r, after = self.run_off(o)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("left alone", r.stdout); self.assertIn("somebody else's now", r.stdout)
        self.assertEqual(after["spec"]["componentValues"]["keystone"]["conf"]["keystone"]["DEFAULT"]["notification_format"], "json")

    def test_nothing_of_ours_left_says_not_changed(self):
        o = obj_with(declared())
        for f in declared():   # every value is somebody else's
            d = o
            for k in f["path"][:-1]: d = d[k]
            d[f["path"][-1]] = "other"
        r, _ = self.run_off(o)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("changed nothing", r.stdout); self.assertNotIn("was changed", r.stdout)

    def test_a_path_still_declared_after_a_silent_failure_ends_with_1(self):
        # a patch that "succeeds" but removes nothing: the final read must catch it
        k = os.path.join(self.dir, "bin", "kubectl")
        txt = open(k).read().replace("    save(); sys.exit(0)\nsys.exit(2)", "    sys.exit(0)\nsys.exit(2)")
        with open(k, "w") as f: f.write(txt)
        r, _ = self.run_off(obj_with(declared()))
        self.assertEqual(r.returncode, 1)
        self.assertIn("still holds the declared value", r.stderr)


if __name__ == "__main__":
    unittest.main()
