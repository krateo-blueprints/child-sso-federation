#!/usr/bin/env python3
"""The platform neutron-kog Composition this chart renders, checked against the chart it instantiates.

Usage: validate-neutron-kog.py <chart dir>   (helm, pyyaml and jsonschema required; the registry is read anonymously)

1. Pull charts.neutronKog by version AND digest: helm refuses a digest that does not match the tag.
2. Render this chart with openstack.platformNeutron.enabled and take the Composition's spec out of its ConfigMap.
3. Validate that spec against the pulled chart's values.schema.json.
5. The tenant Composition (openstack.tenantServiceUser.enabled) gets the same treatment: 12 RestDefinitions, the four tag
   kinds among them, all in the tenant group; tag CRs admitted in one namespace; it mounts its own clouds Secret.
4. Render the pulled chart with that spec as its values and assert what the bridge Deployment does with it: it mounts the
   admin credential Secret named by keystone.adminSecret (read-only, from authBridge.openrcSecret), the four tag
   restdefinitions are not generated, the others are, and credentialRetrySeconds is left to the chart's default.
"""
import json, subprocess, sys, tarfile, tempfile, pathlib
import yaml
from jsonschema import Draft202012Validator

chart = pathlib.Path(sys.argv[1])
# the database image comes from the chart's own CI values: the one place it is written for tests and proofs
PIN = yaml.safe_load((chart / "ci" / "render-values.yaml").read_text())["keycloakDatabase"]["imageName"]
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

base = ["--set", "keycloakDatabase.imageName=" + PIN, "--set", "baseHost=tenant.example.com", "--set", "tenantUser.username=u", "--set", "openstack.project=p",
        "--set", "mfa.username=u", "--set", "mfa.adminGroup=g",
        "--set", "openstack.compositionVersion=0.3.77",
        "--set", "openstack.osInterface=internal", "--set", "openstack.underlayMTU=1460"]


def composition(*sets):
    cr = None
    for d in yaml.safe_load_all(run("helm", "template", "t", str(chart), *base, *sets)):
        if d and d.get("kind") == "ConfigMap" and "neutron-kog.yaml" in (d.get("data") or {}):
            cr = yaml.safe_load(d["data"]["neutron-kog.yaml"])
    return cr


cr = composition("--set", "openstack.platformNeutron.enabled=true")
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
for path in (["authBridge", "openrcSecret"], ["restdefinitions", "network_tags", "enabled"], ["restdefinitions", "subnet_tags", "enabled"], ["restdefinitions", "router_tags", "enabled"], ["restdefinitions", "tag", "enabled"]):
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
tags = [n for n in rds if n.endswith(("network-tags", "subnet-tags", "router-tags", "tag"))]
check(not tags and len(rds) == 8, f"8 RestDefinitions are generated and none is a tag kind: {rds}")
# negative control: the same render with the tags enabled does generate them, and without the openrc Secret the bridge mounts none
(tmp / "on.json").write_text(json.dumps(merge(spec, {"restdefinitions": {k2: {"enabled": True} for k2 in ("network_tags", "subnet_tags", "router_tags", "tag")}})))
on = [d["metadata"]["name"] for d in yaml.safe_load_all(run("helm", "template", "x", str(tgz), "-n", "krateo-system", "-f", str(tmp / "on.json"))) if d and d["kind"] == "RestDefinition"]
check(len(on) == 12, f"control: with the tags enabled 12 RestDefinitions are generated ({len(on)}), so the 8 above are not a detector that cannot see them")
(tmp / "off.json").write_text(json.dumps(merge(spec, {"authBridge": {"openrcSecret": ""}})))
d0 = [d for d in yaml.safe_load_all(run("helm", "template", "x", str(tgz), "-n", "krateo-system", "-f", str(tmp / "off.json"))) if d and d["kind"] == "Deployment"][0]
check(not any(v.get("secret", {}).get("secretName") == admin for v in d0["spec"]["template"]["spec"].get("volumes", [])), "control: without authBridge.openrcSecret the Deployment does not mount the admin Secret")
print("OK")


