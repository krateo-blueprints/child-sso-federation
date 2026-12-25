#!/usr/bin/env python3
"""The tenant cinder-kog Composition this chart renders, checked against the chart it instantiates.

Usage: validate-cinder-kog.py <chart dir>   (helm, pyyaml and jsonschema required; the registry is read anonymously)

1. Pull charts.cinderKog by version AND digest: helm refuses a digest that does not match the tag.
2. Render this chart with openstack.tenantServiceUser.enabled and take the Composition's spec out of its ConfigMap.
3. Validate that spec, over the pulled chart's defaults, against the pulled chart's values.schema.json.
4. Every restdefinition the PINNED package knows must be named by the render, in the tenant group or enabled: false.
   A kind the pinned package has and the render does not name would be created in the package's default group, and a
   group cannot be changed once the CRD is generated. The check first runs on planted cases and must see them.
"""
import json, subprocess, sys, tarfile, tempfile, pathlib
import yaml
from jsonschema import Draft202012Validator

chart = pathlib.Path(sys.argv[1])
PIN = yaml.safe_load((chart / "ci" / "render-values.yaml").read_text())["keycloakDatabase"]["imageName"]
vals = yaml.safe_load((chart / "values.yaml").read_text())
k = vals["charts"]["cinderKog"]
group = vals["openstack"]["tenantServiceUser"]["kogs"]["cinder"]["resourceGroup"]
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


def uncovered(pkg_values, spec, grp):
    out = []
    for name in (pkg_values.get("restdefinitions") or {}):
        e = (spec.get("restdefinitions") or {}).get(name)
        if e is None:
            out.append((name, "not named"))
        elif e.get("enabled") is not False and e.get("resourceGroup") != grp:
            out.append((name, f"group {e.get('resourceGroup')!r}"))
    return out


pkg = {"restdefinitions": {"volume": {}, "volume_metadata_item": {}}}
check(uncovered(pkg, {"restdefinitions": {"volume": {"enabled": True, "resourceGroup": "g"}}}, "g") == [("volume_metadata_item", "not named")],
      "planted: a kind of the pinned package that the render does not name is found (pin 0.2.0 without the metadata kind = red)")
check(uncovered(pkg, {"restdefinitions": {"volume": {"enabled": True, "resourceGroup": "g"}, "volume_metadata_item": {"enabled": False}}}, "g") == [],
      "planted: a kind named with enabled: false is accepted")
check(uncovered(pkg, {"restdefinitions": {"volume": {"enabled": True, "resourceGroup": "g"}, "volume_metadata_item": {"enabled": True, "resourceGroup": "other"}}}, "g") == [("volume_metadata_item", "group 'other'")],
      "planted: a kind named in another group is found")

run("helm", "pull", f"{k['url']}:{k['version']}@{k['digest']}", "-d", str(tmp))
tgz = next(tmp.glob("*.tgz"))
check(True, f"chart {k['url']} {k['version']} pulled by version and digest {k['digest']}")

base = ["--set", "keycloakDatabase.imageName=" + PIN, "--set", "baseHost=tenant.example.com", "--set", "tenantUser.username=u", "--set", "openstack.project=p",
        "--set", "mfa.username=u", "--set", "mfa.adminGroup=g", "--set", "openstack.compositionVersion=0.3.77",
        "--set", "openstack.osInterface=internal", "--set", "openstack.underlayMTU=1460", "--set", "openstack.tenantServiceUser.enabled=true"]
cr = None
for d in yaml.safe_load_all(run("helm", "template", "t", str(chart), *base)):
    if d and d.get("kind") == "ConfigMap" and "cinder-kog.yaml" in (d.get("data") or {}):
        cr = yaml.safe_load(d["data"]["cinder-kog.yaml"])
check(cr is not None, "the tenant cinder Composition is rendered")
want = "composition.krateo.io/v" + k["version"].replace(".", "-")
check(cr["apiVersion"] == want, f"its apiVersion {cr['apiVersion']} is the one derived from chart {k['version']}")
spec = cr["spec"]

with tarfile.open(tgz) as tf:
    schema = json.load(tf.extractfile(next(m for m in tf.getmembers() if m.name.count("/") == 1 and m.name.endswith("/values.schema.json"))))
with tarfile.open(tgz) as tf:
    defaults = yaml.safe_load(tf.extractfile(next(m for m in tf.getmembers() if m.name.count("/") == 1 and m.name.endswith("/values.yaml"))))


def merge(a, b):
    out = dict(a)
    for key, v in b.items():
        out[key] = merge(out[key], v) if isinstance(v, dict) and isinstance(out.get(key), dict) else v
    return out


errs = sorted(Draft202012Validator(schema).iter_errors(merge(defaults, spec)), key=lambda e: list(e.path))
check(not errs, "the spec, over the chart's defaults, validates against the pulled chart's values.schema.json" + "".join(f"\n  {list(e.path)}: {e.message}" for e in errs))
miss = uncovered(defaults, spec, group)
check(not miss, f"every restdefinition of the pinned package ({', '.join(sorted(defaults['restdefinitions']))}) is named by the render, in the tenant group {group} or enabled: false" + "".join(f"\n  {n}: {why}" for n, why in miss))
print("OK")
