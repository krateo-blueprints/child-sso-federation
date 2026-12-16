# child-sso-federation

Brings a freshly-provisioned Krateo **child** up **fully SSO-federated with OpenStack**
— with zero manual steps — as an additional `vcluster.helm[]` entry installed inside the
child's `krateo-system` namespace.

It delivers, per tenant, idempotently and wave-sequenced via plain bootstrap Jobs (no Helm
hooks):

- **Keycloak IdP** (realm `krateo`, clients, https issuer) + **Keystone OIDC federation**
  (IdentityProvider / mapping / protocol, `keycloak` domain, the project named by `openstack.project`) + **Horizon WebSSO**.
- **basic-auth token-bridge**: verifies a Krateo authn JWT locally (HS256) and mints a native
  Keystone token → Horizon logs the user straight in (no second login).
- **step-up MFA** on the child apiserver: a Keycloak `browser-mfa` flow + a `kubernetes` public
  client + a user with TOTP (`mfa.username`), plus a `ValidatingAdmissionPolicy` requiring `acr=2` (a fresh
  second factor) to DELETE a `composition.krateo.io` — enforced against the child's own apiserver
  (paired with `selfservice-krateo` ≥ 0.2.4 which wires `--authentication-config`).

## Required values (no defaults)
Run-specific values are inputs, never baked defaults. The render fails with a message naming the key when one is missing:

| key | required when | meaning |
|---|---|---|
| `baseHost` | always | the child external base host |
| `openstack.project` | always | Keystone project federated users are provisioned into |
| `mfa.username` | `mfa.enabled` (default true) | Keycloak user enrolled with password + TOTP |
| `mfa.adminGroup` | `mfa.enabled` | Keycloak group allowed to delete Compositions after step-up |

Optional: `mfa.email`, `mfa.firstName`, `mfa.lastName` (names default to the username; email is omitted when empty).

**Breaking values change** (callers that relied on the old defaults): `mfa.demoUser` is renamed `mfa.username`,
`openstack.demoProject` is renamed `openstack.project`, and the old defaults for `mfa.demoUser`, `mfa.adminGroup` and
`openstack.demoProject` are removed. Callers must now pass `openstack.project`, and `mfa.username` + `mfa.adminGroup`
unless they set `mfa.enabled=false`. The user is no longer created with a generated email address; set `mfa.email` if
the realm requires one.

**Breaking values change (tenant identity)**: `demoUser` is renamed `tenantUser.username`, `demoUserAvatarURL` is renamed
`tenantUser.avatarURL`, and `demoUserPassword` (a plaintext password in values) is removed. To use a password you
manage, create a Secret in `namespace` and set `tenantUser.passwordSecretRef: {name, key}`; the User's `passwordRef`
points at it at runtime and the chart never reads it. With no reference the chart still generates a random password,
lookup-preserved in Secret `<username>-password` (the name is unchanged, so live Secrets carry over). The schema
refuses the three removed keys, so a stale values file fails the render instead of being ignored.

## Platform defaults on an object (`platformDefaults`, off by default)

A `MutatingAdmissionPolicy` (admissionregistration.k8s.io/v1, Kubernetes 1.36) that sets platform-owned values on every
object of a configured group, resources and versions at CREATE and UPDATE, whatever the client sent (see `values.yaml`,
`templates/98-platform-defaults-policy.yaml`, and the kind cases in `hack/mapol/`). The policy uses `failurePolicy: Fail`:
if it cannot be evaluated (a CEL error, a missing parameter ConfigMap, a CRD that no longer has the shape the paths expect),
creating or updating the target objects is refused with the API server's error, rather than stored without the values.

**GitOps drift.** The values are written by the API server after the client's request, so the live object differs from the
manifest in Git. A tool that compares Git with the cluster (Argo CD, Flux) shows those fields as drift, and may try to
remove them, which the policy then sets again. Either keep the same values in Git, or have the tool ignore the paths the
policy sets (Argo CD `ignoreDifferences` with `jsonPointers`, Flux `ignore` rules for the same paths, or server-side apply
with the policy's fields left unmanaged).

## Publish (CI only — never `helm push` locally)
Merge to `main`, then push a semver tag from `main`:

```
git tag 0.1.1 && git push origin 0.1.1
```

`.github/workflows/release-oci.yaml` calls the org-wide `release-oci` workflow, which packages
every chart under `helm/` and publishes each to
`oci://ghcr.io/krateo-blueprints/charts/<chart-name>:<tag>` (`child-sso-federation` and
`child-sso-identity`). Each `Chart.yaml` keeps the `CHART_VERSION` placeholder in `version` and
`appVersion`; the tag is the published version. Both charts are published on every tag; a version
already published with identical contents is skipped, and one whose contents differ is refused.
The charts are not sent to the Marketplace index. A freshly created ghcr package defaults to
**private**: flip it to public once (release-oci checks that it can be pulled anonymously).
To rehearse without publishing, dispatch the workflow with a `chart_version` (`dry_run` defaults to true).

## Consumed by
`krateo-selfservice-blueprint` (`oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo`) references this chart
in its Vcluster CR init-helm list when `childKrateo.ssoFederation.enabled`.

## Known issue: GKE resizes the control plane during a first install
GKE can resize a new cluster's control plane unrequested, about 30 minutes after it is created. If that
happens mid-install, a component's composition controller can lose its lease and report
`HooksMayNotHaveRun`, and its release stays wedged. The recovery documented by openstack-as-a-service
0.3.74 is to set `rerunHooks.<component>: "<timestamp>"` on the child's `Openstack` spec, which runs that
component's hooks again. core-provider **2.13.128** and later recover an interrupted fresh install by
themselves (krateo-platformops/core-provider#629): the half-installed release is uninstalled without hooks
and installed again, at most 3 times, then it falls back to the human gate. The annotation
`krateo.io/interrupted-install-recovery` turns this off for a chart whose install hooks can't safely
repeat. A child on an older core-provider still needs the manual recovery above.

That recovery has run on openstack 0.3.74 on GKE (krateo-openstack-blueprint README, commit 35291668):
two components whose controller was killed during their first install were each reinstalled once, with
all hooks, to Ready; a component killed during an upgrade was not reinstalled, by design. A reinstall
replaces the first install's volume claims, so anything already written to them is lost. What makes GKE
resize a control plane isn't established. Children are profile identity with OIDC federation, which no
openstack run has covered.

Keep the manual recovery at hand on any version.

## Known follow-ups
- Declarative MFA: replace the imperative `55-job-mfa-bootstrap` + `files/mfa/build-*.py` with
  `keycloak.ogen.krateo.io` CRs once the KOG RestDefinition gaps close
  (krateo-blueprints/keycloak-provider-kog#6).
- RBAC-gap fixes for two wait-loops (deployments/secrets read) — see repo issues.