# The tenant instance: same chart, project-scoped clouds.yaml, every kind (tags included) in the tenant group.
TAGS = ("network_tags", "subnet_tags", "router_tags", "tag")
tcr = composition("--set", "openstack.tenantServiceUser.enabled=true")
check(tcr is not None, "the tenant Composition is rendered")
check(tcr["apiVersion"] == want, f"its apiVersion {tcr['apiVersion']} is the one derived from chart {k['version']}")
tspec = tcr["spec"]
terrs = sorted(Draft202012Validator(schema).iter_errors(merge(defaults, tspec)), key=lambda e: list(e.path))
check(not terrs, "the tenant spec, over the chart's defaults, validates against the pulled chart's values.schema.json" + "".join(f"\n  {list(e.path)}: {e.message}" for e in terrs))
group = vals["openstack"]["tenantServiceUser"]["kogs"]["neutron"]["resourceGroup"]


def uncovered(pkg_values, spec, grp):
    """Every restdefinition the PINNED package knows must be named in our render, in the tenant group or enabled: false."""
    out = []
    for name in (pkg_values.get("restdefinitions") or {}):
        e = (spec.get("restdefinitions") or {}).get(name)
        if e is None:
            out.append((name, "not named"))
        elif e.get("enabled") is not False and e.get("resourceGroup") != grp:
            out.append((name, f"group {e.get('resourceGroup')!r}"))
    return out


# planted cases first: a detector that cannot see a missing kind must not be allowed to pass the real render
pkg = {"restdefinitions": {"network": {}, "tag": {}}}
check(uncovered(pkg, {"restdefinitions": {"network": {"enabled": True, "resourceGroup": "g"}}}, "g") == [("tag", "not named")],
      "planted: a kind of the pinned package that the render does not name is found (pin 0.6.0 without the tag kinds = red)")
check(uncovered(pkg, {"restdefinitions": {"network": {"enabled": True, "resourceGroup": "g"}, "tag": {"enabled": False}}}, "g") == [],
      "planted: a kind named with enabled: false is accepted")
check(uncovered(pkg, {"restdefinitions": {"network": {"enabled": True, "resourceGroup": "g"}, "tag": {"enabled": True, "resourceGroup": "other"}}}, "g") == [("tag", "group 'other'")],
      "planted: a kind named in another group is found")
miss = uncovered(defaults, tspec, group)
check(not miss, f"every restdefinition of the pinned package ({', '.join(sorted(defaults['restdefinitions']))}) is named by the tenant render, in the tenant group or enabled: false" + "".join(f"\n  {n}: {why}" for n, why in miss))

check(all(tspec["restdefinitions"][t]["enabled"] is True and tspec["restdefinitions"][t]["resourceGroup"] == group for t in TAGS),
      f"the four tag kinds are enabled in the spec and in the tenant group {group}")
check(tspec["tagUniquenessPolicy"] == {"enabled": True, "namespace": "krateo-system"},
      f"tagUniquenessPolicy is enabled and scoped to one namespace: {tspec['tagUniquenessPolicy']}")
(tmp / "tenant.json").write_text(json.dumps(tspec))
tdocs = [d for d in yaml.safe_load_all(run("helm", "template", tcr["metadata"]["name"], str(tgz), "-n", "krateo-system", "-f", str(tmp / "tenant.json"))) if d]
trds = [d for d in tdocs if d["kind"] == "RestDefinition"]
check(len(trds) == 12, f"the tenant render has 12 RestDefinitions: {sorted(d['metadata']['name'] for d in trds)}")
check(sum(d["metadata"]["name"].endswith(("network-tags", "subnet-tags", "router-tags", "tag")) for d in trds) == 4, "four of them are the tag kinds (three tag sets and the single tag)")
check(all(d["spec"]["resource"]["kind"] and d["spec"]["resourceGroup"] == group for d in trds), f"all 12 are in the tenant group {group}")
tag_vap = [d for d in tdocs if d["kind"] == "ValidatingAdmissionPolicy"]
check(len(tag_vap) == 3 and all("object.metadata.namespace == 'krateo-system'" in json.dumps(p) for p in tag_vap),
      f"{len(tag_vap)} tag admission policies render, each admitting its tag CRs only in the namespace krateo-system")
tdep = [d for d in tdocs if d["kind"] == "Deployment"]
tpod = tdep[0]["spec"]["template"]["spec"]
check(any(v.get("secret", {}).get("secretName") == tspec["authBridge"]["cloudsSecret"] for v in tpod.get("volumes", [])) and not any(v.get("secret", {}).get("secretName") == admin for v in tpod.get("volumes", [])),
      f"the tenant bridge mounts its own clouds Secret {tspec['authBridge']['cloudsSecret']}, never the admin Secret {admin}")

print("OK tenant")
