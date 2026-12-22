#!/usr/bin/env python3
"""No RestDefinition of the KOG charts this chart pins may delegate through an apiRef.

Usage: check-no-delegating-apiref.py <chart dir>     check the pinned charts
       check-no-delegating-apiref.py --self-test     prove the check refuses a fixture and accepts a clean document
       check-no-delegating-apiref.py --file <yaml>   scan a rendered file: exit 1 when it holds a delegating apiRef

A RestDefinition whose observe/create/update/delete is delegated (observeApiRef, createApiRef, updateApiRef,
deleteApiRef) makes the oasgen-provider call snowplow and authn URLs. The child profile does not set those URLs on the
child's oasgen-provider, so the delegating call has nowhere to go. The charts come from charts.keystoneKog and
charts.neutronKog in <chart dir>/values.yaml: version (and digest when one is declared) are read there, nothing is
hard-coded, and the charts are pulled anonymously over HTTPS from the registry with helm. Every RestDefinition the chart
can generate is rendered (each `restdefinitions.<kind>` forced on), so a kind that is off by default cannot hide one.
Needs helm and PyYAML.
"""
import pathlib, re, subprocess, sys, tarfile, tempfile
import yaml

PATTERN = re.compile("apiref", re.I)
MSG = ("a delegating apiRef needs snowplow/authn URLs on the child's oasgen-provider, which the child profile does not set; "
       "this RestDefinition would call an endpoint that does not exist in the child")


def run(*a):
    r = subprocess.run(a, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"FAIL {' '.join(a[:3])}: {r.stderr.strip() or r.stdout.strip()}")
    return r.stdout


def refs(node, path=""):
    """Every key whose name contains 'apiref' (case-insensitive), anywhere under a RestDefinition."""
    if isinstance(node, dict):
        for k, v in node.items():
            if PATTERN.search(str(k)):
                yield f"{path}.{k}".lstrip(".")
            yield from refs(v, f"{path}.{k}")
    elif isinstance(node, list):
        for i, v in enumerate(node):
            yield from refs(v, f"{path}[{i}]")


def scan(docs):
    """-> (number of RestDefinitions, [(name, path)] of delegating refs)"""
    n, bad = 0, []
    for d in docs:
        if isinstance(d, dict) and d.get("kind") == "RestDefinition":
            n += 1
            bad += [(d.get("metadata", {}).get("name", "?"), p) for p in refs(d.get("spec", {}))]
    return n, bad


def self_test():
    here = pathlib.Path(__file__).resolve().parent
    fx = list(yaml.safe_load_all((here / "fixtures" / "restdefinition-delegating-apiref.yaml").read_text()))
    n, bad = scan(fx)
    ok = n == 1 and [p for _, p in bad] == ["resource.observeApiRef"]
    print(("PASS" if ok else "FAIL") + f" self-test: the fixture with observeApiRef is refused ({n} RestDefinition, {bad})")
    clean = [{"kind": "RestDefinition", "metadata": {"name": "c"}, "spec": {"resource": {"kind": "X"}}}]
    n2, bad2 = scan(clean)
    ok2 = n2 == 1 and not bad2
    print(("PASS" if ok2 else "FAIL") + f" self-test: a RestDefinition without a delegating ref is accepted ({n2}, {bad2})")
    # case-insensitive: lower-case and upper-case spellings are caught as well
    odd = [{"kind": "RestDefinition", "metadata": {"name": "o"}, "spec": {"a": {"deleteapiref": 1}, "b": [{"UpdateAPIRef": 1}]}}]
    ok3 = len(scan(odd)[1]) == 2
    print(("PASS" if ok3 else "FAIL") + " self-test: the match is case-insensitive")
    return ok and ok2 and ok3


def main():
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(0 if self_test() else 1)
    if sys.argv[1:2] == ["--file"]:
        n, bad = scan(list(yaml.safe_load_all(pathlib.Path(sys.argv[2]).read_text())))
        for name, p in bad:
            print(f"FAIL RestDefinition {name} declares {p}: {MSG}")
        sys.exit(1 if bad or n < 1 else 0)
    chart = pathlib.Path(sys.argv[1])
    vals = yaml.safe_load((chart / "values.yaml").read_text())
    tmp = pathlib.Path(tempfile.mkdtemp())
    failed = False
    for key in ("keystoneKog", "neutronKog"):
        c = vals["charts"][key]
        ref = f"{c['url']}:{c['version']}" + (f"@{c['digest']}" if c.get("digest") else "")
        out = tmp / key
        out.mkdir()
        run("helm", "pull", ref, "-d", str(out))
        tgz = next(out.glob("*.tgz"))
        with tarfile.open(tgz) as tf:
            defaults = yaml.safe_load(tf.extractfile(next(m for m in tf.getmembers() if m.name.count("/") == 1 and m.name.endswith("/values.yaml"))))
        sets = [x for k in defaults.get("restdefinitions", {}) for x in ("--set", f"restdefinitions.{k}.enabled=true")]
        # keystone 0.5.0 and neutron 0.4.1 require the catalog interface and have no default for it
        sets += ["--set", "authBridge.osInterface=internal"]
        docs = list(yaml.safe_load_all(run("helm", "template", "x", str(tgz), "-n", "krateo-system", *sets)))
        n, bad = scan(docs)
        if n < 1:
            print(f"FAIL {key} {c['version']}: no RestDefinition was found in the render; an empty or failed render must not pass")
            failed = True
            continue
        print(f"{key} {c['version']}: {n} RestDefinitions rendered (all kinds on), {len(bad)} delegating apiRef")
        for name, p in bad:
            print(f"FAIL {key} {c['version']}: RestDefinition {name} declares {p}: {MSG}")
            failed = True
    if failed:
        sys.exit(1)
    print("OK")


main()
