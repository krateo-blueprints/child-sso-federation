#!/usr/bin/env python3
"""Render this chart's Openstack CR and validate its spec against the blueprint's umbrella
values.schema.json (the schema the Openstack composition CRD is generated from).

usage: validate-openstack-cr.py <chart-dir> <umbrella-values.schema.json> <expected-apiVersion>

Asserts, in order:
  1. the CR's apiVersion is exactly the expected one (it must equal the registered catalog version);
  2. spec validates against the schema;
  3. the OIDC client secret and crypto passphrase travel only through oidc.clientSecretRef /
     oidc.cryptoPassphraseRef: no OIDCClientSecret / OIDCCryptoPassphrase directive in
     conf.wsgi_keystone (keystone 0.3.74+ refuses them);
  4. the CR does not set blueprintContract (capabilities are not an umbrella values key);
  5. the keystone image stays on the 2026.1 noble series;
  6. negative controls: a spec carrying blueprintContract.capabilities, and a deliberately broken
     copy of the schema, must both FAIL validation (so a pass in step 2 means something).
"""
import copy, json, subprocess, sys
import jsonschema, yaml

chart, schema_path, want_api = sys.argv[1:4]
schema = json.load(open(schema_path))

out = subprocess.run(["helm", "template", "t", chart, "--set", "baseHost=acme-krateo.krateo.dev",
                      "--set", "demoUser=acme"], check=True, capture_output=True, text=True).stdout
cr = None
for doc in yaml.safe_load_all(out):
    if doc and doc.get("kind") == "ConfigMap" and "openstack.yaml" in (doc.get("data") or {}):
        cr = yaml.safe_load(doc["data"]["openstack.yaml"])
assert cr, "no rendered Openstack CR found"
assert cr["kind"] == "Openstack"
assert cr["apiVersion"] == want_api, "apiVersion %s != %s" % (cr["apiVersion"], want_api)
spec = cr["spec"]

jsonschema.Draft7Validator.check_schema(schema)
errs = list(jsonschema.Draft7Validator(schema).iter_errors(spec))
assert not errs, "spec invalid against schema:\n" + "\n".join(e.message for e in errs)
print("OK  spec validates against", schema_path)

ks = spec["componentValues"]["keystone"]
wsgi = ks["conf"]["wsgi_keystone"]
for lit in ("OIDCClientSecret", "OIDCCryptoPassphrase"):
    assert lit not in wsgi, "literal %s in conf.wsgi_keystone" % lit
assert ks["oidc"]["clientSecretRef"]["name"] and ks["oidc"]["cryptoPassphraseRef"]["name"]
print("OK  secrets only via oidc.clientSecretRef / oidc.cryptoPassphraseRef")

assert "blueprintContract" not in spec and "capabilities" not in json.dumps(spec)
print("OK  CR sets no blueprintContract / capabilities")

img = ks["images"]["tags"]["keystone_api"]
assert ":2026.1-ubuntu_noble-" in img, "keystone image left the 2026.1 noble series: " + img
print("OK  keystone image", img)

bad = copy.deepcopy(spec)
bad["blueprintContract"] = {"capabilities": [{"name": "x"}]}
assert list(jsonschema.Draft7Validator(schema).iter_errors(bad)), "negative control 1 did not fail"
print("OK  negative control: blueprintContract.capabilities in spec is refused")
broken = copy.deepcopy(schema)
broken["required"] = list(broken.get("required", [])) + ["doesNotExist"]
assert list(jsonschema.Draft7Validator(broken).iter_errors(spec)), "negative control 2 did not fail"
print("OK  negative control: broken schema copy rejects the spec")
