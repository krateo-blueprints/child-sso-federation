import importlib.util, pathlib, unittest

SRC = pathlib.Path(__file__).resolve().parents[1] / "helm/child-sso-federation/files/mfa/build-user.py"
spec = importlib.util.spec_from_file_location("build_user", SRC)
bu = importlib.util.module_from_spec(spec); spec.loader.exec_module(bu)


class FakeKC:
    """Mocked Keycloak admin HTTP layer: groups keyed by path."""
    def __init__(self, groups): self.groups = dict(groups); self.calls = []; self.n = 0
    def __call__(self, m, p, b=None):
        self.calls.append((m, p, b))
        if m == "GET" and p.startswith("/group-by-path/"):
            path = "/" + p[len("/group-by-path/"):].replace("%2F", "/")
            return (200, {"id": self.groups[path], "path": path}, None) if path in self.groups else (404, "not found", None)
        if m == "POST" and p == "/groups":
            self.n += 1; self.groups["/" + b["name"]] = f"new{self.n}"
            return 201, None, f"http://kc/admin/realms/r/groups/new{self.n}"
        if m == "POST" and p.endswith("/children"):
            pid = p.split("/")[2]; parent = [k for k, v in self.groups.items() if v == pid][0]
            self.n += 1; self.groups[parent + "/" + b["name"]] = f"new{self.n}"
            return 201, None, f"http://kc/admin/realms/r/groups/new{self.n}"
        raise AssertionError((m, p))


class Normalize(unittest.TestCase):
    def test_forms(self):
        for given, want in [("admins", "/admins"), ("/admins", "/admins"), ("/acme/dev", "/acme/dev"),
                            ("acme/dev", "/acme/dev"), (" admins ", "/admins"), ("/acme/dev/", "/acme/dev")]:
            self.assertEqual(bu.normalize_group_path(given), want)
    def test_invalid(self):
        for bad in ["", "/", "//", "a//b", None]:
            with self.assertRaises(ValueError): bu.normalize_group_path(bad)


class Resolve(unittest.TestCase):
    def test_existing_bare_and_slash_resolve_the_same(self):
        for name in ("admins", "/admins"):
            kc = FakeKC({"/admins": "g1"})
            self.assertEqual(bu.resolve_group(kc, name), "g1")
            self.assertEqual([c[0] for c in kc.calls], ["GET"])
    def test_missing_top_level_is_created_with_its_bare_name(self):
        kc = FakeKC({})
        self.assertEqual(bu.resolve_group(kc, "admins"), "new1")
        self.assertIn(("POST", "/groups", {"name": "admins"}), kc.calls)
    def test_missing_nested_with_parent_is_created_as_child(self):
        kc = FakeKC({"/acme": "p1"})
        self.assertEqual(bu.resolve_group(kc, "/acme/dev"), "new1")
        self.assertIn(("POST", "/groups/p1/children", {"name": "dev"}), kc.calls)
    def test_missing_nested_without_parent_is_refused(self):
        kc = FakeKC({})
        with self.assertRaises(SystemExit) as e: bu.resolve_group(kc, "/acme/dev")
        self.assertIn("parent group /acme", str(e.exception))
        self.assertFalse([c for c in kc.calls if c[0] == "POST"])


if __name__ == "__main__":
    unittest.main()
