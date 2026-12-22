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
    shutil.copytree(chart, child)
    p = os.path.join(child, "Chart.yaml")
    text = open(p).read()
    open(p, "w").write(text.replace("CHART_VERSION", "0.0.0"))
    vals = {"baseHost": "proof.test", "tenantUser": {"username": ""},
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

def run_cases(own, container="keystone"):
    """identityProvider.mode own (README, "Roles"): the chart's own-mode mapping, run through Keystone's own mapping engine
    (keystone-manage mapping_engine) for the five accounts that matter: only the member group gives member, the reader group (and
    not the member group) gives reader, both groups = member only, an account in neither group (or in no group) is REFUSED."""
    result("own-schema-3", own["schema_version"] == "3.0", "schema_version=%r" % own["schema_version"])
    # what the tool reads as a rules file differs between releases: print its source once, and use the first form it takes as a 3.0 mapping
    src = subprocess.run(["docker", "exec", container, "python3", "-c",
                          "import inspect, keystone.cmd.cli as c; print(inspect.getsource(c.MappingEngineTester))"], capture_output=True, text=True)
    print("PROOF-own-engine-source", (src.stdout + src.stderr)[:1800].replace("\n", " | "), flush=True)
    forms = [{"schema_version": own["schema_version"], "rules": own["rules"]}, [{"schema_version": own["schema_version"], "rules": own["rules"]}], own["rules"]]
    chosen = {"i": 0}

    def load_form(i):
        subprocess.run(["docker", "exec", "-i", container, "sh", "-c", "cat > /tmp/own-rules.json"], input=json.dumps(forms[i]), text=True, check=True)
    load_form(0)

    def engine(groups):
        lines = ["OIDC-preferred_username: ownuser", "OIDC-email: ownuser@example.test", "OIDC-sub: 00000000-0000-0000-0000-0000000000aa"]
        if groups is not None:
            # mod_auth_openidc joins several values with the claim delimiter, which the proof's Keystone sets to ";"
            lines.append("OIDC-groups: " + ";".join(groups))
        subprocess.run(["docker", "exec", "-i", container, "sh", "-c", "cat > /tmp/own-input.txt"], input="\n".join(lines) + "\n", text=True, check=True)
        for i in range(chosen["i"], len(forms)):
            load_form(i)
            p = subprocess.run(["docker", "exec", container, "keystone-manage", "mapping_engine", "--rules", "/tmp/own-rules.json", "--input", "/tmp/own-input.txt",
                                "--mapping-schema-version", own["schema_version"]], capture_output=True, text=True)
            if "unrecognized arguments" in (p.stdout + p.stderr):
                p = subprocess.run(["docker", "exec", container, "keystone-manage", "mapping_engine", "--rules", "/tmp/own-rules.json", "--input", "/tmp/own-input.txt"],
                                   capture_output=True, text=True)
            out = p.stdout + p.stderr
            if "Additional properties" not in out and "No schema version" not in out:
                chosen["i"] = i
                break
        # the tool prints the rules it was given and then the mapped result: read the roles only from what follows the mapped user's name
        # (the assertion's preferred_username, which the rules copy into the user; the rules themselves only hold "{0}")
        tail = p.stdout.rsplit("ownuser", 1)[1] if "ownuser" in p.stdout else ""
        roles = sorted({a or b for a, b in re.findall(r"name': '(member|reader|admin)'|\"name\": \"(member|reader|admin)\"", tail)})
        return p.returncode, roles, p.stdout + "\n--stderr--\n" + p.stderr

    cases = [("own-member-only", ["own-member"], ["member"]), ("own-reader-only", ["own-reader"], ["reader"]),
             ("own-both-is-member", ["own-member", "own-reader"], ["member"]), ("own-other-group-refused", ["something-else"], None),
             ("own-no-group-refused", [], None), ("own-no-claim-refused", None, None)]
    for name, groups, want in cases:
        rc, roles, out = engine(groups)
        if want is None:
            result(name, rc != 0 and not roles, "rc=%s roles=%s %s" % (rc, roles, out.strip()[-160:].replace("\n", " | ")))
        else:
            result(name, rc == 0 and roles == want, "rc=%s roles=%s want=%s %s" % (rc, roles, want, "" if rc == 0 else out.strip()[-160:].replace("\n", " | ")))
    print("PROOF-own-engine-sample", engine(["own-member", "own-reader"])[2].strip()[-1500:].replace("\n", " | "))




if __name__ == "__main__":
    run_cases(render_own_mapping(sys.argv[1]), sys.argv[2])
    sys.exit(0 if all(RESULTS) else 1)
