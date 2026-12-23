#!/usr/bin/env python3
"""Every operator object this chart writes, checked key by key against the values.schema.json of the operator chart it
instantiates (the schema core-provider builds the object's CRD from).

Usage: validate-operator-objects.py <chart dir> [<dir with pulled operator charts: NAME-VERSION.tgz> [<openstack umbrella values.schema.json>]]
(helm, pyyaml and jsonschema required; without the second argument the charts are pulled anonymously from the registry)

Why: `kubectl apply --server-side` of an object with a key its CRD does not declare ends with "field not declared in schema",
the bootstrap job stops, and nothing is created. A values schema that validates (additionalProperties left open) does not catch
that, so this checks the KEYS: every key set under spec must be declared in the schema, recursively; an unknown key is red.
A map whose values have a schema (additionalProperties as a schema) is followed into; a node without `properties` is free-form.

1. Render the chart with everything that writes an operator object switched on, and take every composition.krateo.io object
   out of the ConfigMaps' *.yaml entries. Their kinds (the Openstack umbrella object aside, validated by validate-openstack-cr.py) must be exactly the five this chart is known to write (so a renamed or
   dropped object makes this red instead of unchecked) and each must map to a pinned chart in values.yaml `charts`.
2. Check each object's spec against the schema of the chart pinned for its kind (charts.<name>.version).
4. With the umbrella chart's values.schema.json given (third argument), the Openstack object itself gets the same key check, in both
   identity provider modes (own, external). Parts of that schema are free-form (componentValues.horizon and componentValues.keystone, whose
   real schemas are those of the horizon and keystone charts): the output lists them, so nobody takes them for checked.
3. Planted controls, so a pass means something: the Keystone object as 0.3.0 wrote it (identity_provider, mapping,
   federation_protocol, group_role_assignment, which the 0.5.0 operator does not declare) must be red and name exactly those
   four; an undeclared key at the top of each object's spec, and one nested in each object's first map, must be red too.
"""
import copy, json, pathlib, subprocess, sys, tarfile, tempfile
import yaml

chart = pathlib.Path(sys.argv[1])
given = pathlib.Path(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2] != "-" else None
umbrella_path = sys.argv[3] if len(sys.argv) > 3 else None
vals = yaml.safe_load((chart / "values.yaml").read_text())
tmp = pathlib.Path(tempfile.mkdtemp())

KINDS = {  # object kind -> key under values.yaml `charts` and the chart's name in the registry
    "Keycloak": ("keycloak", "keycloak"),
    "KeycloakConfigKog": ("keycloakConfigKog", "keycloak-config-kog"),
    "OpenstackKeystoneOperatorKog": ("keystoneKog", "openstack-keystone-operator-kog"),
    "OpenstackNeutronOperatorKog": ("neutronKog", "openstack-neutron-operator-kog"),
    "OpenstackCinderProviderKog": ("cinderKog", "openstack-cinder-provider-kog"),
}
# The 0.3.0 Keystone object: these four were set and are not declared by the 0.5.0 operator chart.
KEYSTONE_030 = ["identity_provider", "mapping", "federation_protocol", "group_role_assignment"]


def run(*a):
    r = subprocess.run(a, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"FAIL {' '.join(a[:3])}: {r.stderr.strip() or r.stdout.strip()}")
    return r.stdout


def check(ok, what):
    print(("PASS " if ok else "FAIL ") + what)
    if not ok:
        sys.exit(1)


def schema_of(key, name):
    url, version = vals["charts"][key]["url"], vals["charts"][key]["version"]
    if given:
        tgz = given / f"{name}-{version}.tgz"
    else:
        d = tmp / key
        d.mkdir()
        ref = url + ":" + version + ("@" + vals["charts"][key]["digest"] if "digest" in vals["charts"][key] else "")
        run("helm", "pull", ref, "-d", str(d))
        tgz = next(d.glob("*.tgz"))
    with tarfile.open(tgz) as tf:
        m = next(m for m in tf.getmembers() if m.name.count("/") == 1 and m.name.endswith("/values.schema.json"))
        return json.load(tf.extractfile(m))


def resolve(node, root):
    while isinstance(node, dict) and "$ref" in node:
        ref = node["$ref"]
        if not ref.startswith("#/"):
            return {}
        n = root
        for p in ref[2:].split("/"):
            n = n[p]
        node = n
    return node if isinstance(node, dict) else {}


def branches(node, root):
    node = resolve(node, root)
    out = [node]
    for k in ("allOf", "anyOf", "oneOf"):
        for b in node.get(k, []):
            out += branches(b, root)
    return out


