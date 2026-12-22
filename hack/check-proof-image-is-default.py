#!/usr/bin/env python3
"""The Keystone image the sign-in proof runs (hack/ci/main-keycloak-proof/run.sh, KEYSTONE_IMAGE) must be the image this chart
names by default (helm/child-sso-federation/values.yaml, keystoneImage), digest included. A tenant that sets no keystoneImage
gets the chart's default, so a proof that ran another image would say nothing about it.

  check-proof-image-is-default.py              the repository files; exit 1 when they differ
  check-proof-image-is-default.py --self-test  a planted difference must be caught
"""
import re, sys, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
RUN = ROOT / "hack/ci/main-keycloak-proof/run.sh"
VALUES = ROOT / "helm/child-sso-federation/values.yaml"


def proof_image(text):
    m = re.search(r"^KEYSTONE_IMAGE='([^']+)'\s*$", text, re.M)
    return m.group(1) if m else None


def default_image(text):
    m = re.search(r'^keystoneImage:\s*"([^"]+)"\s*(?:#.*)?$', text, re.M)
    return m.group(1) if m else None


def check(run_text, values_text):
    p, d = proof_image(run_text), default_image(values_text)
    if not p:
        return "no KEYSTONE_IMAGE='...' line in run.sh"
    if not d:
        return 'no keystoneImage: "..." line in values.yaml'
    if "@sha256:" not in p or "@sha256:" not in d:
        return f"both must be pinned by digest: proof {p!r}, default {d!r}"
    if p != d:
        return f"the proof runs {p} but the chart's default is {d}"
    return None


def self_test(run, val):
    """Plants are derived from the image that is really in the files, so a correct bump of the image does not break the test."""
    first = check(run, val)
    if first is not None:
        sys.exit("self-test: the repository files must pass first: " + first)
    img = proof_image(run)
    ref, digest = img.split("@sha256:", 1)
    last = digest[-1]
    other = "0" if last != "0" else "1"
    plants = {
        "a different tag": ref + "x" + "@sha256:" + digest,
        "a different digest": ref + "@sha256:" + digest[:-1] + other,
        "no digest": ref,
    }
    for name, planted_image in plants.items():
        planted = run.replace("KEYSTONE_IMAGE='" + img + "'", "KEYSTONE_IMAGE='" + planted_image + "'", 1)
        if planted == run or check(planted, val) is None:
            sys.exit("self-test FAILED: " + name + " was not caught")
    print("self-test ok: " + ", ".join(plants) + " are all caught")


def main():
    if "--self-test" in sys.argv:
        self_test(RUN.read_text(), VALUES.read_text())
        return
    err = check(RUN.read_text(), VALUES.read_text())
    if err:
        print("::error::" + err)
        sys.exit(1)
    print("the proof's Keystone image is the chart's default: " + proof_image(RUN.read_text()))


main()
