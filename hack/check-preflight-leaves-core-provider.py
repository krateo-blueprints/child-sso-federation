#!/usr/bin/env python3
"""The installer owns the child's core-provider: no script this chart renders may change a Deployment.

    check-preflight-leaves-core-provider.py FILE...        every FILE is a rendered manifest (helm template output) or a script
    check-preflight-leaves-core-provider.py --self-test FIXTURE   the check must FAIL on FIXTURE (planted fault: the old block)

A line that is continued with a backslash is read as one command. Forbidden: kubectl set image, kubectl patch on a
deployment, kubectl rollout restart/status/undo, kubectl scale/edit/replace on a deployment, and a core-provider image reference.
Run with `python3 -I`.
"""
import re
import sys

FORBIDDEN = [
    (r"\bkubectl\b[^\n]*\bset\s+image\b", "kubectl set image"),
    (r"\bkubectl\b[^\n]*\bpatch\s+(deploy|deployment|deployments)\b", "kubectl patch on a deployment"),
    (r"\bkubectl\b[^\n]*\brollout\s+(restart|status|undo|pause|resume)\b", "kubectl rollout"),
    (r"\bkubectl\b[^\n]*\b(scale|edit|replace|delete)\s+(deploy|deployment|deployments)\b", "kubectl scale/edit/replace/delete on a deployment"),
    (r"core-provider:[0-9]", "a core-provider image reference"),
]


def findings(text):
    joined = re.sub(r"\\\n\s*", " ", text)
    out = []
    for pat, what in FORBIDDEN:
        for m in re.finditer(pat, joined):
            out.append((what, m.group(0)[:120]))
    return out


def main(argv):
    if argv[:1] == ["--self-test"]:
        found = findings(open(argv[1], encoding="utf-8").read())
        kinds = {w for w, _ in found}
        want = {"kubectl set image", "kubectl patch on a deployment", "kubectl rollout", "a core-provider image reference"}
        if not want <= kinds:
            print(f"SELF-TEST FAILED: the fixture {argv[1]} was not caught for: {sorted(want - kinds)}")
            return 1
        print(f"self-test ok: the old block is caught ({len(found)} findings: {sorted(kinds)})")
        return 0
    bad = 0
    for path in argv:
        for what, line in findings(open(path, encoding="utf-8").read()):
            print(f"{path}: {what}: {line}")
            bad += 1
    if bad:
        print(f"{bad} place(s) change a Deployment: the installer owns core-provider, this chart only waits for it")
        return 1
    print("ok: no rendered script changes a Deployment")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
