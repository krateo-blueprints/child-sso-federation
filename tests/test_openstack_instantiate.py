"""The Openstack CR instantiate job (templates/61-job-openstack-instantiate.yaml), run for real against a stand-in kubectl.

The chart is rendered with helm, run.sh and the manifest are taken from the rendered ConfigMap, and run.sh is executed with a
kubectl stand-in on PATH that keeps one Openstack object in a state directory. Cases: no CR (created, with the marker), a CR the
job made before (untouched), a foreign CR (the job fails and changes nothing), a CR from an older job without the marker with
openstack.adoptExisting (labelled only: the spec bytes are unchanged), and a CR with another creator value (never adopted).
"""
import os, shutil, stat, subprocess, tempfile, unittest, json
import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHART = os.path.join(ROOT, "helm", "child-sso-federation")
# the database image comes from the chart's own CI values: the one place it is written for tests and proofs
PIN = yaml.safe_load(open(os.path.join(CHART, "ci", "render-values.yaml")))["keycloakDatabase"]["imageName"]
BASE = ["--set", "keycloakDatabase.imageName=" + PIN, "--set", "baseHost=tenant.example.com", "--set", "openstack.project=p", "--set", "mfa.username=u",
        "--set", "mfa.adminGroup=g", "--set", "openstack.compositionVersion=0.3.77",
        "--set", "openstack.osInterface=internal", "--set", "openstack.underlayMTU=1460"]

KUBECTL = r'''#!/bin/sh
# stand-in kubectl: one Openstack object, kept in $STATE (spec = a file, labels = a file), every call logged
echo "$*" >> "$STATE/calls"
if [ "$1" = "-n" ]; then shift 2; fi
case "$1" in
  create)
    if [ -f "$STATE/spec" ]; then echo 'Error from server (AlreadyExists): openstacks.composition.krateo.io "openstack" already exists' >&2; exit 1; fi
    cp "$3" "$STATE/spec" 2>/dev/null || cp "$MANIFEST" "$STATE/spec"
    grep -q 'krateo.io/created-by: child-sso-federation' "$STATE/spec" && echo child-sso-federation > "$STATE/label"
    exit 0 ;;
  annotate)   # --local -f FILE KEY=VALUE -o yaml: prints the manifest with the annotation, asks no server
    awk -v kv="$5" '{print} /^metadata:$/ && !d {split(kv, a, "="); print "  annotations: {" a[1] ": " a[2] "}"; d=1}' "$MANIFEST"; exit 0 ;;
  label)
    echo "$4" | sed 's/^krateo.io\/created-by=//' > "$STATE/label"; exit 0 ;;
  get)
    if [ "$2" = "crd" ]; then
      case "$*" in *served*) echo true ;; *Established*) echo True ;; esac; exit 0
    fi
    if [ "$2" = configmap ]; then
      [ -f "$STATE/noread" ] && { echo 'Error from server (Forbidden): configmaps is forbidden' >&2; exit 1; }
      if [ -f "$STATE/account" ]; then cat "$STATE/account"; else printf subject; fi; exit 0
    fi
    case "$*" in *"-o name"*) [ -f "$STATE/spec" ] && exit 0; echo 'Error from server (NotFound): openstack not found' >&2; exit 1 ;; esac
    [ -f "$STATE/label" ] && tr -d '\n' < "$STATE/label"; exit 0 ;;
esac
echo "unexpected kubectl $*" >&2; exit 2
'''


def render(*extra):
    tmp = tempfile.mkdtemp()
    chart = os.path.join(tmp, "chart")
    shutil.copytree(CHART, chart)
    p = os.path.join(chart, "Chart.yaml")
    txt = open(p).read().replace("CHART_VERSION", "0.0.0")
    open(p, "w").write(txt)
    r = subprocess.run(["helm", "template", "t", chart, *BASE, *extra, "-s", "templates/61-job-openstack-instantiate.yaml"],
                       capture_output=True, text=True)
    shutil.rmtree(tmp)
    assert r.returncode == 0, r.stderr
    return [d for d in yaml.safe_load_all(r.stdout) if d]


