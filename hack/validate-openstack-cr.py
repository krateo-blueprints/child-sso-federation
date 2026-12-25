#!/usr/bin/env python3
"""Render this chart's Openstack CR and validate its spec against the blueprint's umbrella
values.schema.json (the schema the Openstack composition CRD is generated from).

usage: validate-openstack-cr.py <chart-dir> <umbrella-values.schema.json> <expected-apiVersion> [<umbrella chart dir or .tgz, or - for none> [<horizon values.schema.json>]]

Asserts, in order:
  1. the CR's apiVersion is exactly the expected one (it must equal the registered catalog version);
  2. spec validates against the schema;
  3. the OIDC client secret and crypto passphrase travel only through oidc.clientSecretRef /
     oidc.cryptoPassphraseRef: no OIDCClientSecret / OIDCCryptoPassphrase directive in
     conf.wsgi_keystone (keystone 0.3.74+ refuses them);
  4. the CR does not set blueprintContract (capabilities are not an umbrella values key);
  5. the keystone image stays on the 2026.1 noble series;
  6. with the umbrella chart given, `helm template -n openstack-system` of it with the CR's spec as
     values exits 0 and renders the <name>-blueprint-descriptor ConfigMap (the render has `fail` guards
     beyond the schema); a SCHEMA-VALID capability override must pass step 2 and be refused here;
  7. Horizon behind the TLS-terminating tenant edge: the proxy/secure-cookie settings are present, with the
     chart's own types, CSRF trusts the same real Horizon host that keystone trusts as dashboard, no `__`
     placeholder is left anywhere in the CR, and the Horizon Service asks for no fixed NodePort;
  8. negative controls: a spec carrying blueprintContract.capabilities, and a deliberately broken
     copy of the schema, must both FAIL validation (so a pass in step 2 means something).
"""
import copy, json, os, subprocess, sys
import jsonschema, yaml

# CSSO_MODE=external validates the CR of identityProvider.mode external instead (the platform's own issuer, public client).
EXTERNAL = os.environ.get("CSSO_MODE") == "external"

chart, schema_path, want_api = sys.argv[1:4]
# the database image comes from the chart's own CI values: the one place it is written for tests and proofs
PIN = yaml.safe_load(open(os.path.join(chart, "ci", "render-values.yaml")))["keycloakDatabase"]["imageName"]
umbrella = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] != "-" else None
horizon_schema_path = sys.argv[5] if len(sys.argv) > 5 else None
schema = json.load(open(schema_path))

EXT_SET = ["--set", "identityProvider.mode=external",
           "--set", "identityProvider.external.issuer=https://sso.example.test/realms/main",
           "--set", "identityProvider.external.clientId=child-acme.one-os",
           "--set", "identityProvider.external.group=/child:acme.one:member",
           "--set", "identityProvider.external.sessionSeconds=1800"] if EXTERNAL else []
# CSSO_CONSOLE_ACR=<level> (with CSSO_MODE=external): the CR with the console check on, validated against the same schemas (the Horizon raw map must take AUTHENTICATION_PLUGINS).
# The chart refuses a level below openstack 0.3.83, the first release whose Openstack object takes spec.console.requiresAcr. Two cases:
#  - rendered as 0.3.83 and checked against the PINNED schema, which does not know the field yet: EXACTLY ONE deviation may come out,
#    spec.console.requiresAcr as an unknown field, nothing else. NOTE: once 0.3.83 is published and pinned this becomes an ordinary validation
#    (no deviation expected; remove CSSO_EXPECT_UNKNOWN_REQUIRES_ACR handling below);
#  - CSSO_CONSOLE_ACR_REFUSAL=1: rendered at the pinned version, the chart must refuse with its sentence.
LEVEL = os.environ.get("CSSO_CONSOLE_ACR") if EXTERNAL else None
if LEVEL:
    EXT_SET += ["--set", "openstack.consoleRequiresAcr=" + LEVEL]
    if os.environ.get("CSSO_CONSOLE_ACR_REFUSAL"):
        pin_ver = want_api.split("/v")[1].replace("-", ".")
        rr = subprocess.run(["helm", "template", "t", chart, "--set", "keycloak.source=installer", "--set", "keycloakDatabase.imageName=" + PIN, "--set", "baseHost=acme-krateo.krateo.dev",
                             "--set", "openstack.project=example-project", "--set", "mfa.username=example-user", "--set", "mfa.adminGroup=example-admins",
                             "--set", "openstack.compositionVersion=" + pin_ver, "--set", "openstack.osInterface=internal", "--set", "openstack.underlayMTU=1460"] + EXT_SET,
                            capture_output=True, text=True)
        want = "openstack.compositionVersion %s is below 0.3.83, the first release that has spec.console.requiresAcr (openstack.consoleRequiresAcr); older releases refuse that field. Set 0.3.83 or later." % pin_ver
        assert rr.returncode != 0 and want in rr.stderr, "the chart must refuse a level at %s with its sentence:\n%s" % (pin_ver, rr.stderr)
        print("OK  a level at the pinned %s is refused with the sentence" % pin_ver)
        sys.exit(0)
    want_api = "composition.krateo.io/v0-3-83"
