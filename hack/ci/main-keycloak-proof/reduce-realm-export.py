#!/usr/bin/env python3
"""Reduces a Keycloak partial export of a realm built by the krateo-keycloak-realm chart to what the sign-in proof needs: the sign-in flows, the
authenticator configurations, the flow bindings and the acr level map. An ALLOW-LIST: every other field of the export (users, clients, components and
key providers, smtpServer, secrets, ...) is dropped by construction, whatever it contains.

  reduce-realm-export.py EXPORT.json CHART_VERSION > fixtures/realm-flow-<CHART_VERSION>.json

How the export is made (krateo-keycloak-realm, hack/e2e/realm-flow.sh at the chart's tag, in a kind cluster, after the switch to realmFlow):
  api POST "/partial-export?exportClients=false&exportGroupsAndRoles=false" -d "{}"  > realm-export.json
"""
import json, sys

KEEP = ("authenticationFlows", "authenticatorConfig", "browserFlow", "directGrantFlow", "registrationFlow", "resetCredentialsFlow",
        "clientAuthenticationFlow", "dockerAuthenticationFlow", "firstBrokerLoginFlow")


def reduce(export, version):
    out = {"_source": {"chart": "krateo-keycloak-realm", "version": version, "values": "stepUpLadder.enabled=true, stepUpLadder.realmFlow=true",
                       "flowTemplates": "helm/krateo-keycloak-realm/templates/realmflow.yaml, stepupladder.yaml"}}
    for k in KEEP:
        if k in export:
            out[k] = export[k]
    out["attributes"] = {k: v for k, v in (export.get("attributes") or {}).items() if k.startswith("acr.")}
    return out


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    json.dump(reduce(json.load(open(sys.argv[1])), sys.argv[2]), sys.stdout, indent=1, sort_keys=True)
    print()
