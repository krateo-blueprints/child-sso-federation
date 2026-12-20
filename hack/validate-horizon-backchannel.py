#!/usr/bin/env python3
"""The Horizon receiver settings this chart sets (keystone.backchannelLogout.enabled) must be what the openstack
blueprint's horizon chart accepts: valid against its values schema, every key declared, and the chart renders them
into the receiver's settings.

usage: validate-horizon-backchannel.py <this chart dir> <horizon chart dir (dependencies built)> 
"""
import base64, json, re, subprocess, sys, tempfile, os
import jsonschema, yaml

chart, horizon = sys.argv[1:3]
# The one OpenStack version this chart is given: the reference version CI renders with.
VERSION = re.search(r'compositionVersion: "([0-9.]+)"', open(os.path.join(chart, "ci", "render-values.yaml")).read()).group(1)
BASE = ["--set", "baseHost=tenant.example.com", "--set", "tenantUser.username=example-user",
        "--set", "openstack.project=example-project", "--set", "mfa.username=example-user",
        "--set", "mfa.adminGroup=example-admins",
        "--set", "openstack.compositionVersion=" + VERSION]


def tpl(*extra):
    r = subprocess.run(["helm", "template", "t", chart, *BASE, *extra], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    for d in yaml.safe_load_all(r.stdout):
        if d and d.get("kind") == "ConfigMap" and "openstack.yaml" in (d.get("data") or {}):
            return yaml.safe_load(d["data"]["openstack.yaml"])["spec"]["componentValues"]["horizon"]
    raise AssertionError("no Openstack CR rendered")


off = tpl()
assert "backchannel_logout" not in off["conf"]["horizon"], "receiver settings rendered with the switch off"
print("OK  switch off: no backchannel_logout in the horizon values")

on = tpl("--set", "keystone.backchannelLogout.enabled=true")
bcl = on["conf"]["horizon"]["backchannel_logout"]
print("rendered backchannel_logout:", json.dumps(bcl, indent=1))

schema = json.load(open(os.path.join(horizon, "values.schema.json")))
errs = list(jsonschema.Draft7Validator(schema).iter_errors(on))
assert not errs, "invalid against the horizon schema:\n" + "\n".join(e.message for e in errs)
props = schema["properties"]["conf"]["properties"]["horizon"]["properties"]["backchannel_logout"]["properties"]
assert set(bcl) <= set(props), "keys the horizon schema does not declare: %s" % sorted(set(bcl) - set(props))
print("OK  switch on: valid against the horizon schema, every key declared")

with tempfile.TemporaryDirectory() as d:
    vf = os.path.join(d, "v.yaml")
    yaml.safe_dump({"conf": on["conf"]}, open(vf, "w"))
    r = subprocess.run(["helm", "template", "h", horizon, "-f", vf], capture_output=True, text=True)
    assert r.returncode == 0, "horizon chart refused the values:\n" + r.stderr
snippet = None
for doc in yaml.safe_load_all(r.stdout):
    if doc and "_90_krateo_backchannel.py" in (doc.get("data") or {}):
        snippet = base64.b64decode(doc["data"]["_90_krateo_backchannel.py"]).decode()
assert snippet, "the horizon chart rendered no receiver settings snippet"
line = [l for l in snippet.splitlines() if l.startswith("KRATEO_BACKCHANNEL")][0]
cfg = json.loads(json.loads(line[line.index("loads(") + 6:-1]))
for k in ("issuer", "audience", "jwks_url", "forward_url", "identity_provider"):
    assert cfg[k] == bcl[k], "%s rendered as %r, set as %r" % (k, cfg[k], bcl[k])
assert cfg["forward_url"].endswith("?logout=backchannel")
print("OK  the horizon chart renders the receiver settings:", json.dumps({k: cfg[k] for k in bcl if k != "enabled"}))