r0 = subprocess.run(["helm", "template", "t", chart, "--set", "keycloak.source=installer", "--set", "keycloakDatabase.imageName=" + PIN, "--set", "baseHost=acme-krateo.krateo.dev",
                     "--set", "tenantUser.username=" + ("" if EXTERNAL else "example-user"), "--set", "openstack.project=example-project",
                     "--set", "mfa.username=example-user", "--set", "mfa.adminGroup=example-admins",
                     "--set", "openstack.compositionVersion=" + want_api.split("/v")[1].replace("-", "."),
                     "--set", "openstack.osInterface=internal", "--set", "openstack.underlayMTU=1460"] + EXT_SET,
                    capture_output=True, text=True)
assert r0.returncode == 0, "helm template of the chart failed:\n" + r0.stderr
out = r0.stdout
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
if LEVEL:
    # the pinned schema does not know spec.console.requiresAcr: exactly that one deviation, nothing else
    assert spec["console"]["requiresAcr"] == LEVEL, "spec.console.requiresAcr is not the level asked for"
    msgs = [(list(e.absolute_path), e.message) for e in errs]
    assert len(errs) == 1 and msgs[0][0] == ["console"] and "requiresAcr" in msgs[0][1] and "Additional properties" in msgs[0][1], \
        "expected exactly one deviation (spec.console.requiresAcr unknown), got: %r" % (msgs,)
    print("OK  spec validates against", schema_path, "with exactly one deviation: spec.console.requiresAcr unknown to the pinned schema")
    spec = json.loads(json.dumps(spec)); spec["console"].pop("requiresAcr"); errs = []
assert not errs, "spec invalid against schema:\n" + "\n".join(e.message for e in errs)
print("OK  spec validates against", schema_path)

ks = spec["componentValues"]["keystone"]
wsgi = ks["conf"]["wsgi_keystone"]
for lit in ("OIDCClientSecret", "OIDCCryptoPassphrase"):
    assert lit not in wsgi, "literal %s in conf.wsgi_keystone" % lit
assert ks["oidc"]["cryptoPassphraseRef"]["name"]
if EXTERNAL:
    # a public client: Keystone holds no client secret at all, and sends no token-endpoint authentication
    assert "clientSecretRef" not in ks["oidc"], "external mode must not reference a client secret"
    assert "OIDCProviderTokenEndpointAuth" not in wsgi and "OIDCPKCEMethod S256" in wsgi
    assert "keycloak" not in json.dumps(spec).lower(), "external mode CR names the own Keycloak"
    assert spec["enabled"] == ["keystone", "horizon"] and "profile" not in spec, "external mode must enable exactly keystone and horizon"
    pol = ks["conf"]["policy"]
    want = {"identity:create_application_credential", "identity:create_trust", "identity:ec2_create_credential", "identity:create_credential"}
    assert set(pol) == want and set(pol.values()) == {"!"}, "policy must deny exactly the four credential-minting rules: %r" % pol
    assert ks["conf"]["keystone"]["token"]["expiration"] == 1800
    assert "console" not in json.dumps(spec["componentValues"]["horizon"]) or '"projectId"' not in json.dumps(spec["componentValues"]["horizon"])
    print("OK  external mode: public client (no secret, PKCE S256), keystone+horizon only, the four credential rules denied, token life set")
else:
    assert ks["oidc"]["clientSecretRef"]["name"]
    print("OK  secrets only via oidc.clientSecretRef / oidc.cryptoPassphraseRef")

assert "blueprintContract" not in spec and "capabilities" not in json.dumps(spec)
print("OK  CR sets no blueprintContract / capabilities")

img = ks["images"]["tags"]["keystone_api"]
assert ":2026.1-ubuntu_noble-" in img, "keystone image left the 2026.1 noble series: " + img
print("OK  keystone image", img)

# Horizon is passed through the umbrella schema untyped (x-kubernetes-preserve-unknown-fields); its own
# Composition CRD, generated from the horizon chart's schema, is what prunes or types these keys.
hz = spec["componentValues"]["horizon"]
cfg = hz["conf"]["horizon"]["local_settings"]["config"]
for k in ("use_ssl", "csrf_cookie_secure", "session_cookie_secure", "session_cookie_httponly"):
    # strings: the horizon chart renders them verbatim as Python literals (True / False)
    assert cfg.get(k) == "True", "horizon %s must be the string 'True', got %r" % (k, cfg.get(k))
