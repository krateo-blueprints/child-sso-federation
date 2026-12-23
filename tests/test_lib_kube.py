"""files/lib-kube.sh, the functions the preflight Job (10) and the Openstack instantiate Job (61) share, run for real against a stand-in kubectl.

csso_first_apply: the type is unknown for a while (the answers a real API server gives before discovery has caught up with a freshly served
CRD) and then the command succeeds; ONE real refusal ends at once (the command ran once); a type that never appears ends after the limit.
csso_wait_crd: served and Established both required; a definition that appears late is waited for; one that never appears times out.
"""
import os, shutil, stat, subprocess, tempfile, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LIB = os.path.join(ROOT, "helm", "child-sso-federation", "files", "lib-kube.sh")

# kubectl stand-in. apply/create: the first $UNKNOWN_TIMES calls answer with $UNKNOWN_MSG, later ones with $FINAL_MSG (exit $FINAL_RC).
# get crd: served after $SERVED_AFTER calls, Established after $ESTABLISHED_AFTER calls (counted per question).
KUBECTL = r'''#!/bin/sh
n_file="$STATE/n.$1"; n=$(cat "$n_file" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "$n_file"
echo "$*" >> "$STATE/calls"
case "$1" in
  apply|create)
    if [ "$n" -le "${UNKNOWN_TIMES:-0}" ]; then echo "$UNKNOWN_MSG" >&2; exit 1; fi
    echo "$FINAL_MSG"; exit "${FINAL_RC:-0}" ;;
  get)
    q="served"; case "$*" in *Established*) q="est" ;; esac
    c_file="$STATE/n.get.$q"; c=$(cat "$c_file" 2>/dev/null || echo 0); c=$((c+1)); echo $c > "$c_file"
    if [ "$q" = served ]; then [ "$c" -gt "${SERVED_AFTER:-0}" ] && echo true; exit 0; fi
    [ "$c" -gt "${ESTABLISHED_AFTER:-0}" ] && echo True; exit 0 ;;
esac
exit 2
'''


class Lib(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, self.dir)
        self.state = os.path.join(self.dir, "state"); os.mkdir(self.state)
        os.mkdir(os.path.join(self.dir, "bin"))
        k = os.path.join(self.dir, "bin", "kubectl")
        open(k, "w").write(KUBECTL); os.chmod(k, os.stat(k).st_mode | stat.S_IEXEC)

    def sh(self, body, **env):
        e = dict(os.environ, PATH=os.path.join(self.dir, "bin") + ":" + os.environ["PATH"], STATE=self.state,
                 CSSO_POLL_SECONDS="1", FINAL_MSG="ok", UNKNOWN_MSG="x")
        e.update({k: str(v) for k, v in env.items()})
        return subprocess.run(["/bin/sh", "-c", ". " + LIB + "\nset -eu\n" + body], capture_output=True, text=True, env=e, timeout=60)

    def calls(self, verb):
        p = os.path.join(self.state, "n." + verb)
        return int(open(p).read()) if os.path.exists(p) else 0

    def test_type_unknown_for_a_while_then_succeeds(self):
        for msg in ('error: resource mapping not found for name: "o" namespace: "n" from "f": no matches for kind "Openstack" in version "composition.krateo.io/v0-3-77"',
                    'error: the server doesn\'t have a resource type "openstacks"',
                    'Error from server (NotFound): the server could not find the requested resource',
                    'Error from server (ServiceUnavailable): error when creating "f": Resource kind composition.krateo.io/v0-3-77, Kind=Openstack not found'):
            self.setUp()
            r = self.sh('csso_first_apply kubectl create -f x; echo "rc=$? out=$CSSO_OUT"', UNKNOWN_TIMES=2, UNKNOWN_MSG=msg)
            self.assertIn("rc=0 out=ok", r.stdout, r.stderr)
            self.assertEqual(self.calls("create"), 3, msg)

    def test_one_real_refusal_ends_at_once(self):
        for msg in ('Error from server (Forbidden): openstacks is forbidden', 'Error from server (Invalid): field not declared in schema',
                    'Error from server (AlreadyExists): openstacks.composition.krateo.io "openstack" already exists',
                    'Error from server (NotFound): namespaces "x" not found'):
            self.setUp()
            r = self.sh('csso_first_apply kubectl create -f x || echo "rc=$?"; echo "out=$CSSO_OUT"', UNKNOWN_TIMES=99, UNKNOWN_MSG=msg)
            self.assertIn("rc=1", r.stdout, r.stderr)
            self.assertIn("out=" + msg, r.stdout)
            self.assertEqual(self.calls("create"), 1, msg)

    def test_a_type_that_never_appears_ends_after_the_limit(self):
        r = self.sh('csso_first_apply kubectl apply -f x || echo "rc=$?"', UNKNOWN_TIMES=999, UNKNOWN_MSG='no matches for kind "X"', CSSO_RETRY_SECONDS=3)
        self.assertIn("rc=1", r.stdout, r.stderr)
        n = self.calls("apply")
        self.assertTrue(2 <= n <= 6, n)

    def test_apply_or_die_prints_and_exits(self):
        r = self.sh('csso_apply_or_die kubectl apply -f x; echo after')
        self.assertEqual((r.returncode, r.stdout.split()), (0, ["ok", "after"]))
        r = self.sh('csso_apply_or_die kubectl apply -f x; echo after', UNKNOWN_TIMES=9, UNKNOWN_MSG="denied", FINAL_RC=1)
        self.assertEqual(r.returncode, 1); self.assertNotIn("after", r.stdout); self.assertIn("denied", r.stderr)

    def test_wait_needs_served_and_established(self):
        r = self.sh('csso_wait_crd c.example v1 30; echo done', SERVED_AFTER=2, ESTABLISHED_AFTER=2)
        self.assertEqual(r.returncode, 0, r.stderr); self.assertIn("done", r.stdout)
        self.assertGreater(self.calls("get"), 3)
        # served, but never Established: the wait does not end early
        self.setUp()
        r = self.sh('csso_wait_crd c.example v1 3 || echo "rc=$?"', SERVED_AFTER=0, ESTABLISHED_AFTER=999)
        self.assertIn("rc=1", r.stdout); self.assertIn("is not Established", r.stderr); self.assertNotIn("does not serve", r.stderr)

    def test_wait_times_out_when_the_version_never_appears(self):
        r = self.sh('csso_wait_crd c.example v9 3 || echo "rc=$?"', SERVED_AFTER=999)
        self.assertIn("rc=1", r.stdout); self.assertIn("does not serve v9", r.stderr)


if __name__ == "__main__":
    unittest.main()
