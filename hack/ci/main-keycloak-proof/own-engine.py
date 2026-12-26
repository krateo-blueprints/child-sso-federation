#!/usr/bin/env python3
"""identityProvider.mode own: the chart's role map run through Keystone's own mapping engine (keystone-manage mapping_engine).

usage: own-engine.py <child-sso-federation chart dir> <keystone container>      (the container only has to hold the keystone image)
Used by proof.py (inside the full proof) and on its own (a few minutes: one container, no Keycloak, no browser).
"""
import json, os, re, subprocess, sys, tempfile, shutil
import yaml

RESULTS = []


def result(case, ok, note=""):
    RESULTS.append(ok)
    print(f"PROOF-{case}: {'PASS' if ok else 'FAIL'} {note}", flush=True)


def render_own_mapping(chart):
    tmp = tempfile.mkdtemp()
    child = os.path.join(tmp, "child")
# the database image comes from the chart's own CI values: the one place it is written for tests and proofs
    PIN = yaml.safe_load(open(os.path.join(chart, "ci", "render-values.yaml")))["keycloakDatabase"]["imageName"]
    shutil.copytree(chart, child)
    p = os.path.join(child, "Chart.yaml")
    text = open(p).read()
    open(p, "w").write(text.replace("CHART_VERSION", "0.0.0"))
    vals = {"keycloak": {"source": "installer"}, "keycloakDatabase": {"imageName": PIN}, "baseHost": "proof.test", "tenantUser": {"username": ""},
            "openstack": {"compositionVersion": "0.3.77", "underlayMTU": 1460, "osInterface": "internal", "project": "tenant-project", "domain": "keycloak"},
            "mfa": {"username": "unused", "adminGroup": "unused"}, "inCluster": {"keystoneAuthUrl": "http://keystone:5000/v3"},
            "keystone": {"groups": {"member": "own-member", "reader": "own-reader"}}}
    vf = os.path.join(tmp, "v.yaml")
    yaml.safe_dump(vals, open(vf, "w"))
    r = subprocess.run(["helm", "template", "t", child, "-f", vf], capture_output=True, text=True)
    if r.returncode:
        raise SystemExit("helm template failed: " + r.stderr[-800:])
    out = r.stdout
    for d in yaml.safe_load_all(out):
        if d and d["kind"] == "ConfigMap" and "keystone-identity.yaml" in (d.get("data") or {}):
            for o in yaml.safe_load_all(d["data"]["keystone-identity.yaml"]):
                if o and o["kind"] == "IdentityMapping":
                    return {"id": o["spec"]["id"], "schema_version": o["spec"]["mapping"].get("schema_version"), "rules": o["spec"]["mapping"]["rules"]}
    raise SystemExit("the chart rendered no own-mode IdentityMapping")

def parse_dicts(text):
    """Every dict literal in the tool's STDOUT, as JSON or as a Python literal (the tool's output form differs between releases)."""
    import ast
    dec = json.JSONDecoder()
    found = []
    pos = text.find("{")
    while pos != -1:
        obj = None
        try:
            obj, end = dec.raw_decode(text[pos:])
        except ValueError:
            depth = 0
            for k in range(pos, len(text)):
                depth += (text[k] == "{") - (text[k] == "}")
                if depth == 0:
                    try:
                        obj = ast.literal_eval(text[pos:k + 1])
                        end = k + 1 - pos
                    except (ValueError, SyntaxError):
                        pass
                    break
        if isinstance(obj, dict):
            found.append(obj)
            pos = text.find("{", pos + end)
        else:
            pos = text.find("{", pos + 1)
    return found


def mapped_roles(stdout):
    """(roles, projects) of the mapped result (the one dict with both user and projects) the tool prints on stdout, or None when stdout holds none."""
    for d in reversed(parse_dicts(stdout)):
        if "projects" in d and "user" in d:   # the result; the echoed rules hold {"user": ...} and {"projects": ...} as separate items
            projs = d["projects"]
            return sorted({r["name"] for pr in projs for r in pr.get("roles", [])}), projs
    return None