class Instantiate(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)
        self.state = os.path.join(self.dir, "state"); os.mkdir(self.state)
        os.mkdir(os.path.join(self.dir, "bin"))
        k = os.path.join(self.dir, "bin", "kubectl")
        open(k, "w").write(KUBECTL); os.chmod(k, os.stat(k).st_mode | stat.S_IEXEC)

    def run_job(self, *extra, spec=None, label=None):
        docs = render(*extra)
        cm = next(d for d in docs if d["kind"] == "ConfigMap")
        manifest = os.path.join(self.dir, "openstack.yaml"); open(manifest, "w").write(cm["data"]["openstack.yaml"])
        script = os.path.join(self.dir, "run.sh"); open(script, "w").write(cm["data"]["run.sh"])
        if spec is not None:
            open(os.path.join(self.state, "spec"), "w").write(spec)
        if label is not None:
            open(os.path.join(self.state, "label"), "w").write(label)
        env = dict(os.environ, PATH=os.path.join(self.dir, "bin") + ":" + os.environ["PATH"], STATE=self.state, MANIFEST=manifest)
        r = subprocess.run(["/bin/sh", script], capture_output=True, text=True, env=env)
        calls = open(os.path.join(self.state, "calls")).read().splitlines() if os.path.exists(os.path.join(self.state, "calls")) else []
        # the CRD wait asks for the served version and Established first; the tests below are about writes
        calls = [c for c in calls if not c.startswith("get crd ")]
        return r, calls, docs

    def read(self, name):
        p = os.path.join(self.state, name)
        return open(p).read() if os.path.exists(p) else None

    def test_manifest_carries_the_marker_and_the_script_creates(self):
        docs = render()
        cm = next(d for d in docs if d["kind"] == "ConfigMap")
        cr = yaml.safe_load(cm["data"]["openstack.yaml"])
        self.assertEqual(cr["metadata"]["labels"], {"krateo.io/created-by": "child-sso-federation"})
        self.assertIn("kubectl create -f", cm["data"]["run.sh"])
        self.assertNotIn("kubectl apply", cm["data"]["run.sh"])

    def test_no_cr_creates_it_with_the_marker(self):
        r, calls, _ = self.run_job()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.read("label").strip(), "child-sso-federation")
        self.assertTrue([c for c in calls if " get " not in c and "annotate --local" not in c][0].startswith("create -f"), calls)
        self.assertEqual(yaml.safe_load(self.read("spec"))["metadata"]["annotations"], {"child-sso-federation.krateo.io/account-id": "subject"})

    def account(self, name, value=""):
        open(os.path.join(self.state, name), "w").write(value)

    def test_accounts_by_user_name_no_mark(self):
        self.account("account", "username")
        r, calls, _ = self.run_job()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("annotations", yaml.safe_load(self.read("spec"))["metadata"])

    def test_state_missing_or_unreadable_creates_nothing(self):
        for name, value, extra, text in (("account", "", ["--set", "waitTimeoutSeconds=0"], "TIMEOUT"), ("account", "x", [], "unknown value"),
                                         ("noread", "", [], "cannot read the ConfigMap csso-account-id")):
            self.account(name, value)
            r, calls, _ = self.run_job(*extra)
            self.assertEqual(r.returncode, 1, r.stdout)
            self.assertIn(text, r.stderr)
            self.assertIn("was not created", r.stderr)
            self.assertIsNone(self.read("spec"))

    def test_own_cr_is_untouched(self):
        r, calls, _ = self.run_job(spec="SPEC-BEFORE", label="child-sso-federation")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.read("spec"), "SPEC-BEFORE")
        self.assertFalse([c for c in calls if " label " in c or "apply" in c or "patch" in c], calls)

    def test_foreign_cr_fails_and_changes_nothing(self):
        r, calls, _ = self.run_job(spec="FOREIGN")
        self.assertEqual(r.returncode, 1)
        self.assertIn("exists in krateo-system that this chart did not create", r.stderr)
        self.assertIn("were NOT applied", r.stderr)
        self.assertEqual(self.read("spec"), "FOREIGN")
        self.assertIsNone(self.read("label"))
        self.assertFalse([c for c in calls if " label " in c or "apply" in c or "patch" in c], calls)

    def test_adopt_labels_only(self):
        r, calls, _ = self.run_job("--set", "openstack.adoptExisting=true", spec="OLD-JOB-SPEC")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.read("spec"), "OLD-JOB-SPEC")
        self.assertEqual(self.read("label").strip(), "child-sso-federation")
        self.assertEqual(len([c for c in calls if " label " in c]), 1, calls)
        self.assertFalse([c for c in calls if "apply" in c or "patch" in c or "replace" in c], calls)

    def test_adopt_does_not_take_over_another_creator(self):
        r, calls, _ = self.run_job("--set", "openstack.adoptExisting=true", spec="FOREIGN", label="someone-else")
        self.assertEqual(r.returncode, 1)
        self.assertEqual(self.read("label"), "someone-else")

    def test_role_can_patch_only_when_adopting(self):
        def verbs(*extra):
            role = next(d for d in render(*extra) if d["kind"] == "Role")
            return role["rules"][0]["verbs"]
        self.assertNotIn("patch", verbs())
        self.assertIn("patch", verbs("--set", "openstack.adoptExisting=true"))

