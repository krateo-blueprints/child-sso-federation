"""`helm lint` with no values, as the workflow runs it: `required` only logs there and goes on with an empty value, so a template
that compares an empty Openstack version (semverCompare) stops with "invalid semantic version". The chart must lint clean."""
import os, re, shutil, subprocess, tempfile, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHART = os.path.join(ROOT, "helm", "child-sso-federation")


@unittest.skipUnless(shutil.which("helm"), "helm is not installed")
class LintWithoutValues(unittest.TestCase):
    def test_lint_without_values_passes(self):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d)
        c = os.path.join(d, "child-sso-federation"); shutil.copytree(CHART, c)
        p = os.path.join(c, "Chart.yaml")
        t = open(p).read(); open(p, "w").write(t.replace("CHART_VERSION", "0.0.0"))
        r = subprocess.run(["helm", "lint", c], capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("invalid semantic version", r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
