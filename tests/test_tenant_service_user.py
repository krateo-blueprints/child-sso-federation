import json, re, pathlib, shutil, subprocess, unittest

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


if __name__ == "__main__":
    unittest.main()