class ExistingCustomer(Instantiate):
    def test_existing_ours_without_the_switch_ends_at_once_without_waiting_for_the_crd(self):
        # the stand-in answers "get crd" with nothing served, as a platform that has moved on would: the old behaviour (exit 0) must stay
        k = os.path.join(self.dir, "bin", "kubectl")
        txt = open(k).read().replace('case "$*" in *served*) echo true ;; *Established*) echo True ;; esac; exit 0', 'exit 0')
        open(k, "w").write(txt)
        r, calls, _ = self.run_job(spec="SPEC-BEFORE", label="child-sso-federation")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("nothing to do", r.stdout)
        self.assertFalse([c for c in calls if c.startswith("create") or "apply" in c or "patch" in c], calls)

    def test_existing_ours_with_the_switch_waits_for_the_crd(self):
        r, calls, _ = self.run_job("--set", "openstack.reconcileOwnedFields=true", spec="SPEC-BEFORE", label="child-sso-federation")
        self.assertNotIn("nothing to do", r.stdout)


class OwnedFields(unittest.TestCase):
    """files/owned-fields.json is the second statement of the audit block the CR carries: the two must say the same."""

    def cr(self, *extra):
        cm = next(d for d in render(*extra) if d["kind"] == "ConfigMap")
        return yaml.safe_load(cm["data"]["openstack.yaml"])

    def test_audit_block_equals_owned_fields_in_both_modes(self):
        import copy
        fields = json.load(open(os.path.join(CHART, "files", "owned-fields.json")))
        for mode in ([], ["--set", "identityProvider.mode=external", "--set", "identityProvider.external.issuer=https://kc.example.com/realms/r",
                          "--set", "identityProvider.external.clientId=c", "--set", "identityProvider.external.group=g"]):
            off = self.cr(*mode)
            on = self.cr(*mode, "--set", "openstack.auditNotifications.enabled=true")
            rebuilt = copy.deepcopy(off)
            for f in fields:
                d = rebuilt
                for k in f["path"][:-1]:
                    d = d.setdefault(k, {})
                d[f["path"][-1]] = f["value"]
            self.assertEqual(rebuilt, on, mode)
            # and nothing else differs between on and off
            for f in fields:
                d = off
                for k in f["path"][:-1]:
                    d = d.get(k, {})
                self.assertNotIn(f["path"][-1], d, f["path"])



if __name__ == "__main__":
    unittest.main()
