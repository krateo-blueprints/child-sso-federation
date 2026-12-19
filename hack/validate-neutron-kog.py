#!/usr/bin/env python3
"""The platform neutron-kog Composition this chart renders, checked against the chart it instantiates.

Usage: validate-neutron-kog.py <chart dir>   (helm, pyyaml and jsonschema required; the registry is read anonymously)

1. Pull charts.neutronKog by version AND digest: helm refuses a digest that does not match the tag.
2. Render this chart with openstack.platformNeutron.enabled and take the Composition's spec out of its ConfigMap.
3. Validate that spec against the pulled chart's values.schema.json.
4. Render the pulled chart with that spec as its values and assert what the bridge Deployment does with it: it mounts the
   admin credential Secret named by keystone.adminSecret (read-only, from authBridge.openrcSecret), the three tag
   restdefinitions are not generated, the others are, and credentialRetrySeconds is left to the chart's default.
"""
import json, subprocess, sys, tarfile, tempfile, pathlib
import yaml
from jsonschema import Draft202012Validator

chart = pathlib.Path(sys.argv[1])
vals = yaml.safe_load((chart / "values.yaml").read_text())
k = vals["charts"]["neutronKog"]
admin = vals["keystone"]["adminSecret"]
tmp = pathlib.Path(tempfile.mkdtemp())


def run(*a):
    r = subprocess.run(a, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"FAIL {' '.join(a[:3])}: {r.stderr.strip() or r.stdout.strip()}")
    return r.stdout


def check(ok, what):
    print(("PASS " if ok else "FAIL ") + what)
    if not ok:
        sys.exit(1)


ref = f"{k['url']}:{k['version']}@{k['digest']}"
run("helm", "pull", ref, "-d", str(tmp))
tgz = next(tmp.glob("*.tgz"))
check(True, f"chart {k['url']} {k['version']} pulled by version and digest {k['digest']}")

out = run("helm", "template", "t", str(chart), "--set", "baseHost=tenant.example.com", "--set", "tenantUser.username=u",
          "--set", "openstack.project=p", "--set", "mfa.username=u", "--set", "mfa.adminGroup=g",
          "--set", "openstack.platformNeutron.enabled=true")
cr = None
for d in yaml.safe_load_all(out):
    if d and d.get("kind") == "ConfigMap" and "neutron-kog.yaml" in (d.get("data") or {}) and d["metadata"]["name"] == "csso-platform-neutron-kog":
        cr = yaml.safe_load(d["data"]["neutron-kog.yaml"])
check(cr is not None, "the platform Composition is rendered")
want = "composition.krateo.io/v" + k["version"].replace(".", "-")
check(cr["apiVersion"] == want, f"its apiVersion {cr['apiVersion']} is the one derived from chart {k['version']}")
spec = cr["spec"]

with tarfile.open(tgz) as tf:
    schema = json.load(tf.extractfile(next(m for m in tf.getmembers() if m.name.count("/") == 1 and m.name.endswith("/values.schema.json"))))
with tarfile.open(tgz) as tf:
    defaults = yaml.safe_load(tf.extractfile(next(m for m in tf.getmembers() if m.name.count("/") == 1 and m.name.endswith("/values.yaml"))))


def merge(a, b):  # what helm does with a Composition's spec over the chart's defaults
    out = dict(a)
    for key, v in b.items():
        out[key] = merge(out[key], v) if isinstance(v, dict) and isinstance(out.get(key), dict) else v
    return out


errs = sorted(Draft202012Validator(schema).iter_errors(merge(defaults, spec)), key=lambda e: list(e.path))
check(not errs, "the spec, over the chart's defaults, validates against the pulled chart's values.schema.json" + "".join(f"\n  {list(e.path)}: {e.message}" for e in errs))
for path in (["authBridge", "openrcSecret"], ["restdefinitions", "network_tags", "enabled"], ["restdefinitions", "subnet_tags", "enabled"], ["restdefinitions", "router_tags", "enabled"]):
    n = schema
    for p in path:
        n = (n or {}).get("properties", {}).get(p)
    check(n is not None, f"the pulled chart's schema declares {'.'.join(path)}")
check("credentialRetrySeconds" not in spec.get("authBridge", {}), "authBridge.credentialRetrySeconds is not set (chart default)")
check("cloudsSecret" not in spec["authBridge"], "no clouds Secret is named in the spec (the chart's own default, unused while openrcSecret is set, stays)")

(tmp / "values.json").write_text(json.dumps(spec))
docs = [d for d in yaml.safe_load_all(run("helm", "template", cr["metadata"]["name"], str(tgz), "-n", "krateo-system", "-f", str(tmp / "values.json"))) if d]
dep = [d for d in docs if d["kind"] == "Deployment"]
check(len(dep) == 1, f"the rendered chart has one Deployment (the auth bridge): {[d['metadata']['name'] for d in dep]}")
pod = dep[0]["spec"]["template"]["spec"]
vol = [v for v in pod.get("volumes", []) if v.get("secret", {}).get("secretName") == admin]
check(len(vol) == 1, f"the bridge Deployment has a volume from the Secret {admin}")
mounts = [m for c in pod["containers"] for m in c.get("volumeMounts", []) if m["name"] == vol[0]["name"]]
check(len(mounts) == 1 and mounts[0].get("readOnly") is True, f"it is mounted read-only at {mounts[0]['mountPath'] if mounts else '?'}")
rds = sorted(d["metadata"]["name"] for d in docs if d["kind"] == "RestDefinition")
tags = [n for n in rds if n.endswith(("network-tags", "subnet-tags", "router-tags"))]
check(not tags and len(rds) == 8, f"8 RestDefinitions are generated and none is a tag kind: {rds}")
# negative control: the same render with the tags enabled does generate them, and without the openrc Secret the bridge mounts none
(tmp / "on.json").write_text(json.dumps(merge(spec, {"restdefinitions": {k2: {"enabled": True} for k2 in ("network_tags", "subnet_tags", "router_tags")}})))
on = [d["metadata"]["name"] for d in yaml.safe_load_all(run("helm", "template", "x", str(tgz), "-n", "krateo-system", "-f", str(tmp / "on.json"))) if d and d["kind"] == "RestDefinition"]
check(len(on) == 11, f"control: with the tags enabled 11 RestDefinitions are generated ({len(on)}), so the 8 above are not a detector that cannot see them")
(tmp / "off.json").write_text(json.dumps(merge(spec, {"authBridge": {"openrcSecret": ""}})))
d0 = [d for d in yaml.safe_load_all(run("helm", "template", "x", str(tgz), "-n", "krateo-system", "-f", str(tmp / "off.json"))) if d and d["kind"] == "Deployment"][0]
check(not any(v.get("secret", {}).get("secretName") == admin for v in d0["spec"]["template"]["spec"].get("volumes", [])), "control: without authBridge.openrcSecret the Deployment does not mount the admin Secret")
print("OK")
