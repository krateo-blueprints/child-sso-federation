#!/usr/bin/env python3
"""The Horizon receiver settings this chart sets (keystone.backchannelLogout.enabled) must be what the openstack
blueprint's horizon chart accepts: valid against its values schema, every key declared, and the chart renders them
into the receiver's settings.

usage: validate-horizon-backchannel.py <this chart dir> <horizon chart dir (dependencies built)> 
"""
import base64, json, re, subprocess, sys, tempfile, os
import jsonschema, yaml

chart, horizon = sys.argv[1:3]
# the database image comes from the chart's own CI values: the one place it is written for tests and proofs
PIN = yaml.safe_load(open(os.path.join(chart, "ci", "render-values.yaml")))["keycloakDatabase"]["imageName"]
# The one OpenStack version this chart is given: the reference version CI renders with.
VERSION = re.search(r'compositionVersion: "([0-9.]+)"', open(os.path.join(chart, "ci", "render-values.yaml")).read()).group(1)
BASE = ["--set", "keycloak.source=installer", "--set", "keycloakDatabase.imageName=" + PIN, "--set", "baseHost=tenant.example.com", "--set", "tenantUser.username=example-user",
        "--set", "openstack.project=example-project", "--set", "mfa.username=example-user",
        "--set", "mfa.adminGroup=example-admins",
        "--set", "openstack.compositionVersion=" + VERSION,
        "--set", "openstack.osInterface=internal", "--set", "openstack.underlayMTU=1460"]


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

# openstack.caBundleRef: passed by name into BOTH keys, each mapped to what that chart's own schema declares.
keystone_schema = json.load(open(os.path.join(horizon, "..", "..", "keystone", "chart", "values.schema.json")))
ks_props = keystone_schema["properties"]["oidc"]["properties"]["caBundleRef"]["properties"]
hz_props = props["ca_bundle_ref"]["properties"]
assert set(ks_props) == set(hz_props) == {"kind", "name", "key"}, (sorted(ks_props), sorted(hz_props))
assert ks_props["kind"]["enum"] == hz_props["kind"]["enum"] == ["ConfigMap", "Secret"]
ca = tpl("--set", "keystone.backchannelLogout.enabled=true", "--set", "openstack.caBundleRef.name=corp-ca",
         "--set", "openstack.caBundleRef.key=ca.crt")
ref = {"kind": "ConfigMap", "name": "corp-ca", "key": "ca.crt"}
assert ca["conf"]["horizon"]["backchannel_logout"]["ca_bundle_ref"] == ref, ca["conf"]["horizon"]["backchannel_logout"]
errs = list(jsonschema.Draft7Validator(schema).iter_errors(ca))
assert not errs, "invalid against the horizon schema:\n" + "\n".join(e.message for e in errs)
print("OK  caBundleRef: horizon backchannel_logout.ca_bundle_ref valid against the horizon schema")


def keystone_values(*extra):
    r = subprocess.run(["helm", "template", "t", chart, *BASE, *extra], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    for d in yaml.safe_load_all(r.stdout):
        if d and d.get("kind") == "ConfigMap" and "openstack.yaml" in (d.get("data") or {}):
            return yaml.safe_load(d["data"]["openstack.yaml"])["spec"]["componentValues"]["keystone"]


kv = keystone_values("--set", "openstack.caBundleRef.kind=Secret", "--set", "openstack.caBundleRef.name=corp-ca",
                     "--set", "openstack.caBundleRef.key=ca.crt")
assert kv["oidc"]["caBundleRef"] == {"kind": "Secret", "name": "corp-ca", "key": "ca.crt"}, kv["oidc"]
oidc_schema = dict(keystone_schema["properties"]["oidc"], definitions=keystone_schema.get("definitions", {}))
errs = list(jsonschema.Draft7Validator(oidc_schema).iter_errors(kv["oidc"]))
assert not errs, "oidc invalid against the keystone schema:\n" + "\n".join(e.message for e in errs)
assert "caBundleRef" not in keystone_values()["oidc"], "caBundleRef rendered while unset"
print("OK  caBundleRef: keystone oidc.caBundleRef valid against the keystone schema; absent when unset")

# identityProvider.mode external: the receiver is always on, audience is the issuer's client id for this child, and the keystone
# values (public client, policy, token life) are valid against the keystone chart's own schema.
EXT = ["--set", "tenantUser.username=", "--set", "identityProvider.mode=external",
       "--set", "identityProvider.external.issuer=https://sso.example.test/realms/main",
       "--set", "identityProvider.external.clientId=child-acme.one-os",
       "--set", "identityProvider.external.group=/child:acme.one:member",
       "--set", "identityProvider.external.sessionSeconds=1800"]
ehz = tpl(*EXT)
ebcl = ehz["conf"]["horizon"]["backchannel_logout"]
assert ebcl["enabled"] is True and ebcl["audience"] == "child-acme.one-os" and ebcl["identity_provider"] == "platform", ebcl
assert ebcl["issuer"] == "https://sso.example.test/realms/main"
assert ebcl["jwks_url"] == "https://sso.example.test/realms/main/protocol/openid-connect/certs"
assert set(ebcl) <= set(props), "keys the horizon schema does not declare: %s" % sorted(set(ebcl) - set(props))
errs = list(jsonschema.Draft7Validator(schema).iter_errors(ehz))
assert not errs, "external mode: invalid against the horizon schema:\n" + "\n".join(e.message for e in errs)
with tempfile.TemporaryDirectory() as d:
    vf = os.path.join(d, "v.yaml")
    yaml.safe_dump({"conf": ehz["conf"]}, open(vf, "w"))
    r = subprocess.run(["helm", "template", "h", horizon, "-f", vf], capture_output=True, text=True)
    assert r.returncode == 0, "external mode: horizon chart refused the values:\n" + r.stderr
ekv = keystone_values(*EXT)
assert "clientSecretRef" not in ekv["oidc"] and ekv["oidc"]["cryptoPassphraseRef"]["name"], ekv["oidc"]
oerrs = list(jsonschema.Draft7Validator(oidc_schema).iter_errors(ekv["oidc"]))
assert not oerrs, "external mode: oidc invalid against the keystone schema:\n" + "\n".join(e.message for e in oerrs)
print("OK  external mode: horizon receiver values and keystone oidc values valid against the charts' own schemas")
