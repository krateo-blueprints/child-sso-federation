#!/usr/bin/env python3
"""The realm fixture of the sign-in proof (hack/ci/main-keycloak-proof/fixtures/realm-flow-*.json) is public, so it must hold nothing but flows.

  check-realm-fixture.py            the repository's fixtures; exit 1 on anything outside the allow-lists
  check-realm-fixture.py --self-test  planted controls must be caught

Three checks: (1) the top-level keys are in an allow-list; (2) the keys of every authenticator configuration are in a short allow-list (a new one
needs a deliberate edit here); (3) no KEY anywhere is named like a secret holder. Authenticator NAMES (client-secret, auth-username-password-form,
conditional-credential) are values, not keys, and are not looked at.
"""
import glob, json, os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOP = {"_source", "authenticationFlows", "authenticatorConfig", "browserFlow", "directGrantFlow", "registrationFlow", "resetCredentialsFlow",
       "clientAuthenticationFlow", "dockerAuthenticationFlow", "firstBrokerLoginFlow", "attributes"}
CONFIG_ALLOW = {"check_result", "credentials", "flow_to_check", "loa-condition-level", "loa-max-age", "require.password.update.after.registration",
                "update.profile.on.first.login"}
BAD_KEY = re.compile(r"(?i)secret|private|certificate|smtp|users?$|components?$|bindCredential|^value$|^password$|^passwords$|token|key$|pem")


def problems(doc):
    out = []
    for k in doc:
        if k not in TOP:
            out.append(f"top-level key {k!r} is not allowed")
    for k in doc.get("attributes", {}):
        if not k.startswith("acr."):
            out.append(f"attribute {k!r} is not an acr.* attribute")
    for c in doc.get("authenticatorConfig", []):
        for k in (c.get("config") or {}):
            if k not in CONFIG_ALLOW:
                out.append(f"authenticator configuration {c.get('alias')!r} has the key {k!r}, which is not in the allow-list")
        for k in c:
            if k not in {"id", "alias", "config"}:
                out.append(f"authenticator configuration {c.get('alias')!r} has the field {k!r}")

    def walk(x, path):
        if isinstance(x, dict):
            for k, v in x.items():
                if BAD_KEY.search(k) and path != "authenticatorConfig[].config":
                    out.append(f"key {k!r} at {path} looks like a secret holder")
                walk(v, path + "." + k if path else k)
        elif isinstance(x, list):
            for v in x:
                walk(v, path + "[]")
    walk({k: v for k, v in doc.items() if k != "authenticatorConfig"}, "")
    return out


def main():
    files = sorted(glob.glob(os.path.join(ROOT, "hack/ci/main-keycloak-proof/fixtures/realm-flow-*.json")))
    if len(files) != 1:
        sys.exit(f"exactly one realm fixture is allowed (run.sh, this check and the freshness check all use it), found {len(files)}: "
                 + ", ".join(os.path.basename(f) for f in files))
    bad = 0
    for f in files:
        p = problems(json.load(open(f)))
        for m in p:
            print(f"{os.path.relpath(f, ROOT)}: {m}", file=sys.stderr)
        bad += len(p)
        print(f"{os.path.relpath(f, ROOT)}: {'OK, only flows' if not p else str(len(p)) + ' problem(s)'}")
    sys.exit(1 if bad else 0)


def self_test():
    base = {"authenticationFlows": [{"alias": "a", "authenticationExecutions": [{"authenticator": "client-secret", "requirement": "REQUIRED"}]}],
            "authenticatorConfig": [{"id": "1", "alias": "c", "config": {"credentials": "webauthn-passwordless"}}], "attributes": {"acr.loa.map": "{}"}}
    assert not problems(base), problems(base)
    for name, mut in {
        "a client secret key": lambda d: d.update(clients=[{"clientSecret": "x"}]),
        "users": lambda d: d.update(users=[{"username": "u"}]),
        "key providers": lambda d: d.update(components={"org.keycloak.keys.KeyProvider": [{"config": {"privateKey": ["x"]}}]}),
        "smtp": lambda d: d.update(smtpServer={"password": "x"}),
        "a non-acr attribute": lambda d: d["attributes"].update(foo="bar"),
        "an unknown config key": lambda d: d["authenticatorConfig"][0]["config"].update(bindPassword="x"),
        "a secret key deep in a flow": lambda d: d["authenticationFlows"][0]["authenticationExecutions"][0].update(clientSecret="x"),
    }.items():
        import copy
        d = copy.deepcopy(base); mut(d)
        assert problems(d), f"planted control not caught: {name}"
    print("self-test ok: every planted control is caught, authenticator names are not mistaken for secrets")


if __name__ == "__main__":
    self_test() if "--self-test" in sys.argv else main()
