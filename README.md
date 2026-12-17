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
| `mfa.adminGroup` or `mfa.adminGroups` | `mfa.enabled` | Keycloak group(s) allowed to delete Compositions after step-up. `mfa.adminGroups` is a list (one RoleBinding subject per entry; list the bare and the full-path form, `[admins, /admins]`, while a platform moves between them) and takes precedence; `mfa.adminGroup` is its single-value alias |

Optional: `groupsFullPath` (boolean, default `false`): true makes the groups claim carry full group paths, e.g. `/admins`; must match the parent realm's `groupsFullPath`. When true, `mfa.adminGroup` must use the same form as the claim. `mfa.email`, `mfa.firstName`, `mfa.lastName` (names default to the username; email is omitted when empty).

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

## Tenant OpenStack credentials

Off by default (`openstack.tenantServiceUser.enabled: false`; a default render is unchanged). Every KOG auth bridge
this chart installs in the child (keystone) uses an **admin** `clouds.yaml`, so a tenant network or volume created
through one would land in the admin project. With the flag on, tenant objects authenticate as a per-child **project
service user** instead.

What the chart renders when enabled:

- `72-job-tenant-service-user.yaml`: a Job that, with the Keystone admin credential already used by the federation
  Job, creates the user `openstack.tenantServiceUser.name` (default `<openstack.project>-svc`) in `openstack.domain`,
  assigns it **only** `member` on the tenant project, and writes the project-scoped Secret
  `openstack.tenantServiceUser.cloudsSecret` (default `tenant-openstack-clouds`, key `clouds.yaml`, cloud
  `openstack.tenantServiceUser.cloudName`, default `tenant`). It verifies the credential gets a token scoped to the project whose
  roles are exactly `[member]`.
- `73-job-tenant-kogs.yaml` plus two CompositionDefinitions (`00`): tenant instances of neutron-kog 0.2.1
  (`OpenstackNeutronOperatorKog`) and cinder-kog 0.1.0 (`OpenstackCinderProviderKog`), whose `authBridge.cloudsSecret`
  is that Secret. A KOG has one auth bridge per install and a Configuration cannot pick another, so these are installs
  of their own. **Every** `restdefinitions.*.resourceGroup` is moved to `tenant.network.openstack.krateo.io` (neutron) and
  `tenant.blockstorage.openstack.krateo.io` (cinder), so their CRDs never collide with a platform instance of the same KOG
  that keeps the default group and an admin Secret (for the umbrella's `external.networks`).
- The per-kind Configurations the tenant blueprints reference, in `krateo-system`, in those groups:
  `NeutronNetworkConfiguration`, `NeutronSubnetConfiguration`, `NeutronRouterConfiguration`,
  `NeutronRouterInterfaceConfiguration` all named `neutron-config`, and `VolumeConfiguration` named `cinder-config`
  (`openstack.tenantServiceUser.configurationNames`). Each holds a placeholder bearer token; the bridge injects the real one.

The password is generated by the Job from `/dev/urandom` on its first run into Secret `<name>-password` (key `password`),
never overwritten, never printed, and never in a rendered manifest.

### What the service user can and cannot do

It can create and delete the project's networks, subnets, routers (with a gateway on an existing external network),
router interfaces and volumes. It cannot create external or shared networks, set `provider:*` attributes, or use networks
the project cannot see. The Job **refuses to continue** (and logs which assignment) if the user has any role assignment
other than `member` on the tenant project, in any scope, or belongs to any group.

### Rotation

Rotation is a follow-up: nothing rotates the password on a schedule. A password you change in `<name>-password` is applied
on the next run of the Job in this order: (1) Keystone password set with the admin token, (2) the clouds Secret rewritten,
(3) the new credential is verified, (4) the tenant auth bridges are restarted. Tokens a bridge already holds stay valid until they expire, so
the interval between steps 1 and 2 is not an outage.

### Attribution and teardown

OpenStack shows a tenant's networks and volumes as created by the service user (`<project>-svc`), in the tenant project,
not by the person who requested them. The user lives in the child's own Keystone: it goes away when the child is removed.
Deleting only the project leaves the user in Keystone (Keystone does not delete users with a project) with no assignment.

### Limits

Tenant children have no external network today. The network blueprint's router needs one, which only an admin-scoped
platform neutron-kog (the umbrella's `external.networks`) can create, so `router.enabled` is not usable on a tenant
child until that is provided. A tenant child must not install a second KOG instance in the default groups, and the
CompositionDefinitions `openstack-neutron-operator-kog` and `openstack-cinder-provider-kog` are shared by name with a
platform install of those KOGs, if there is one.