def undeclared(node, obj, root, path=""):
    """Paths of keys in obj that the schema node does not declare."""
    if not isinstance(obj, dict):
        if isinstance(obj, list):
            bs = branches(node, root)
            items = [resolve(b.get("items", {}), root) for b in bs if isinstance(b.get("items"), dict)]
            out = []
            for i, v in enumerate(obj):
                out += undeclared(items[0] if items else {}, v, root, f"{path}[{i}]")
            return out
        return []
    bs = branches(node, root)
    props = {}
    ap_schemas = []
    ap_true = False
    declared = False
    for b in bs:
        if "properties" in b:
            declared = True
            props.update(b["properties"])
        ap = b.get("additionalProperties")
        if isinstance(ap, dict):
            ap_schemas.append(ap)
        elif ap is True:
            ap_true = True
    if not declared:
        return []  # free-form object
    out = []
    for k, v in obj.items():
        p = f"{path}.{k}" if path else k
        if k in props:
            out += undeclared(props[k], v, root, p)
        elif ap_schemas:
            out += undeclared(ap_schemas[0], v, root, p)
        elif ap_true:
            continue
        else:
            out.append(p)
    return out


def freeform(node, obj, root, path=""):
    """Paths of non-empty maps the schema leaves free-form (no `properties`): their keys are NOT checked."""
    if isinstance(obj, list):
        items = [resolve(b.get("items", {}), root) for b in branches(node, root) if isinstance(b.get("items"), dict)]
        out = []
        for i, v in enumerate(obj):
            out += freeform(items[0] if items else {}, v, root, f"{path}[{i}]")
        return out
    if not isinstance(obj, dict) or not obj:
        return []
    bs = branches(node, root)
    props, ap_schemas = {}, []
    for b in bs:
        props.update(b.get("properties", {}))
        if isinstance(b.get("additionalProperties"), dict):
            ap_schemas.append(b["additionalProperties"])
    if not any("properties" in b for b in bs):
        return [path]
    out = []
    for k, v in obj.items():
        child = props.get(k, ap_schemas[0] if ap_schemas else {})
        out += freeform(child, v, root, f"{path}.{k}")
    return out


base = ["-f", str(chart / "ci/render-values.yaml"), "--set", "openstack.tenantServiceUser.enabled=true", "--set", "openstack.platformNeutron.enabled=true"]
objects = []
for d in yaml.safe_load_all(run("helm", "template", "t", str(chart), *base)):
    if isinstance(d, dict) and d.get("kind") == "ConfigMap":
        for k, v in (d.get("data") or {}).items():
            if not (k.endswith(".yaml") and isinstance(v, str) and "composition.krateo.io" in v):
                continue
            for o in yaml.safe_load_all(v):
                if isinstance(o, dict) and str(o.get("apiVersion", "")).startswith("composition.krateo.io/"):
                    objects.append((d["metadata"]["name"], k, o))
# The Openstack umbrella object is checked against its own schema by hack/validate-openstack-cr.py.
objects = [x for x in objects if x[2]["kind"] != "Openstack"]
kinds = sorted(o["kind"] for _, _, o in objects)
# Keycloak is written twice ON PURPOSE: the preflight ConfigMap carries the Keycloak CR (key keycloak.yaml) and the same CR with the database's storage
# class marker (key keycloak-class.yaml), which the Job picks when a class is asked for or already on the CR. Both are validated like every other
# object below; any other repeat, or a Keycloak from anywhere else, is still an error.
kc = [(k, o) for _, k, o in objects if o["kind"] == "Keycloak"]
kc_keys = sorted(k for k, _ in kc)
kc_base = next((o for k, o in kc if k == "keycloak.yaml"), None)
kc_cls = next((o for k, o in kc if k == "keycloak-class.yaml"), None)
def class_variant_ok(base, variant):
    """The class variant is the base object plus storage.storageClass: __KCSC__ and nothing else."""
    stripped = json.loads(json.dumps(variant))
    storage = stripped.get("spec", {}).get("db", {}).get("cloudnativepg", {}).get("storage", {})
    marker = storage.pop("storageClass", None)
    base_storage = base.get("spec", {}).get("db", {}).get("cloudnativepg", {}).get("storage", {})
    return marker == "__KCSC__" and stripped == base and "storageClass" not in base_storage
kc_ok = kc_keys == ["keycloak-class.yaml", "keycloak.yaml"] and class_variant_ok(kc_base, kc_cls)
check(kc_ok, "Keycloak appears twice and only for the storage class: keycloak.yaml, and keycloak-class.yaml = the same object plus "
             f"db.cloudnativepg.storage.storageClass __KCSC__ and nothing else ({kc_keys})")
_planted = json.loads(json.dumps(kc_cls)) if kc_cls else {}
_planted.setdefault("spec", {}).setdefault("keycloak", {})["plantedExtraField"] = True
check(kc_base is not None and kc_cls is not None and not class_variant_ok(kc_base, _planted),
      "control: a class variant that differs from the base in anything but the storage class is red")
others = sorted(o["kind"] for _, _, o in objects if o["kind"] != "Keycloak")
check(set(others) | {"Keycloak"} == set(KINDS) and others.count("OpenstackNeutronOperatorKog") == 2 and len(others) == 5,
      f"apart from that, the chart writes operator objects of exactly the four other known kinds (neutron twice, tenant and platform): {others}")