assert cfg.get("secure_proxy_ssl_header") is True, "horizon secure_proxy_ssl_header must be boolean true"
trusted = ks["conf"]["keystone"]["federation"]["trusted_dashboard"]
assert len(trusted) == 1 and trusted[0].startswith("https://") and trusted[0].endswith("/auth/websso/")
host = trusted[0][len("https://"):-len("/auth/websso/")]
assert host and "__" not in host, "no real Horizon host in keystone trusted_dashboard: " + trusted[0]
assert cfg.get("csrf_trusted_origins") == ["https://" + host], \
    "horizon csrf_trusted_origins %r != ['https://%s']" % (cfg.get("csrf_trusted_origins"), host)
assert "__" not in json.dumps(cr), "unsubstituted __PLACEHOLDER__ left in the rendered CR"
net = hz.get("network") or {}
assert ((net.get("dashboard") or {}).get("service") or {}).get("type") == "ClusterIP", "horizon service type must be ClusterIP"
assert (net.get("node_port") or {}).get("enabled") is False, "horizon must not request a fixed NodePort"
print("OK  horizon proxy settings + origin https://%s, no leftover placeholder, ClusterIP and no node port" % host)

if horizon_schema_path:
    hschema = json.load(open(horizon_schema_path))
    herrs = list(jsonschema.Draft7Validator(hschema).iter_errors(hz))
    assert not herrs, "componentValues.horizon invalid against the horizon schema:\n" + "\n".join(e.message for e in herrs)
    # Asserted walk: a key the schema neither declares nor leaves open (preserve-unknown-fields) would be pruned by the CRD.
    def undeclared(node, sch, path):
        if not isinstance(node, dict):
            return []
        props = sch.get("properties", {})
        out = []
        for k, v in node.items():
            if k in props:
                out += undeclared(v, props[k], path + [k])
            elif not sch.get("x-kubernetes-preserve-unknown-fields"):
                out.append(".".join(path + [k]))
        return out
    und = undeclared(hz, hschema, [])
    assert not und, "paths the horizon schema does not declare (the CRD would prune them): %s" % und
    print("OK  componentValues.horizon validates against the horizon schema; every key declared or inside a preserve-unknown-fields object")

bad = copy.deepcopy(spec)
bad["blueprintContract"] = {"capabilities": [{"name": "x"}]}
assert list(jsonschema.Draft7Validator(schema).iter_errors(bad)), "negative control 1 did not fail"
print("OK  negative control: blueprintContract.capabilities in spec is refused")
broken = copy.deepcopy(schema)
broken["required"] = list(broken.get("required", [])) + ["doesNotExist"]
assert list(jsonschema.Draft7Validator(broken).iter_errors(spec)), "negative control 2 did not fail"
print("OK  negative control: broken schema copy rejects the spec")

if umbrella:
    import os, tempfile

    def render(values):
        with tempfile.TemporaryDirectory() as d:
            vf = os.path.join(d, "values.yaml")
            yaml.safe_dump(values, open(vf, "w"))
            return subprocess.run(["helm", "template", "openstack", umbrella, "-n", "openstack-system",
                                   "-f", vf], capture_output=True, text=True)

    r = render(spec)
    assert r.returncode == 0, "umbrella render refused the CR spec:\n" + r.stderr
    descriptors = [d for d in yaml.safe_load_all(r.stdout)
                   if d and d.get("kind") == "ConfigMap" and d["metadata"]["name"].endswith("-blueprint-descriptor")]
    assert descriptors, "render has no <name>-blueprint-descriptor ConfigMap"
    print("OK  umbrella render rc=0, includes", descriptors[0]["metadata"]["name"])

    # A capability override that the SCHEMA accepts: only the render guard may refuse it.
    over = copy.deepcopy(spec)
    defaults = yaml.safe_load(subprocess.run(["helm", "show", "values", umbrella], check=True,
                                             capture_output=True, text=True).stdout)
    over["blueprintContract"] = {**copy.deepcopy(defaults["blueprintContract"]), "capabilities": [{
        "name": "x-override", "title": "Override", "enforcement": "rbac",
        "rules": [{"apiGroups": [""], "resources": ["pods"], "verbs": ["get"]}]}]}
    oerrs = list(jsonschema.Draft7Validator(schema).iter_errors(over))
    assert not oerrs, "override is not schema-valid; control is void: " + oerrs[0].message
    print("OK  capability override passes the schema step")
    r = render(over)
    assert r.returncode != 0, "umbrella render accepted blueprintContract.capabilities"
    assert "capabilit" in r.stderr, "render failed, but not on capabilities:\n" + r.stderr
    print("OK  negative control: schema-valid capability override passes the schema, refused by the render")
