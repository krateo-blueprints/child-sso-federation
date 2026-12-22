"""files/realm-keystone-groups.sh with a fake curl: exactly one group with exactly that name is requested, whatever the name holds,
and an existing mapper 'groups' with another full.path is updated (and said), not left as it is."""
import json, os, pathlib, stat, subprocess, tempfile, unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "helm/child-sso-federation/files/realm-keystone-groups.sh"

FAKE_CURL = r'''#!/usr/bin/env python3
import json, os, sys
a = sys.argv[1:]
method, body, url, want_code = "GET", None, None, False
i = 0
while i < len(a):
    x = a[i]
    if x == "-X": method = a[i + 1]; i += 2; continue
    if x in ("-H", "-o", "-w"):
        if x == "-w": want_code = True
        i += 2; continue
    if x in ("-d", "--data-binary"): body = a[i + 1]; i += 2; continue
    if x.startswith("-"): i += 1; continue
    url = x; i += 1
with open(os.environ["FAKE_LOG"], "a") as f:
    f.write(json.dumps({"method": method, "url": url, "body": body}) + "\n")
if method == "GET" and "clients?clientId=keystone" in url:
    print(json.dumps([{"id": "KUUID"}]))
elif method == "GET" and url.endswith("/protocol-mappers/models"):
    print(os.environ.get("FAKE_MAPPERS", "[]"))
elif method == "POST" and url.endswith("/groups"):
    print(os.environ.get("FAKE_GROUP_CODE", "201") if want_code else "", end="")
elif want_code:
    print("200", end="")
'''


def run(names, full_path="false", mappers=None, group_code="201"):
    with tempfile.TemporaryDirectory() as d:
        d = pathlib.Path(d)
        (d / "bin").mkdir()
        c = d / "bin" / "curl"
        c.write_text(FAKE_CURL)
        c.chmod(c.stat().st_mode | stat.S_IEXEC)
        (d / "groups.json").write_text(json.dumps(names))
        env = dict(os.environ, PATH=f"{d / 'bin'}:{os.environ['PATH']}", FAKE_LOG=str(d / "log"), KC="http://kc", REALM="r", TOKEN="t",
                   FULL_PATH=full_path, GROUPS_FILE=str(d / "groups.json"), FAKE_GROUP_CODE=group_code)
        if mappers is not None:
            env["FAKE_MAPPERS"] = json.dumps(mappers)
        p = subprocess.run(["sh", str(SCRIPT)], env=env, capture_output=True, text=True)
        log = [json.loads(l) for l in (d / "log").read_text().splitlines()] if (d / "log").exists() else []
        return p, log


def posts_to_groups(log):
    return [json.loads(c["body"])["name"] for c in log if c["method"] == "POST" and c["url"].endswith("/groups")]


class Groups(unittest.TestCase):
    def test_every_name_is_exactly_one_group_with_exactly_that_name(self):
        names = ["OpenStack users", "a$b", "x`id`", "ünï cödé", "star*", "a&b", "$(touch /tmp/pwned)", "it's"]
        p, log = run(names)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(posts_to_groups(log), names)

    def test_existing_group_is_left_alone(self):
        p, log = run(["g"], group_code="409")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(posts_to_groups(log), ["g"])

    def test_a_refused_group_fails_the_job(self):
        p, _ = run(["g"], group_code="403")
        self.assertNotEqual(p.returncode, 0)


class Mapper(unittest.TestCase):
    def mapper(self, full_path, claim="groups", typ="oidc-group-membership-mapper"):
        return [{"id": "M1", "name": "groups", "protocol": "openid-connect", "protocolMapper": typ,
                 "config": {"claim.name": claim, "full.path": full_path}}]

    def writes(self, log):
        return [c for c in log if c["method"] in ("POST", "PUT") and "protocol-mappers" in c["url"]]

    def test_missing_mapper_is_created_with_the_full_path(self):
        p, log = run(["g"], full_path="true", mappers=[])
        self.assertEqual(p.returncode, 0, p.stderr)
        w = self.writes(log)
        self.assertEqual([c["method"] for c in w], ["POST"])
        self.assertEqual(json.loads(w[0]["body"])["config"]["full.path"], "true")

    def test_same_mapper_is_not_written(self):
        p, log = run(["g"], full_path="true", mappers=self.mapper("true"))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.writes(log), [])

    def test_different_full_path_is_updated_and_both_values_are_said(self):
        p, log = run(["g"], full_path="true", mappers=self.mapper("false"))
        self.assertEqual(p.returncode, 0, p.stderr)
        w = self.writes(log)
        self.assertEqual([c["method"] for c in w], ["PUT"])
        self.assertTrue(w[0]["url"].endswith("/protocol-mappers/models/M1"))
        sent = json.loads(w[0]["body"])
        self.assertEqual((sent["id"], sent["config"]["full.path"]), ("M1", "true"))
        self.assertIn("full.path 'false'", p.stdout)
        self.assertIn("full.path 'true'", p.stdout)

    def test_different_claim_name_is_updated(self):
        p, log = run(["g"], mappers=self.mapper("false", claim="roles"))
        self.assertEqual([c["method"] for c in self.writes(log)], ["PUT"])


if __name__ == "__main__":
    unittest.main()