schemas = {}
bad = []
for cm, key, o in objects:
    ckey, cname = KINDS[o["kind"]]
    if ckey not in schemas:
        schemas[ckey] = schema_of(ckey, cname)
    want = "composition.krateo.io/v" + vals["charts"][ckey]["version"].replace(".", "-")
    check(o["apiVersion"] == want, f"{o['kind']} {o['metadata']['name']} ({cm}/{key}): apiVersion {o['apiVersion']} is derived from the pinned chart {vals['charts'][ckey]['version']}")
    un = undeclared(schemas[ckey], o.get("spec", {}), schemas[ckey], "spec")
    print(f"  {o['kind']} {o['metadata']['name']}: {len(un)} undeclared key(s) {un}")
    bad += [(o["kind"], u) for u in un]
check(not bad, "every key every operator object sets is declared in the values.schema.json of its pinned operator chart" + "".join(f"\n  {k}: {u}" for k, u in bad))

# --- planted controls
ks = next(o for _, _, o in objects if o["kind"] == "OpenstackKeystoneOperatorKog")
old = copy.deepcopy(ks)
for k in KEYSTONE_030:
    old["spec"]["restdefinitions"][k] = {"enabled": True if k != "group_role_assignment" else False}
got = sorted(undeclared(schemas["keystoneKog"], old["spec"], schemas["keystoneKog"], "spec"))
want = sorted(f"spec.restdefinitions.{k}" for k in KEYSTONE_030)
check(got == want, f"control: the Keystone object as 0.3.0 wrote it is red and names exactly the four keys: {got}")
for _, _, o in objects:
    ckey = KINDS[o["kind"]][0]
    top = copy.deepcopy(o["spec"])
    top["zzUndeclared"] = True
    check(undeclared(schemas[ckey], top, schemas[ckey], "spec") == ["spec.zzUndeclared"], f"control: an undeclared key at the top of the {o['kind']} spec ({o['metadata']['name']}) is red")
    nested = copy.deepcopy(o["spec"])
    first = next((k for k, v in nested.items() if isinstance(v, dict) and v), None)
    if first:
        nested[first]["zzUndeclared"] = True
        check(undeclared(schemas[ckey], nested, schemas[ckey], "spec") == [f"spec.{first}.zzUndeclared"],
              f"control: an undeclared key nested under spec.{first} of the {o['kind']} spec ({o['metadata']['name']}) is red")

# --- the Openstack object itself (the umbrella chart's values), both identity provider modes
if umbrella_path:
    umb = json.load(open(umbrella_path))
    EXT = ["--set", "identityProvider.mode=external", "--set", "identityProvider.external.issuer=https://sso.example.test/realms/main",
           "--set", "identityProvider.external.clientId=child-acme.one-os", "--set", "identityProvider.external.group=/child:acme.one:member",
           "--set", "identityProvider.external.sessionSeconds=1800"]
    for mode, extra in (("own", []), ("external", EXT + ["--set", "tenantUser.username="])):
        cr = None
        for d in yaml.safe_load_all(run("helm", "template", "t", str(chart), "-f", str(chart / "ci/render-values.yaml"), *extra)):
            if isinstance(d, dict) and d.get("kind") == "ConfigMap":
                for k, v in (d.get("data") or {}).items():
                    if k == "openstack.yaml":
                        cr = yaml.safe_load(v)
        check(cr is not None and cr["kind"] == "Openstack", f"[{mode}] the Openstack object is rendered")
        un = undeclared(umb, cr["spec"], umb, "spec")
        ff = sorted(set(freeform(umb, cr["spec"], umb, "spec")))
        print(f"  [{mode}] Openstack spec: {len(un)} undeclared key(s) {un}")
        print(f"  [{mode}] NOT checked, free-form in the umbrella schema ({len(ff)}): {ff}")
        check(not un, f"[{mode}] every key the Openstack object sets is declared in the umbrella values.schema.json of openstack {yaml.safe_load((chart / 'ci/render-values.yaml').read_text())['openstack']['compositionVersion']}" + "".join(f"\n  {u}" for u in un))
        top = copy.deepcopy(cr["spec"])
        top["zzUndeclared"] = True
        check(undeclared(umb, top, umb, "spec") == ["spec.zzUndeclared"], f"[{mode}] control: an undeclared key at the top of the Openstack spec is red")
        cv = copy.deepcopy(cr["spec"])
        first = next(k for k, v in cv.items() if isinstance(v, dict) and v and k != "componentValues" and "properties" in resolve(umb["properties"].get(k, {}), umb))
        cv[first]["zzUndeclared"] = True
        check(undeclared(umb, cv, umb, "spec") == [f"spec.{first}.zzUndeclared"], f"[{mode}] control: an undeclared key nested under spec.{first} is red")
print("OK")
