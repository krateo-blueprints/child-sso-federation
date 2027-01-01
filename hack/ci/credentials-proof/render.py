#!/usr/bin/env python3
"""Render, with the charts themselves, what Keystone and Heat run with in the credentials proof.

usage: render.py <child-sso-federation chart dir> <openstack blueprint checkout> <output dir>

<out>/default/ks   Keystone as this chart configures it (identityProvider.mode own) with no value for openstack.memberLastingCredentials
<out>/member/ks    the same with openstack.memberLastingCredentials: true
<out>/heat         the blueprint's Heat chart with its own defaults
The Openstack object's componentValues.keystone go straight to the blueprint's keystone chart, which is what the umbrella chart hands it.
"""
import base64, os, shutil, subprocess, sys, tempfile
import yaml

chart, osb, out = sys.argv[1:4]
PIN = yaml.safe_load(open(os.path.join(chart, "ci", "render-values.yaml")))["keycloakDatabase"]["imageName"]
VER = yaml.safe_load(open(os.path.join(chart, "ci", "render-values.yaml")))["openstack"]["compositionVersion"]


def run(*a, cwd=None):
    r = subprocess.run(a, capture_output=True, text=True, cwd=cwd)
    assert r.returncode == 0, "%s failed:\n%s" % (" ".join(a[:3]), r.stderr)
    return r.stdout


def docs(text):
    return [d for d in yaml.safe_load_all(text) if d]


def secret(ds, name):
    for d in ds:
        if d["kind"] == "Secret" and d["metadata"]["name"] == name:
            return {k: base64.b64decode(v).decode() for k, v in d["data"].items()}
    raise AssertionError("no Secret %s rendered" % name)


def stamp(path, version):
    text = open(path).read()
    open(path, "w").write(text.replace("CHART_VERSION", version))


tmp = tempfile.mkdtemp()
child = os.path.join(tmp, "child")
shutil.copytree(chart, child)
stamp(os.path.join(child, "Chart.yaml"), "0.0.0")
shutil.copytree(os.path.join(osb, "charts", "helm-toolkit"), os.path.join(tmp, "osb", "charts", "helm-toolkit"))
stamp(os.path.join(tmp, "osb", "charts", "helm-toolkit", "Chart.yaml"), VER)
for c in ("keystone", "heat"):
    d = os.path.join(tmp, "osb", "blueprints", c)
    shutil.copytree(os.path.join(osb, "blueprints", c), d)
    stamp(os.path.join(d, "chart", "Chart.yaml"), VER)
    run("helm", "dependency", "build", cwd=os.path.join(d, "chart"))

base = {
    "keycloakDatabase": {"imageName": PIN}, "baseHost": "proof.test", "tenantUser": {"username": ""},
    "openstack": {"compositionVersion": VER, "underlayMTU": 1460, "osInterface": "internal", "project": "tenant-project", "domain": "keycloak"},
    "mfa": {"username": "unused", "adminGroup": "unused"}, "keystone": {"groups": {"member": "own-member"}},
}
for name, setting in (("default", None), ("member", True)):
    vals = yaml.safe_load(yaml.safe_dump(base))
    if setting is not None:
        vals["openstack"]["memberLastingCredentials"] = setting
    vf = os.path.join(tmp, name + ".yaml")
    yaml.safe_dump(vals, open(vf, "w"))
    spec = None
    for d in docs(run("helm", "template", "t", child, "-f", vf)):
        if d["kind"] == "ConfigMap" and "openstack.yaml" in (d.get("data") or {}):
            spec = yaml.safe_load(d["data"]["openstack.yaml"])["spec"]
    assert spec, "the chart rendered no Openstack object"
    kv = os.path.join(tmp, name + "-ks.yaml")
    yaml.safe_dump(spec["componentValues"]["keystone"], open(kv, "w"))
    kd = docs(run("helm", "template", "ks", os.path.join(tmp, "osb", "blueprints", "keystone", "chart"), "-n", "openstack", "-f", kv))
    etc = secret(kd, "keystone-etc")
    wsgi = [d["data"]["wsgi.py"] for d in kd if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "keystone-bin"][0]
    to = os.path.join(out, name, "ks")
    os.makedirs(to)
    for k in ("keystone.conf", "logging.conf", "policy.yaml", "wsgi-keystone.conf", "oidc-secrets.conf", "sso_callback_template.html", "security.conf"):
        open(os.path.join(to, k), "w").write(etc[k])
    open(os.path.join(to, "wsgi.py"), "w").write(wsgi)
    print("policy.yaml (%s): %s" % (name, etc["policy.yaml"].replace("\n", " | ")))

hetc = secret(docs(run("helm", "template", "heat", os.path.join(tmp, "osb", "blueprints", "heat", "chart"), "-n", "openstack")), "heat-etc")
os.makedirs(os.path.join(out, "heat"))
for k in ("heat.conf", "heat-api-uwsgi.ini", "heat-api-cfn-uwsgi.ini", "logging.conf", "api-paste.ini", "policy.yaml", "api_audit_map.conf"):
    open(os.path.join(out, "heat", k), "w").write(hetc[k])
