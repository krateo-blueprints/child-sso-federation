#!/usr/bin/env python3
"""Is the realm fixture of the sign-in proof older than the realm chart the platform rolls out?

  check-realm-fixture-fresh.py            prints a GitHub warning when the sign-in flows of the newest released krateo-keycloak-realm chart differ from the
                                          ones of the version the fixture was made from; exit 0 (a pull request is only warned)
  check-realm-fixture-fresh.py --fail     the same, exit 1 (the weekly scheduled run fails: "regenerate the fixture")
  check-realm-fixture-fresh.py --version X.Y.Z   compare with that version instead of the newest

What is compared: the two chart templates that define the flows (templates/realmflow.yaml and templates/stepupladder.yaml), by SHA-256, between the
fixture's version (_source.version) and the newest release. The chart's values are not compared (a changed default of a flow switch would not be seen),
and nor is the Keycloak image. Charts are read anonymously from ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm.
"""
import glob, hashlib, io, json, os, re, sys, tarfile, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REPO = "krateo-blueprints/charts/krateo-keycloak-realm"
FILES = ("templates/realmflow.yaml", "templates/stepupladder.yaml")


def get(url, token=None, accept=None):
    h = {}
    if token: h["Authorization"] = "Bearer " + token
    if accept: h["Accept"] = accept
    return urllib.request.urlopen(urllib.request.Request(url, headers=h), timeout=60).read()


def token():
    return json.loads(get(f"https://ghcr.io/token?scope=repository:{REPO}:pull"))["token"]


def newest(tok):
    tags = json.loads(get(f"https://ghcr.io/v2/{REPO}/tags/list?n=5000", tok))["tags"]
    rel = [t for t in tags if re.fullmatch(r"\d+\.\d+\.\d+", t)]
    return max(rel, key=lambda t: tuple(map(int, t.split("."))))


def flow_hash(tok, version):
    m = json.loads(get(f"https://ghcr.io/v2/{REPO}/manifests/{version}", tok, "application/vnd.oci.image.manifest.v1+json"))
    layer = next(l["digest"] for l in m["layers"] if "tar" in l["mediaType"])
    tgz = tarfile.open(fileobj=io.BytesIO(get(f"https://ghcr.io/v2/{REPO}/blobs/{layer}", tok)), mode="r:gz")
    h = hashlib.sha256()
    for f in FILES:
        try:
            h.update(tgz.extractfile(f"krateo-keycloak-realm/{f}").read())
        except KeyError:
            h.update(b"MISSING " + f.encode())   # a chart without that template (an older one) differs from one with it
    return h.hexdigest()


def main():
    fixtures = sorted(glob.glob(os.path.join(ROOT, "hack/ci/main-keycloak-proof/fixtures/realm-flow-*.json")))
    if len(fixtures) != 1:
        sys.exit(f"exactly one realm fixture is allowed, found {len(fixtures)}")
    mine = json.load(open(fixtures[0]))["_source"]["version"]
    tok = token()
    want = sys.argv[sys.argv.index("--version") + 1] if "--version" in sys.argv else newest(tok)
    a, b = flow_hash(tok, mine), flow_hash(tok, want)
    if a == b:
        print(f"ok: the flow templates of krateo-keycloak-realm {want} are the ones of the fixture's version {mine}")
        return 0
    msg = (f"the sign-in flows of krateo-keycloak-realm {want} differ from the fixture's version {mine}: the sign-in proof tests the old flows. "
           f"Regenerate the fixture (hack/ci/main-keycloak-proof/reduce-realm-export.py, see its header).")
    print(("::error::" if "--fail" in sys.argv else "::warning::") + msg)
    return 1 if "--fail" in sys.argv else 0


if __name__ == "__main__":
    sys.exit(main())
