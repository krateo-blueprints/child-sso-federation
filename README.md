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

A `MutatingAdmissionPolicy` (admissionregistration.k8s.io/v1) that sets platform-owned values on every object of a configured
group, resources and versions at CREATE and UPDATE, whatever the client sent (see `values.yaml`,
`templates/98-platform-defaults-policy.yaml`, and the kind cases in `hack/mapol/`). It uses `patchType: JSONPatch`: it creates
missing parents and replaces only the leaves it is given, below fields the CRD types and below fields that keep unknown
fields. `ApplyConfiguration` cannot write below an untyped field (the API server rejects the policy at creation).

- **No parameters.** The values are written into the policy at render time; there is no ConfigMap and no `paramKind`, so a
  parameter cannot be lost. Changing a value is a chart upgrade; it takes effect on the next write of each object, once the
  API server has the new policy (seconds), and an object keeps its old values until it is written again.
- **A missing value.** An entry with no value stops the render naming its path (add `emptyMessage` to say where the value
  comes from), unless it has `ifEmpty: skip`, which leaves the field out. A platform with no base domain therefore leaves out
  only `console.url`.
- **`failurePolicy: Fail`.** If the policy cannot be evaluated for an object (for example a path that expects an object finds
  a scalar), creating or updating that object is refused with the API server's error instead of being stored without the
  values. The policy matches only the configured group and resources, so objects of other kinds are never affected.
- **Schemas.** The policy cannot know whether the served schema has a field: it writes it, and a schema without it prunes it
  silently, the rest of the object being stored. Point `target` only at versions whose schema has the fields you set.
- **Kubernetes versions.** It needs the API server to serve `admissionregistration.k8s.io/v1` MutatingAdmissionPolicy
  (Kubernetes 1.36). A cluster that does not serve it fails the render with a message; the policy is never skipped silently.
  The child runs v1.36.0; the kind tests ran on v1.36.1 (there is no v1.36.0 kind image), so v1.36.0 itself is not tested.
  `helm template` offline needs `--api-versions admissionregistration.k8s.io/v1/MutatingAdmissionPolicy`.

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
