#!/usr/bin/env python3
"""Render, with the charts themselves, the configuration Keystone and Horizon run with in the child.

usage: render-from-chart.py <child-sso-federation chart dir> <openstack blueprint checkout> <output dir>
env:   ISSUER CLIENT_ID CLAIM READER_CLAIM SESSION_SECONDS (the proof's values for identityProvider.external)

1. helm template of the child-sso-federation chart (identityProvider.mode external) -> the Openstack CR and the declared
   Keystone federation objects;
2. helm template of the blueprint's keystone chart and horizon chart with the CR's componentValues.keystone / .horizon
   -> keystone.conf, policy.yaml, the Apache blocks, the callback page, wsgi.py; Horizon's local_settings, its
   local_settings.d snippets and the back-channel receiver package.
Nothing here is written by hand except the chart inputs below. Not rendered offline: the umbrella's Composition objects (they
need the cluster), so componentValues go straight to the component charts, which is what the umbrella hands them.
"""
import base64, json, os, shutil, subprocess, sys, tempfile
import yaml

chart, osb, out = sys.argv[1:4]
# the database image comes from the chart's own CI values: the one place it is written for tests and proofs
PIN = yaml.safe_load(open(os.path.join(chart, "ci", "render-values.yaml")))["keycloakDatabase"]["imageName"]
E = os.environ


def run(*a, cwd=None):
    r = subprocess.run(a, capture_output=True, text=True, cwd=cwd)
    assert r.returncode == 0, "%s failed:\n%s" % (" ".join(a[:3]), r.stderr)
    return r.stdout


def docs(text):
    return [d for d in yaml.safe_load_all(text) if d]


def secret_data(ds, name):
    for d in ds:
        if d["kind"] == "Secret" and d["metadata"]["name"] == name:
            return {k: base64.b64decode(v).decode() for k, v in (d.get("data") or {}).items()}
    raise AssertionError("no Secret %s rendered" % name)


def cm_data(ds, name):
    for d in ds:
        if d["kind"] == "ConfigMap" and d["metadata"]["name"] == name:
            return d["data"]
    raise AssertionError("no ConfigMap %s rendered" % name)


def stamp(path, version):
    text = open(path).read()
    open(path, "w").write(text.replace("CHART_VERSION", version))


tmp = tempfile.mkdtemp()
# the charts carry a CHART_VERSION placeholder that the publish step stamps
child = os.path.join(tmp, "child")
shutil.copytree(chart, child)
stamp(os.path.join(child, "Chart.yaml"), "0.0.0")
os.makedirs(os.path.join(tmp, "osb", "blueprints"))
shutil.copytree(os.path.join(osb, "charts", "helm-toolkit"), os.path.join(tmp, "osb", "charts", "helm-toolkit"))
for c in ("keystone", "horizon"):
    shutil.copytree(os.path.join(osb, "blueprints", c), os.path.join(tmp, "osb", "blueprints", c))
    stamp(os.path.join(tmp, "osb", "blueprints", c, "chart", "Chart.yaml"), "0.3.77")
stamp(os.path.join(tmp, "osb", "charts", "helm-toolkit", "Chart.yaml"), "0.3.77")
for c in ("keystone", "horizon"):
    run("helm", "dependency", "build", cwd=os.path.join(tmp, "osb", "blueprints", c, "chart"))

# 1. the child chart, external mode. Only chart INPUTS are chosen here.
vals = {
    "keycloak": {"source": "installer"}, "keycloakDatabase": {"imageName": PIN},
    "baseHost": "proof.test",
    "tenantUser": {"username": ""},
    "openstack": {"compositionVersion": "0.3.77", "underlayMTU": 1460, "osInterface": "internal",
                  "project": "tenant-project", "domain": "sso",
                  "auditNotifications": {"enabled": True},
                  "caBundleRef": {"kind": "Secret", "name": "proof-ca", "key": "ca.crt"}},
    "mfa": {"username": "unused", "adminGroup": "unused"},
    "inCluster": {"keystoneAuthUrl": "http://keystone:5000/v3"},
    "identityProvider": {"mode": "external", "external": {
        "issuer": E["ISSUER"], "clientId": E["CLIENT_ID"], "group": E["CLAIM"], "readerGroup": E["READER_CLAIM"], "sessionSeconds": int(E["SESSION_SECONDS"]),
                                                        "moduleSessionSeconds": int(E["MODULE_SESSION_SECONDS"])}},
}
vf = os.path.join(tmp, "child-values.yaml")
yaml.safe_dump(vals, open(vf, "w"))
rendered = docs(run("helm", "template", "t", child, "-f", vf))
spec = None
ident = None
for d in rendered:
    if d["kind"] == "ConfigMap":
        data = d.get("data") or {}
        if "openstack.yaml" in data:
            spec = yaml.safe_load(data["openstack.yaml"])["spec"]
        if "keystone-identity.yaml" in data:
            ident = docs(data["keystone-identity.yaml"])
assert spec and ident, "the chart rendered no Openstack CR or no federation objects"
by = {}
for o in ident:
    by.setdefault(o["kind"], []).append(o)