def run_cases(own, container="keystone"):
    """identityProvider.mode own (README, "Roles"): the chart's own-mode mapping, run through Keystone's own mapping engine
    (keystone-manage mapping_engine, with --mapping-schema-version, no fallback): only the member group gives member, the reader group
    (and not the member group) gives reader, both groups = member only, an account in neither group (or in no group) is REFUSED.
    A control: the same rules WITHOUT the reader rule's not_any_of must NOT give somebody in both groups 'member only', otherwise
    'both = member' would prove nothing."""
    result("own-schema-3", own["schema_version"] == "3.0", "schema_version=%r" % own["schema_version"])
    sv = own["schema_version"]

    def load(name, rules):
        subprocess.run(["docker", "exec", "-i", container, "sh", "-c", "cat > /tmp/%s" % name], input=json.dumps({"schema_version": sv, "rules": rules}), text=True, check=True)

    load("own-rules.json", own["rules"])
    # the same rules with the exclusion removed: the control
    loose = json.loads(json.dumps(own["rules"]))
    for rule in loose:
        rule["remote"] = [r for r in rule["remote"] if "not_any_of" not in r]
    load("own-rules-loose.json", loose)

    def engine(groups, rules_file="own-rules.json"):
        lines = ["OIDC-preferred_username: ownuser", "OIDC-email: ownuser@example.test", "OIDC-sub: 00000000-0000-0000-0000-0000000000aa"]
        if groups is not None:
            # mod_auth_openidc joins several values with the claim delimiter, which Keystone's Apache config sets to ";"
            lines.append("OIDC-groups: " + ";".join(groups))
        subprocess.run(["docker", "exec", "-i", container, "sh", "-c", "cat > /tmp/own-input.txt"], input="\n".join(lines) + "\n", text=True, check=True)
        p = subprocess.run(["docker", "exec", container, "keystone-manage", "mapping_engine", "--rules", "/tmp/" + rules_file, "--input", "/tmp/own-input.txt",
                            "--mapping-schema-version", sv], capture_output=True, text=True)
        return p.returncode, mapped_roles(p.stdout), p.stdout, p.stdout + "\n" + p.stderr

    def refused(rc, mr, err):
        return rc != 0 and mr is None and "Could not map any federated user properties" in err

    cases = [("own-member-only", ["own-member"], ["member"]), ("own-reader-only", ["own-reader"], ["reader"]),
             ("own-both-is-member", ["own-member", "own-reader"], ["member"]), ("own-other-group-refused", ["something-else"], None),
             ("own-no-group-refused", [], None), ("own-no-claim-refused", None, None)]
    for name, groups, want in cases:
        rc, mr, out, err = engine(groups)
        if want is None:
            result(name, refused(rc, mr, err), "rc=%s mapped=%s %s" % (rc, mr, err.strip()[-120:].replace("\n", " | ")))
        else:
            ok = rc == 0 and mr is not None and mr[0] == want and all(p.get("name") == "tenant-project" for p in mr[1])
            result(name, ok, "rc=%s mapped=%s want=%s" % (rc, mr, want))
    rc, mr, out, err = engine(["own-member", "own-reader"], "own-rules-loose.json")
    # without the exclusion both rules match for somebody in both groups, and the engine does NOT answer "member only" (it answers what the later rule
    # says); so the exclusion is what makes "both = member" true, and the control detects its absence
    result("own-control-both-without-exclusion", rc == 0 and mr is not None and mr[0] != ["member"],
           "without not_any_of somebody in both groups gets %s, not member only" % (mr[0] if mr else None,))
    print("PROOF-own-engine-stdout", engine(["own-member", "own-reader"])[2].strip()[-900:].replace("\n", " | "), flush=True)


if __name__ == "__main__":
    run_cases(render_own_mapping(sys.argv[1]), sys.argv[2])
    sys.exit(0 if all(RESULTS) else 1)
