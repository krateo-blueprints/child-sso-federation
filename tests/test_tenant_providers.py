"""files/tenant-service-user/providers.sh against a stand-in kubectl: switched on again while a removal stopped half way."""
import json, os, pathlib, shutil, subprocess, tempfile, unittest

D = pathlib.Path(__file__).resolve().parents[1] / "helm/child-sso-federation/files/tenant-service-user/providers.sh"
KUBECTL = r'''#!/usr/bin/env python3
import json, os, sys
d = os.environ["STATE"]; a = " ".join(sys.argv[1:]); st = json.load(open(d + "/s.json"))
def end(text="", rc=0):
    json.dump(st, open(d + "/s.json", "w")); print(text, end=""); sys.exit(rc)
open(d + "/log", "a").write(a + "\n")
if "jsonpath={.metadata.deletionTimestamp}" in a:
    if st["silent"]: st["silent"] -= 1; end("", 1)
    if st["old"]: st["old"] -= 1; end("2027-01-02T00:00:00Z")
    end()
if "tenant-removal=true" in a:
    if st["pods"]: st["pods"] -= 1; end("pod/csso-tenant-removal-x")
    end()
if "management-policy}" in a: end(st["policy"])
if "management-policy-" in a: st["policy"] = ""; end()
end("unexpected: " + a, 9)
'''


class Providers(unittest.TestCase):
    def sh(self, line, timeout=60, **st):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d, True); os.mkdir(d + "/bin")
        s = dict({"old": 0, "silent": 0, "pods": 0, "policy": ""}, **st)
        with open(d + "/s.json", "w") as f: json.dump(s, f)
        with open(d + "/bin/kubectl", "w") as f: f.write(KUBECTL)
        os.chmod(d + "/bin/kubectl", 0o755)
        r = subprocess.run(["sh", "-c", "set -eu\n. %s\n%s" % (D, line)], env=dict(os.environ, PATH=d + "/bin:" + os.environ["PATH"], STATE=d, CSSO_POLL_SECONDS="0"), capture_output=True, text=True, timeout=timeout)
        with open(d + "/s.json") as f: return r, json.load(f)

    def test_only_the_removals_policy_is_taken_back(self):
        r, s = self.sh("csso_tenant_resume n kogs one", policy="observe-delete"); self.assertEqual((r.returncode, s["policy"]), (0, ""))
        r, s = self.sh("csso_tenant_resume n kogs one", policy="observe"); self.assertEqual((r.returncode, s["policy"]), (0, "observe"))

    def test_a_composition_that_is_going_is_waited_for(self):
        r, s = self.sh("csso_tenant_settled n kogs one 60; echo then", old=3); self.assertEqual((r.returncode, s["old"]), (0, 0)); self.assertTrue(r.stdout.endswith("then\n"))

    def test_no_answer_is_not_gone(self):
        r, s = self.sh("csso_tenant_settled n kogs one 60; echo then", silent=2, old=1)
        self.assertEqual((r.returncode, s["silent"], s["old"]), (0, 0, 0)); self.assertEqual(r.stdout.count("waiting until"), 3)

    def test_a_removal_that_still_runs_is_waited_for(self):
        r, s = self.sh("csso_tenant_stopped n 60; echo then", pods=3); self.assertEqual((r.returncode, s["pods"]), (0, 0)); self.assertTrue(r.stdout.endswith("then\n"))

    def test_no_wait_is_without_an_end(self):
        for line, state, why in (("csso_tenant_settled n kogs one 0", {"old": 10**9}, "kogs one is still being deleted, since 2027-01-02T00:00:00Z"),
                                 ("csso_tenant_settled n kogs one 0", {"silent": 10**9}, "no answer from the cluster"),
                                 ("csso_tenant_stopped n 0", {"pods": 10**9}, "the removal's pod is not gone: pod/csso-tenant-removal-x")):
            with self.subTest(line=line, state=state):
                r, _ = self.sh(line + " || exit 1; echo then", **state); last = r.stderr.splitlines()[-1]
                self.assertEqual(r.returncode, 1); self.assertNotIn("then", r.stdout); self.assertIn("TIMEOUT after 0 s", last); self.assertIn(why, last); self.assertIn("delete the Job and upgrade the release", last)


if __name__ == "__main__":
    unittest.main()