mapping = by["IdentityMapping"][0]["spec"]
provider = by["IdentityFederationProvider"][0]["spec"]
proto = by["IdentityFederationProtocol"][0]["spec"]
identity = {"domain": by["IdentityDomain"][0]["spec"]["domain"]["name"], "project": by["IdentityProject"][0]["spec"]["project"]["name"],
            "idp_id": provider["id"], "remote_ids": provider["identity_provider"]["remote_ids"],
            "mapping_id": mapping["id"], "rules": mapping["mapping"]["rules"], "schema_version": mapping["mapping"].get("schema_version"),
            "protocol_id": proto["id"], "protocol_mapping_id": proto["protocol"]["mapping_id"]}
assert proto["idp_id"] == provider["id"]
# The console button's address, as the chart declares it; the instantiate job substitutes the two hosts, here they are the proof's.
identity["console_url"] = spec["console"]["url"].replace("__KEYSTONE_HOST__", "keystone.proof.test").replace("__HORIZON_HOST__", "horizon.proof.test")
identity["console_label"] = spec["console"]["label"]

# 1b. the same chart in identityProvider.mode own: the mapping Keystone gets for the child's own Keycloak (README, "Roles"). Only its rules and
# schema_version are kept: the proof runs them through Keystone's own mapping engine.
ovals = {
    "keycloak": {"source": "installer"}, "keycloakDatabase": {"imageName": PIN},
    "baseHost": "proof.test",
    "tenantUser": {"username": ""},
    "openstack": {"compositionVersion": "0.3.77", "underlayMTU": 1460, "osInterface": "internal",
                  "project": "tenant-project", "domain": "keycloak"},
    "mfa": {"username": "unused", "adminGroup": "unused"},
    "inCluster": {"keystoneAuthUrl": "http://keystone:5000/v3"},
    "keystone": {"groups": {"member": "own-member", "reader": "own-reader"}},
}
ovf = os.path.join(tmp, "own-values.yaml")
yaml.safe_dump(ovals, open(ovf, "w"))
own = None
for d in docs(run("helm", "template", "t", child, "-f", ovf)):
    if d["kind"] == "ConfigMap" and "keystone-identity.yaml" in (d.get("data") or {}):
        for o in docs(d["data"]["keystone-identity.yaml"]):
            if o["kind"] == "IdentityMapping":
                own = o["spec"]
assert own, "the chart rendered no own-mode IdentityMapping"
json.dump({"id": own["id"], "schema_version": own["mapping"].get("schema_version"), "rules": own["mapping"]["rules"]},
          open(os.path.join(out, "own-mapping.json"), "w"), indent=1)

# 2. the component charts
os.makedirs(os.path.join(out, "ks"), exist_ok=True)
os.makedirs(os.path.join(out, "hz"), exist_ok=True)
cv = spec["componentValues"]
kv = os.path.join(tmp, "ks-values.yaml")
yaml.safe_dump(cv["keystone"], open(kv, "w"))
kd = docs(run("helm", "template", "ks", os.path.join(tmp, "osb", "blueprints", "keystone", "chart"), "-n", "openstack", "-f", kv))
etc = secret_data(kd, "keystone-etc")
for k in ("keystone.conf", "logging.conf", "policy.yaml", "wsgi-keystone.conf", "oidc-secrets.conf", "sso_callback_template.html", "security.conf"):
    open(os.path.join(out, "ks", k), "w").write(etc[k])
open(os.path.join(out, "ks", "wsgi.py"), "w").write(cm_data(kd, "keystone-bin")["wsgi.py"])

hv = os.path.join(tmp, "hz-values.yaml")
yaml.safe_dump({"conf": cv["horizon"]["conf"]}, open(hv, "w"))
hd = docs(run("helm", "template", "hz", os.path.join(tmp, "osb", "blueprints", "horizon", "chart"), "-n", "openstack", "-f", hv))
hetc = secret_data(hd, "horizon-etc")
open(os.path.join(out, "hz", "local_settings.py"), "w").write(hetc["local_settings"])
os.makedirs(os.path.join(out, "hz", "local_settings.d"), exist_ok=True)
for k, v in hetc.items():
    if k.startswith("_") and k.endswith(".py"):
        open(os.path.join(out, "hz", "local_settings.d", k), "w").write(v)
for k, v in cm_data(hd, "horizon-bin").items():
    pkg, _, fn = k.partition(".")
    if pkg in ("krateo_backchannel", "krateo_home"):
        os.makedirs(os.path.join(out, "hz", pkg), exist_ok=True)
        open(os.path.join(out, "hz", pkg, fn), "w").write(v)
assert os.path.exists(os.path.join(out, "hz", "krateo_backchannel", "logout.py"))

json.dump(identity, open(os.path.join(out, "identity.json"), "w"), indent=1)
print("rendered from the charts:", sorted(os.listdir(os.path.join(out, "ks"))), sorted(os.listdir(os.path.join(out, "hz"))))
print("policy.yaml:", open(os.path.join(out, "ks", "policy.yaml")).read().replace("\n", " | "))
