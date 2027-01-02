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

## Requirements

The target platform must serve the kinds below before this chart is installed. Where a missing kind fails depends on who applies it.

| Kind | apiVersion | Comes from | Applied by | When it is used | If absent |
|---|---|---|---|---|---|
| `Markdown` | `widgets.templates.krateo.io/v1beta1` | portal feature (frontend) | Helm (`templates/90-widget.yaml`) | `widget.enabled` (default true) | the Helm install fails on an unknown kind |
| `User` | `basic.authn.krateo.io/v1alpha1` | portal feature (authn) | Helm (`templates/07-basic-user.yaml`) | `tenantUser.username` is set | the Helm install fails on an unknown kind |
| `OIDCConfig` | `oidc.authn.krateo.io/v1alpha1` | portal feature (authn) | the authn job (`templates/60-job-authn-oidcconfig.yaml`), at runtime | always | the job waits up to `waitTimeoutSeconds`, then exits non-zero with `CRD oidcconfigs.oidc.authn.krateo.io not present: enable the portal feature on this platform` |
| `CompositionDefinition` | `core.krateo.io/v1alpha1` | core-provider | Helm (`templates/00-compositiondefinitions.yaml`) | always | the Helm install fails on an unknown kind |
| Keycloak and OpenStack KOG kinds (`keycloaks`, `keycloakclients.keycloak.ogen.krateo.io`, `openstacks.composition.krateo.io`, the `identity.openstack.krateo.io` kinds, ...) | generated at runtime | core-provider and the oasgen provider, from the CompositionDefinitions above | the bootstrap jobs | always | the job waits, then exits non-zero naming the missing CRD |

Enable the portal feature on the platform (the Krateo installer's `features.portal`) before installing this chart. To check:

```sh
kubectl api-resources --api-group=widgets.templates.krateo.io
kubectl api-resources --api-group=basic.authn.krateo.io
kubectl api-resources --api-group=oidc.authn.krateo.io
kubectl api-resources --api-group=core.krateo.io
```

Each command must list its kinds (`Markdown`, `User`, `OIDCConfig`, `CompositionDefinition`).

## Required values (no defaults)
Run-specific values are inputs, never baked defaults. The render fails with a message naming the key when one is missing:

| key | required when | meaning |
|---|---|---|
| `baseHost` | always | the child external base host |
| `openstack.project` | always | Keystone project federated users are provisioned into |
| `openstack.compositionVersion` | `openstack.instantiate` (default true) | the OpenStack blueprint version, `X.Y.Z`: the chart version of the Openstack CompositionDefinition registered on the platform. Release versions only: a pre-release (`0.3.77-rc.1`) or a `v` prefix fails the render. The one OpenStack version of this chart; see below |
| `openstack.underlayMTU` | `openstack.instantiate` (default true) | the tunnel NIC MTU of the nodes the OpenStack runs on, an integer from 1280 to 9216. It depends on the host network, so there is no default |
| `storageClass` | always (default empty) | the StorageClass that the volumes of NEW objects take: the Openstack CR's MariaDB claim and, in `identityProvider.mode: own`, its glance-images claim (`componentValues.mariadb.volume.class_name`, `componentValues.glance.volume.class_name`), and the database of the Keycloak this chart creates. Empty: the cluster's default class, as before. The Openstack CR is created once and never re-patched, and a Keycloak CR that exists keeps the class it has (a volume's class cannot change in place), so setting or changing this on a running platform changes nothing there (the instantiate Job gets a new name because its content changed, runs once more, finds the CR and does nothing). Not covered: any other volume of the OpenStack release (RabbitMQ with a profile that selects it, Cinder, Swift) and anything outside this release. A name the cluster does not have leaves the claim Pending: the chart cannot look it up |
| `keycloakDatabase.imageName` | always, except `identityProvider.mode: external` (no default; a release of this chart needs it: pin the chart together with this value) | the PostgreSQL image of the Keycloak database (CloudNativePG `spec.imageName`), pinned with a digest: `name:tag@sha256:<64 hex>`. The platform sets it, for example `ghcr.io/cloudnative-pg/postgresql:17.12-system-bookworm@sha256:<digest>`. For an existing database set the image it runs, or a newer patch of the same major version: the preflight Job compares the value with the existing database's image before it applies the Keycloak object, and stops (nothing is changed) when the value is an older patch, another major version, another OS variant (bookworm, trixie) when both tags name one, or a tag that carries no version. |
| `openstack.controlPlaneNodeLabel` | `openstack.instantiate` (default true) | `{key, value}`, the label that selects the nodes the OpenStack control plane runs on. Default `kubernetes.io/os: linux`; see "Which nodes the OpenStack control plane runs on" |
| `openstack.osInterface` | any OpenStack operator instance is rendered: `preflight.enabled` (default true, the keystone operator), `openstack.platformNeutron.enabled`, `openstack.tenantServiceUser.enabled` | the catalog interface the operator auth bridges use (`public`, `internal` or `admin`). `internal` is right only where the OpenStack internal endpoints are reachable from the child. One value for every instance this chart installs |
| `mfa.username` | `mfa.enabled` (default true) | Keycloak user enrolled with password + TOTP |
| `mfa.adminGroup` or `mfa.adminGroups` | `mfa.enabled` | Keycloak group(s) allowed to delete Compositions after step-up. `mfa.adminGroups` is a list (one RoleBinding subject per entry; list the bare and the full-path form, `[admins, /admins]`, while a platform moves between them) and takes precedence; `mfa.adminGroup` is its single-value alias |

**Before you upgrade.** Versions before this change defaulted `openstack.underlayMTU` to `1460` and left `authBridge.osInterface` to the operator charts' own default, `internal`. Both are now required, so a render without them fails. Set `openstack.osInterface: internal` and `openstack.underlayMTU: 1460` first to keep today's behaviour; the platform that installs this chart must pass both before it pins this version. The operator charts this chart installs declare `authBridge.osInterface` and use it as `OS_INTERFACE` from keystone-kog 0.4.4, neutron-kog 0.3.0 and cinder-kog 0.1.0, the pins here; lower the pins below those and the key is dropped.

**Operator charts: keystone 0.5.0, neutron 0.4.1** (neutron 0.6.3 and cinder 0.2.1 since the tag kinds; see the tenant KOG section). The keystone operator (`charts.keystoneKog`) moves from 0.4.4 to 0.5.0 and the neutron operator (`charts.neutronKog`) from 0.3.0 to 0.4.1 (the 0.4.0 tag exists but its chart was never published); the `compositionApiVersions` follow (`v0-5-0`, `v0-4-1`). Both now require `authBridge.osInterface` and have no default for it. This chart already passes `openstack.osInterface` to every operator instance it renders (keystone in the preflight, neutron platform and tenant instances, cinder), in own and in external mode, and has refused a render without it since the version that made it required. So an upgrade from 0.2.0 needs no new value: rendering 0.2.0's own `ci/render-values.yaml` with this chart differs from 0.2.0's render only in the generated secrets, the keystone operator pin and apiVersion (`0.4.4` -> `0.5.0`, `v0-4-4` -> `v0-5-0`), and the image digests added since. An Openstack operator Composition created by an older version of this chart carries `osInterface` already (it was rendered into it); a Composition created before 0.2.0 has the operator's old default `internal` written by the 0.2.0 upgrade step above. Nothing is left empty in any of the renders checked (own and external mode, with and without the platform and tenant neutron instances). Not tested: a live upgrade of an existing Composition from the 0.4.4 to the 0.5.0 chart. The keystone 0.5.0 feature "application credential secret from a Secret (`secret_ref`)" is not used by this chart: it enables no application-credential RestDefinition.

**One OpenStack version (`openstack.compositionVersion`).** The `Openstack` object the instantiate job applies has the apiVersion `composition.krateo.io/vX-Y-Z`, derived from `openstack.compositionVersion` (`0.3.77` gives `v0-3-77`; core-provider serves a chart version `X.Y.Z` under that version). Set it to the chart version of the `Openstack` CompositionDefinition the platform registers, so the object can only address a version the platform serves. There is no default and no second place for the version: with `openstack.instantiate=true` the render fails naming the key when it is missing, and fails when it is below the floor of what is rendered:

| floor | needed by | source (krateo-blueprints/krateo-openstack-blueprint) |
|---|---|---|
| 0.3.77 | the `Openstack` object, which always sets `scheduling.controlPlaneNodeLabel` | `scheduling.controlPlaneNodeLabel` first appears in the umbrella chart's `values.schema.json` at tag 0.3.77; below it the field is ignored and the control plane waits for `openstack-control-plane=enabled` |
| 0.3.74 | the `Openstack` object, which always sets `network.underlayMTU` | `network.underlayMTU` first appears in the umbrella chart's `values.schema.json` at tag 0.3.74 (commit 5c561151); below it the field is ignored |
| 0.3.50 | `keystone.backchannelLogout.enabled`, which sets `componentValues.horizon.conf.horizon.backchannel_logout` | the Horizon receiver is in tag 0.3.48 (commit 7be3842c), and the receiver revoking the browser's WebSSO token in 0.3.50 (commit ba8ffe32); the six keys this chart sets are in the horizon schema from 0.3.48 |

The highest floor of what is enabled applies, so today the back-channel floor sits below the base floor. CI validates the rendered object against the umbrella and horizon schemas of the reference version in `helm/child-sso-federation/ci/render-values.yaml`.

**Breaking values change (OpenStack version)**: `compositionApiVersions.openstack` (default `composition.krateo.io/v0-3-76`) is removed and `openstack.compositionVersion` replaces it. Migration: set `openstack.compositionVersion` to the version of the platform's `Openstack` CompositionDefinition (e.g. `0.3.77` for the apiVersion `v0-3-77`) and delete any `compositionApiVersions.openstack` override; a values file that still sets it fails the render with that instruction. A child whose `Openstack` object already exists is untouched (the job never re-applies it), so for it the value only needs to be set so the release renders.

**Who owns the `Openstack` object.** The instantiate job creates the object with `kubectl create` (atomic, so another writer cannot slip in between a check and an apply) and labels it `krateo.io/created-by: child-sso-federation`. It never writes to an existing object. When an object named `openstack` already exists the job reads that label: present, the object is left untouched and the job succeeds (so a re-run never re-patches Keystone's fernet-bearing object); absent or another value, the job exits non-zero with `an Openstack CR 'openstack' exists ... that this chart did not create ... the federation settings were NOT applied`, because the federation componentValues are baked in only at creation. Either delete that object so the job can create it, or, if an **older version of this job** created it (before the label existed), set `openstack.adoptExisting: true` (default `false`): the job then adds the label and changes nothing else, and the object's spec is not touched. `adoptExisting` is the operator's assertion that the object came from this chart; the chart cannot check it, and an object from anyone else adopted this way would never get the federation settings. A value that is set but whose label is another creator's is never adopted. The Role of the job gets the `patch` verb only while `adoptExisting` is true.

**Migration (ownership label).** A child whose `Openstack` object was created by an earlier release of this chart has no label: upgrading without `openstack.adoptExisting: true` makes the new job fail (the object itself is not changed). Set it for that upgrade, and drop it afterwards.

**A private CA for the identity provider (`openstack.caBundleRef`, off by default).** When Keycloak is served with a certificate from a private CA, set `openstack.caBundleRef: {kind, name, key}`: a ConfigMap (default) or Secret in the namespace of the `Openstack` object that holds the CA certificate (PEM) under `key`. The chart passes the reference by name and never reads or copies the bundle. The job puts it at the two places the openstack blueprint reads it (both from openstack 0.3.48, below this chart's 0.3.74 floor, so no further version check): `componentValues.keystone.oidc.caBundleRef` (Keystone's `mod_auth_openidc` `OIDCCABundlePath`), and, only while `keystone.backchannelLogout.enabled` is true, `componentValues.horizon.conf.horizon.backchannel_logout.ca_bundle_ref` (the receiver's JWKS and forward requests). Both charts declare the same three sub-keys (`kind` is `ConfigMap` or `Secret`), mapped one by one; CI validates the keys against both published schemas. `name` and `key` are both required when it is set. Unset, the Openstack object carries neither key and the system trust store applies. Like the rest of the object it is applied once at creation.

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

## Which nodes the OpenStack control plane runs on (`openstack.controlPlaneNodeLabel`)

The OpenStack umbrella chart selects its control-plane pods by a node label and refuses to render when no node carries it. Its own default is `openstack-control-plane=enabled`, which is on no node of a platform that nobody labelled, and which a customer whose platform is a virtual cluster on machines it cannot label can never put there. This chart therefore always writes `spec.scheduling.controlPlaneNodeLabel` into the `Openstack` object (both modes, openstack 0.3.77 or later: the version floor is 0.3.77 for this reason), from `openstack.controlPlaneNodeLabel`:

```yaml
openstack:
  controlPlaneNodeLabel:
    key: kubernetes.io/os     # default
    value: linux              # default
```

The default is visible in `values.yaml`: `kubernetes.io/os=linux` is on every Linux node of every provider. To select other nodes, set both key and value to a label that exists on at least one node. The value is written quoted, so `yes`, `true` and numbers stay strings. Both halves must be non-empty and valid label parts; removing one of them (`value: null`) or giving an empty string is refused at render with a sentence naming the key. (Setting only `key` leaves the default `value` in place: Helm merges maps, so a lone half cannot be told from the pair.) **If you had labelled dedicated nodes** with the umbrella chart's own label, set it here explicitly, both halves: `key: openstack-control-plane`, `value: enabled`; otherwise the default `kubernetes.io/os=linux` applies and the pods may land on other Linux nodes. Setting only `key` to a label that exists on no node together with the default `value` is not silent: the umbrella chart refuses the render with "node labels missing" and names the label it wanted. The compute, openvswitch and network-node labels are not changed.

**Existing customers.** The instantiate job creates the object once and never changes an existing one, so upgrading this chart does not move a running control plane. For an `Openstack` object created before this value existed, the documented step is one merge patch, run by the platform operator when they want it:

```sh
kubectl -n <namespace> patch openstack openstack --type merge \
  -p '{"spec":{"scheduling":{"controlPlaneNodeLabel":{"key":"kubernetes.io/os","value":"linux"}}}}'
```

On an object whose render was refused for the missing label (no control plane exists yet) the patch moves nothing: the next reconcile renders and installs. On a running control plane the change makes the umbrella chart roll the pods, so it belongs in a maintenance window.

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

## core-provider belongs to the installer

This chart never changes the child's core-provider: not its image, not its pull policy, and it never restarts it. The
preflight Job only waits until the Deployment named in `preflight.deployments` exists and the Composition CRDs are served.
Up to 0.4.0 the Job replaced the image with a fixed older version (`preflight.coreProviderImage`); that value no longer
exists and is ignored if it is still set. CI renders both identity modes and fails if a script changes a Deployment.

## Who applies the Keycloak objects (`keycloak.source`)

With `identityProvider.mode: own`:

- `profile` (default): the preflight Job applies the Keycloak object and the Keycloak config KOG object, as before.
- `installer`: the platform installer's `keycloak` feature applies both; the preflight Job writes neither. It still compares the database image with the running database.
- Either way the release renders the ConfigMap `child-sso-federation-keycloak-source` (`source`, `chartVersion`). It exists only once Helm has applied the release. It does not say that no Job of the release is still running; whoever depends on it checks that separately.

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

## Sign in through the platform's own issuer (`identityProvider.mode: external`)

By default (`identityProvider.mode: own`) this chart installs a Keycloak in the child and OpenStack signs in there. With
`mode: external` the child trusts the platform's OIDC issuer directly: there is no Keycloak, no Keycloak database, no
operator for either, no basic-auth bridge and no step-up bootstrap in the child, so one sign-in and one sign-out serve the
portal and OpenStack. `mfa.*` is not used, and a `tenantUser.username` is refused rather than ignored.

```yaml
identityProvider:
  mode: external
  external:
    issuer: https://sso.example.com/realms/main   # exactly as the tokens carry it; https, no trailing slash
    clientId: child-acme.one-os                    # this child's PUBLIC client at that issuer
    group: /child:acme.one:member                  # the groups claim value that admits a user, as the token carries it
    readerGroup: /child:acme.one:reader            # optional: the groups claim value whose members get `reader`; see "Roles"
    sessionSeconds: 3600                           # 60..3600, default 3600
    moduleSessionSeconds: 60                       # 15..300, default 60: see "Signing out everywhere"
```

What the issuer must provide: a public client (authorization code with PKCE S256, no secret) whose redirect URI is
`https://<keystone host>/v3/auth/OS-FEDERATION/identity_providers/platform/protocols/openid/redirect_uri`, with back-channel
logout at `https://<horizon host>/auth/backchannel-logout/`, and a groups claim. The signing keys are read from
`identityProvider.external.jwksUri` when it is set (https, no query), else `<issuer>/protocol/openid-connect/certs`, which fits Keycloak only: set `jwksUri` for another OIDC issuer (Keystone itself uses discovery). The issuer and `jwksUri` may hold only letters, digits and `. _ ~ : @ % + - /`, because they are written into YAML and an Apache directive.

What this chart does with it:

- **Account.** The Keystone account is created at the first sign-in (its id is the OIDC `sub`) and is visible in Keystone's
  audit. A user whose groups claim does not hold `group` is refused before any account exists.
- **Access.** A member gets the `member` role in `openstack.project` (see "Roles" for the whole map). Losing the group ends access when the Keystone token
  expires, and the user can still fetch one more token in the same browser until the Apache module's own session ends
  (`moduleSessionSeconds`, 60 by default): so access ends at most `sessionSeconds` + `moduleSessionSeconds` after the group is
  removed. It ends at once when the user's session at the issuer ends and the issuer's back-channel logout reaches us: it deletes
  the Horizon session, revokes its tokens and ends the Apache module's session. The enforcer of the group check is the Keystone
  mapping, at every sign-in. A normal user notices none of this: the issuer signs them in again silently while their session
  there exists, and an open Horizon session keeps working past `moduleSessionSeconds` because it uses its Keystone token, not
  the module's session (both proven).
- **No way in that outlives the group.** The Keystone policy denies creating application credentials, trusts, EC2 credentials
  and credentials, and changing a credential that exists (`"!"`): each could otherwise outlive the group. `sessionSeconds` is capped at 3600
  because Horizon ends its own session after 3600 s of idle time, so a longer token would not be honoured by the session.
- **Signing out everywhere.** Keycloak's admin call "log out all sessions of a user" (`POST /admin/realms/{realm}/users/{id}/logout`)
  sends one back-channel logout token per client, not one per session. Measured with Keycloak 26: a user with three sessions at the
  OpenStack client, one logout call, one token delivered (Keycloak logged one back-channel request to the client). The source of
  Keycloak 26.6.3 explains it: `UserResource.logout()` loops over the user's sessions inside ONE request,
  `AuthenticationManager.createOrJoinLogoutSession` returns the request's existing logout session for every session after the
  first (`session.getContext().getAuthenticationSession()`), and `backchannelLogoutClientSession` skips a client that this shared
  logout session already marks as logged out. It is not documented behaviour (we found no mention of it in Keycloak's documentation)
  and we have not reported it. The client has one back-channel URL, Horizon's; Horizon's receiver ends the module's session for
  every token it gets (it forwards the token to Keystone, whose module deletes the session of that token's `sid`: seen in the
  module's log), so the sessions that got a token end within seconds (the proof's check, made a few seconds after the call, saw a token page in both browsers in some runs and in one in others: the receiver's forward takes a few seconds). The others are never told. Effect: every Horizon session and every
  Keystone token of the user ended within seconds (Horizon matches sessions by user, not by session), but the Apache module's own
  session of a browser whose session got no token stayed and could fetch a new Keystone token without a sign-in, because the module
  keeps the groups from the sign-in and does not ask the issuer again. A second client for Keystone would not help (the issuer
  sends one token per client per call). The chart therefore bounds the module's session: `OIDCSessionMaxDuration` =
  `moduleSessionSeconds` (default 60, 15 to 300). After that the browser is sent to the issuer again, which signs a user in
  silently while their session there exists and issues a token that no longer holds a removed group, which the mapping refuses
  (proof: cases e2, h). So the longest a user stays in after an administrator ends all their sessions is `moduleSessionSeconds`
  plus the life of one Keystone token fetched in that window (enforcer: the module's session bound, set by this chart). An
  operator who needs every session ended at once deletes the user's sessions one by one (`DELETE /admin/realms/{realm}/sessions/{id}`
  for each entry of `GET .../users/{id}/sessions`): each deletion sends its own token; the proof shows both browsers back at the
  sign-in page at once. A sign-out of ONE session (the user's own, or one deletion) always sends its token.
- **One Keystone pod.** The Apache module keeps its sessions in the memory of its pod, so a back-channel logout reaches only the
  pod that received it. The Openstack object this chart renders therefore sets `pod.replicas.api: 1` for Keystone (the chart's own
  default is two). Not proven with a shared session cache (memcache) and two pods; do not raise it.
- **Application credentials.** Nothing in this chart or in the OpenStack blueprint creates application credentials: the Keystone
  operator instance enables no application-credential kind, and the tenant service user is a password user. A later feature that
  creates them needs its own policy rule in external mode, because the policy above refuses it for everybody.
- **Only Keystone and Horizon** are enabled (with their database and cache): no Glance, Nova, Neutron or RabbitMQ.
- **No secret.** There is no client secret. The one secret, the passphrase the Apache module encrypts its session with, is the
  generated `keystone-oidc-crypto` Secret.
- `group` must not contain a comma or a semicolon (Keystone splits the claim on a semicolon); that is refused at render.

The first sign-in of a user of another tenant is refused by the mapping. A separate CI proof (`hack/ci/main-keycloak-proof`: a real Keycloak, Keystone and Horizon on a runner) runs the cases: login with PKCE and no secret,
back-channel logout to a public client, outsiders refused with no account, code replay across clients, group loss, credentials that
outlive the group, forged and foreign logout tokens, two browsers with an admin logout of all sessions and of the sessions one by one.
It runs twice: Keystone and Horizon from a hand-written configuration, and from the configuration the Keystone and Horizon charts
render for this chart's Openstack object (`render-from-chart.py`). The second run also proves the role map (case `roles`): a member moved to the
reader group holds `reader` only at the next sign-in, a user removed from both is refused, a user who stays keeps their role, and with the mapping
without `schema_version` (the planted control) the old role stays.

### Open the console (the button)

The Openstack object carries `console.url` and `console.label` (`Open the OpenStack console`); the OpenStack blueprint (0.3.77 and later)
publishes them as `status.url` and `status.urlLabel`, and the portal's composition page shows an "Open" button with that label once the
instance is up (the page must be 1.8.312 or later; it shows the button only for an `https://` address). The address is Keystone's own
sign-in entry for the platform's issuer (`.../identity_providers/platform/protocols/openid/websso?origin=<Horizon>/auth/websso/`): a user
who already has a session at the issuer passes without a question, one without goes through the issuer's sign-in page first, and both land
in Horizon, signed in. **Assumption: the user has exactly one project** (the customer's `openstack.project`); with several, Horizon
would pick one itself. The proof opens exactly the address the chart renders, with and without a session at the issuer.
This is the button on the customer's own composition; a list of consoles on the parent is not built.

**The link names the project (`openstack.console.websso.enabled`, off by default).** Horizon opens the project switch address
`https://<horizon>/auth/switch/<projectId>/`; without a Horizon session it sends the browser to Keystone's WebSSO and back to that address. With the
setting on, the Openstack object gets four Horizon settings beside `WEBSSO_USE_HTTP_REFERER`: `WEBSSO_DEFAULT_REDIRECT`,
`WEBSSO_DEFAULT_REDIRECT_PROTOCOL` (`openid`), `WEBSSO_DEFAULT_REDIRECT_REGION` (Keystone's public `/v3`) and `WEBSSO_DEFAULT_REDIRECT_LOGOUT` (the
portal). The horizon chart writes `raw` values as Python text up to openstack 0.3.79 and as JSON from 0.3.80; the chart picks the form from
`openstack.compositionVersion`. Keystone needs nothing new: the protocol's own WebSSO path has the same Apache block as the identity provider's path,
and the issuer is already the identity provider's `remote_id`.

A RESTAction (`openstack-console-link`, `templates/75-restaction-console-link.yaml`) reads the project's id from `IdentityProject federation-project`
(`.status.project.id`) under the value `consoleProject`. Nothing writes the address into the Openstack object: the Openstack CompositionDefinition of the
customer platform has to name the RESTAction in `spec.apiRef` and build `status.url` from `.api.consoleProject` in its `statusDataTemplate`
(`https://<horizon>/auth/switch/<projectId>/`, the address it has otherwise while the value is empty). It is then worked out again on every reconcile, so
a project that is created again with another id is followed, and a failed read shows as `ApiResolved=False` on the Openstack object.
The link needs no particular OpenStack release beyond 0.3.77.

**An existing object** gets the four settings only with `openstack.console.websso.reconcile: true`, a switch of its own. Switch the link off by setting
`enabled` to `false` with `reconcile: true` (do not remove the key): the four settings are removed while they still hold what this chart wrote, and
`console.url` is put back to the address this chart writes, but only while it still starts with `https://<horizon>/auth/switch/`.

**Before you upgrade:** with the setting on, a browser without a Horizon session is sent to Keystone's WebSSO instead of Horizon's own sign-in form.
An open Horizon session survives the restart (Horizon keeps its sessions in its database). It ends with its Keystone token, at most `sessionSeconds` after the sign-in, or when the person's session at the identity provider is ended (back-channel logout, with one Keystone pod).

### Roles

**Maturity: alpha.** This version (role map with `schema_version 3.0`, reader group, own-mode groups, console button) has not yet run once (create, use, delete) on the real platform, so it is `alpha` (it was `beta`); it becomes `beta` with the record of that run.

The platform's groups are mapped to OpenStack roles in `openstack.project`, and nothing else is: nobody gets `admin`
(or any domain or system role) through sign-in.

| groups claim holds | Keystone role in the project | note |
|---|---|---|
| `identityProvider.external.group` (the member group) | `member` | `member` implies `reader` in Keystone's default role inference |
| `identityProvider.external.readerGroup`, and not the member group | `reader` | optional; empty means no reader role |
| both | `member` only | the stronger role counts: the reader rule excludes members |
| neither | no sign-in | refused before any account exists, as before |

"`member` only" is about the **assignment** Keystone records for the user. A member's token lists `member` **and** `reader`, because in Keystone's
default role inference `member` implies `reader`: that is the implied role, not a leftover that was not withdrawn.

The mapping is declared with `schema_version: "3.0"`, one rule per role. Below 3.0, Keystone's sign-in only adds the roles
a mapping gives and never removes one, so a user moved from the member group to the reader group would keep `member`
for ever. With 3.0 the roles the mapping no longer gives are withdrawn at the next sign-in.

**When a change takes effect, and when it does not.** The roles are recomputed **only at sign-in**. A user who is already
signed in keeps the roles of the token they hold until it ends: at most `sessionSeconds` (3600, the cap) plus
`moduleSessionSeconds` (60, the default; at most 300) after the group changed, unless they sign out first. A role that is
withdrawn is withdrawn from the user's next token, not from the one in use. A user who has left every group is refused at
the next sign-in; the grants recorded for them stay in Keystone until the user is removed, but there is no way to use them
(the account has no password, and credentials that outlive a sign-in are denied by the policy).

An upgrade from a chart without the reader group and 3.0 changes no one's access: members stay members at their next sign-in.

**Before you upgrade, own Keycloak mode (`identityProvider.mode: own`): from this version on ONLY members of the named group are let in to
OpenStack.** Until now every account of the child's realm got `member`. If nobody is in the named group when the new version rolls out, every
user is refused at the next sign-in. So, before the upgrade: (1) name the group in `keystone.groups.member` (required when `mfa.enabled` is
false, the render stops otherwise; with mfa on and no value it is the first `mfa.adminGroup`, the group the step-up user is in), (2) put every
account that must keep access into that group in the child's Keycloak, (3) optionally name `keystone.groups.reader` for read-only access.
Accounts already signed in keep their token until it ends (see above). The mapping now has `schema_version: "3.0"`; the keystone operator that
applies it must accept that field (0.5.0 does) and update a mapping with `PATCH` (it does).

How own mode maps groups:

| groups claim holds | Keystone role in the project |
|---|---|
| `keystone.groups.member` | `member` |
| `keystone.groups.reader`, and not the member group | `reader` (optional; empty means no reader role) |
| both | `member` only |
| neither, or no groups claim | no sign-in |

Names are top-level group names (`x` and `/x` are the same group; the claim carries the path when `groupsFullPath` is true); any name Keycloak
allows works except one with `/`, comma, semicolon, quote, backslash or a control character. The realm job (`files/realm-keystone-groups.sh`)
creates a missing group, receives the names as JSON (never through the shell), and puts the groups claim on the `keystone` client (before, that client
carried none); an existing mapper `groups` on that client with another `full.path` is updated and the change is printed with both values.
The Keystone operator must accept `schema_version` in `IdentityMapping` (keystone operator 0.5.0 does).

**Where the proof differs from a real tenant** (each one is a place a green run does not cover):

| difference | why |
|---|---|
| Keystone's database is a MariaDB container; cache off; no message queue (`transport_url` removed) | no Galera, Memcached or RabbitMQ on a runner; sign-in does not use them |
| `application_credential` added to Keystone's auth methods, and an empty policy until the chart's is installed | the control case creates these credentials and signs in with an application credential, which the chart's own sign-in methods do not allow |
| Apache module debug logging on | to show which session the module deleted |
| Horizon: SQLite, in-memory cache, a fixed `SECRET_KEY`, Keystone's URL, no asset compression, extra logging | no database, Memcached or built assets on a runner |
| the issuer is a Keycloak with a throwaway CA, reached at a name the containers resolve; the route Keycloak to Horizon is plain HTTP in a container network | no ingress, no cert-manager |
| the umbrella chart's Compositions are not instantiated: its Keystone and Horizon charts are rendered with the settings this chart puts into the Openstack object | the umbrella needs a cluster (lookups) to render |

**Not covered, to check on the first real OpenStack tenant:**

1. The umbrella chart's mapping from this chart's Openstack object to the Keystone and Horizon charts' values.
2. The real HTTPS route from the issuer to Horizon's back-channel URL (gateway, certificate, the issuer reaching it from the platform).
3. Sign-out started from the portal ends the Horizon session through the issuer.
4. A sign-in through the real ingress hosts (keystone and horizon of the tenant), including the redirect URI registered at the issuer.
5. The group check with the real group claim format of the platform's issuer.
6. A live upgrade of an existing install (the operator charts' version change in this release).

## Horizon and Keystone's address (`WEBSSO_USE_HTTP_REFERER`)

After sign-in the browser posts the token to Horizon (`/auth/websso/`), and Horizon checks it with Keystone. By default Horizon takes Keystone's
address for that check from the browser's `Referer` header, which is Keystone's **public** address: the Horizon pod would have to reach
`https://keystone.<domain>` from inside the cluster (DNS, gateway, certificate, network rule) or sign-in ends with "Invalid credentials", and a
page on another site could choose the address Horizon contacts. The Openstack object this chart renders therefore sets
`componentValues.horizon.conf.horizon.local_settings.config.raw.WEBSSO_USE_HTTP_REFERER: 0` (0, not false: the horizon chart writes the value into the
Python file as it is), in both identity provider modes, so Horizon always asks Keystone at the address it is configured with. The proof sends the
Referer a real browser sends, and shows three cases: with the setting, signed in with one project; the same Horizon with the setting on and Keystone's public
address unreachable from it, which must NOT be signed in (the control that shows the proof sees the difference); and with the setting a foreign Referer, signed
in, with the foreign address never contacted.

**Before you upgrade.** The Openstack object is created once and never re-patched (see "Who owns the `Openstack` object"), so an installation whose
object was created by an earlier release does not get this line by this upgrade: add it to that object's `componentValues.horizon...config.raw`, or
recreate the object.

## Audit records (`openstack.auditNotifications.enabled`, off by default)

When true, the Openstack object makes Keystone write its own CADF audit records to its log (in both identity provider modes): the notification
driver `log`, the format `cadf`, and a logger for `oslo.messaging.notification` (without the logger no record appears). The Openstack object is
created once and its spec is never replaced, so by default this applies to an object created from now on; for an object that already exists see
"Keeping an existing Openstack object in step" below.

What is in the records: a sign-in with its outcome (`identity.authenticate`), and role grants. About four records for a user's first sign-in. Keystone
identifies the user by its own user id only, never by name. The records also carry the address of the browser that signed in, which is personal data:
decide who may read Keystone's log and for how long it is kept before you switch this on. Nothing here ships, stores or rotates the log.

## Keeping an existing Openstack object in step (`openstack.reconcileOwnedFields`, off by default)

By default the instantiate Job creates the Openstack object once and never writes to it again. With `openstack.reconcileOwnedFields: true` it also
keeps **five fields of an object this chart created** in step with `openstack.auditNotifications.enabled`, and nothing else. They are the audit-record
fields of the section above (`files/owned-fields.json`: the `oslo_messaging_notification` logger and its entry in the logger list, the notification
driver, the format, the opt-out). The object is recognised by the label `krateo.io/created-by=child-sso-federation`; an object without it is never written to.

- **Audit on:** the Job applies an object holding only those paths, server-side, as the field manager `child-sso-federation-owned`. A value somebody set
  differently on those paths is set back; every other field of the object, also one somebody added next to ours, is not named and so not touched.
  `loggers.keys` is a list and is replaced whole: the declared list holds the two entries the Keystone chart has by default (`root`, `keystone`; CI
  reads them from the chart and fails if one is missing) plus ours.
- **Audit off:** each of the five paths that is present and still has the declared value is removed, key by key, by a patch that first tests the value.
  A path with another value is left alone and the Job says so. A parent map is removed only when the removal has emptied it. A server-side apply without
  the paths is not used for this: measured on the real CRD, it deletes a whole map this Job had created together with anything somebody put in it.
- **Repeating changes nothing.** The Job's log says, for every path, what it found and what it did, in words.
- **A change has a cost:** Keystone rolls one pod (about two minutes) and the customer's OpenStack control plane restarts once. The first run on an
  object that already holds the declared values only records who owns the fields and changes no setting.
- **Editing the Openstack object by hand is not a way to change these settings**: the Job sets them back while the switch is on.
- Both registries must be reachable from the child: ghcr.io, and Docker Hub for the Job image `alpine/k8s`.

CI proves this against the real Openstack CRD that the real core-provider generates (`hack/ci/owned-fields/`).

## The console asks for a second factor (`openstack.consoleRequiresAcr`, off by default)

Only with `identityProvider.mode: external` (the sign-in at the platform's own Keycloak, which issues the `acr` claim). Empty (default): the rendered
objects are the same as without the key. Set to a level name of the platform's step-up ladder (letters, digits, dot, underscore, dash), the Openstack
object carries these changes:

1. **Keystone** (`componentValues.keystone.conf.wsgi_keystone`): `Require claim acr:<level>` replaces `Require valid-user` in the two locations the
   browser signs in at, `.../identity_providers/<idp>/protocols/<protocol>/websso` and `.../websso/<protocol>`. The `redirect_uri` location stays on
   `valid-user`: Keycloak's answer arrives there before the person is known. The render fails if the file does not hold exactly two such locations
   and no other `websso` location.
2. **Horizon** (`componentValues.horizon.conf.horizon.local_settings.config.raw.AUTHENTICATION_PLUGINS`): only
   `openstack_auth.plugin.token.TokenPlugin`.
3. **The setting** `spec.console.requiresAcr`, the same value (openstack 0.3.83 or later; with an older release and a level the render stops).

The check applies to sign-ins through the console's own sign-in address. Tokens issued by other means, for example to service accounts, are not
covered by this setting.

The level must be in the realm's step-up ladder, the realm attribute `acr.loa.map`; this chart does not read the realm. To see it:
`kubectl -n <namespace> get keycloakrealms.keycloak.ogen.krateo.io <realm> -o jsonpath='{.spec.attributes.acr\.loa\.map}'` (JSON text; check also
Ready=True and status.observedGeneration equal to metadata.generation).

**An existing object** is changed only with `openstack.reconcileConsole: true`, a switch of its own (`reconcileOwnedFields` is separate and is not touched
by it). The Job then changes the two locations line by line in the text the object holds now, so emptying the value puts back exactly the text it had,
and it removes `AUTHENTICATION_PLUGINS` and `spec.console.requiresAcr` only while they still hold what this chart wrote. A level that cannot be
applied ends the Job with 1. With `reconcileConsole: true` the Job runs this step also with an empty level: on an object with nothing of ours it writes
nothing and the resourceVersion stays. The Job always addresses the object by the version of `openstack.compositionVersion`.

**Before you upgrade:** switching the level on or off restarts Keystone and Horizon once. An open Horizon session survives the restart (Horizon keeps its sessions in its database). It ends with its Keystone token, at most `sessionSeconds` after the sign-in, or when the person's session at the identity provider is ended (back-channel logout, with one Keystone pod). After raising the level, end the open sessions at the identity provider once.

CI: unit tests of the render and of the Job step (`tests/test_reconcile_console.py`), and the Openstack object with a level is validated against the
umbrella and the Horizon chart schemas.

## The sign-in proof behind the platform's own sign-in steps

`hack/ci/main-keycloak-proof` also runs with the realm's sign-in flows of the `krateo-keycloak-realm` chart (`stepUpLadder.realmFlow`): the proof's realm is created
from `fixtures/realm-flow-<chart version>.json`, which holds flows only (made by `reduce-realm-export.py` from a partial export; an allow-list drops everything
else, and `hack/check-realm-fixture.py` fails the pull request on anything but flows). `hack/check-realm-fixture-fresh.py` warns on a pull request, and fails the
weekly run, when the newest released chart defines other flows than the fixture's version.

Exactly one fixture may exist (the proof, the fixture check and the freshness check all fail on two), so they cannot pick different files. **What this proof covers today:** a person *without* a code app (password, then the callback). A member *with* a code app through Keystone is not covered until that case is added.

## What CI checks of the objects this chart writes

Every operator object (keycloak, keycloak-config-kog, keystone, neutron, cinder) and the Openstack object are checked, key by key, against the
`values.schema.json` of the chart pinned for them (the job `operator-objects-schema`, `hack/validate-operator-objects.py`): a key the schema does
not declare is an error, because the API server refuses such an object. **What this does not see:** the umbrella schema of the Openstack object
leaves `componentValues.horizon` and `componentValues.keystone` free-form, so the keys under them (the Apache blocks, `conf.keystone`, Horizon's
`local_settings`, the audit settings) are not checked against anything by this job. The script prints that list on every run.

## Account id (`identityProvider.mode: own`)

The account id comes from the subject: Keystone identifies a person by the OIDC `sub` of the child's Keycloak. Name and email are mapped beside it.

Roles come from the group mapping at every sign-in; one granted by hand is withdrawn at the next. Give access through the groups.

An installation made by an earlier version identifies accounts by the user name, and keeps doing so on every update: a change would give each person
a new account (see "Migration" below). The ConfigMap `csso-account-id` says which one an installation uses:

```
kubectl -n <namespace> get configmap csso-account-id -o jsonpath='{.data.accountId}: {.data.message}'
```

The preflight Job decides it, by the first of these that applies:

1. `keystone.backchannelLogout.enabled: true`: the subject.
2. The `IdentityMapping` `keycloak-mapping` exists: it keeps its form.
3. No Openstack object exists: a new installation, the subject.
4. The ConfigMap already says it.
5. Every Openstack object carries the annotation `child-sso-federation.krateo.io/account-id: subject`, written when this chart
   creates it and the ConfigMap says `subject`: the subject.
6. `keystone.accountId`.

Otherwise, or when the API server answers anything but a clear yes or no, the Job fails with a sentence that says what to do, and writes no federation
object. `keystone.accountId` (`subject` or `username`) is only for that case; it never changes an existing mapping.

**Before you go back to an earlier chart version** on an installation that uses the subject, set `keystone.backchannelLogout.enabled: true`. Earlier
versions write the subject only with that switch; without it each person would get a new account. Keycloak then also calls Horizon's logout address,
which an Openstack object created without the switch does not answer.

The Job that creates the Openstack object waits for the ConfigMap; if it cannot read it, it creates nothing and says so.

To end a person's access, take both steps in Keycloak: disable the person and end their sessions. Then disable the Keystone account. All three steps belong
together. With `keystone.backchannelLogout.enabled` Keycloak tells Horizon when a session ends, and Horizon closes it; without the
switch, and for tokens used through the API, access lasts until
the Apache module's session and the token have ended.

**New installations: set `keystone.backchannelLogout.enabled: true` from the start**, before the first install. Otherwise an open Horizon page stays usable
until its token ends. Existing installations should first read "Migration" under "Back-channel logout".
Enable the Keystone account again only when the person may have access again.

These settings of the Openstack object apply when it is created, so an existing one keeps what it has:

- a Keystone token lasts one hour (`conf.keystone.token.expiration: 3600`), and the Apache module's own session one minute (`OIDCSessionMaxDuration 60`):
  after that a browser goes back to Keycloak, which signs the person in again without a question while their session there exists;
- `openstack.memberLastingCredentials` (default `false`, since 0.5.10): only an administrator creates application, EC2 and general credentials;
  `true` lets a member create them too. See the next section.

## Who creates credentials (`openstack.memberLastingCredentials`)

In `identityProvider.mode: own` only an administrator creates application, EC2 and general credentials in Keystone, and only an administrator
changes one through `/v3/credentials`, where a change replaces the content. This is four rules in Keystone's policy (`rule:admin_required`) in the Openstack object this chart creates.

- **With an end date too.** An application credential can carry an end date, but Keystone's rule looks at who asks, not at the date: a member cannot create
  one with an end date either. An administrator creates an EC2 or a general credential also for somebody else's account, an application credential
  only for their own: Keystone ties it to the person who asks.
- **What a member keeps:** signing in, working in the project, listing and deleting their own credentials, and trusts. Heat uses a trust to act for
  the owner of a stack, so stacks that scale by themselves work.
- **Using one.** Keystone's sign-in methods in the Openstack object (`conf.keystone.auth.methods: password,token,openid`) have none for application
  credentials: one can be created, but nobody signs in with it, an administrator neither. A request signed with an EC2 credential is accepted.
- **Credentials that exist** are not changed: they stay listed until they are deleted. If you add `application_credential` to the sign-in methods, the
  application credentials that exist can be used from then on, also a member's: list them and delete what should not be used first.
- **`true`** leaves Keystone's own rules: a member creates credentials for their own account.

| installation | on an update to 0.5.10 |
|---|---|
| the Openstack object exists | nothing changes, whatever the value says: the chart creates the object once and does not write this setting later (`openstack.reconcileOwnedFields` does not cover it) |
| no Openstack object yet, or it is deleted and created again | the object is created with the new default; set `openstack.memberLastingCredentials: true` before, to keep Keystone's own rules |

To use the rules on an existing object, add them to it; Keystone then rolls its pod:

```yaml
spec:
  componentValues:
    keystone:
      conf:
        policy:
          "identity:create_application_credential": "rule:admin_required"
          "identity:ec2_create_credential": "rule:admin_required"
          "identity:create_credential": "rule:admin_required"
          "identity:update_credential": "rule:admin_required"
```

In `identityProvider.mode: external` the setting has no effect: nobody creates or changes these credentials there, nor creates trusts. To add the
rule for changing one to an existing object, put `"identity:update_credential": "!"` in the same place.

CI proves this (`hack/ci/credentials-proof`) with a real Keystone and a real Heat, and with the Job against the real Openstack kind.

## Back-channel logout (off by default)

`keystone.backchannelLogout.enabled: true` makes signing out of the platform end the user's Horizon and Keystone
sessions, through OIDC Back-Channel Logout from Keycloak to Horizon's receiver
(`POST /auth/backchannel-logout/`). The Horizon receiver is off by default in the openstack blueprint; this switch turns it on. It changes three objects, and nothing else:

- the `keystone` Keycloak client: `frontchannelLogout: false` and the attributes `backchannel.logout.url`
  (`http://horizon-int.<namespace>.svc:80/auth/backchannel-logout/`, from `namespace`) and
  `backchannel.logout.session.required: "true"`;
- the Openstack object: `componentValues.horizon.conf.horizon.backchannel_logout` enabled, with the issuer, audience `keystone`, the realm's JWKS URL, and the forward URL (Keystone's in-cluster address, the path of its `OIDCRedirectURI`, plus `?logout=backchannel`). Horizon's session engine must stay the database one, which is its default. The Openstack object is applied once at creation, so set the switch before the first install; for an existing install, set `conf.horizon.backchannel_logout` on its Openstack object yourself;
- the Keystone federation mapping: an installation whose accounts are identified by the user name changes to the subject, so the
  logout token's `sub` equals the federated user's `unique_id`. An installation that uses the subject already does not change
  (see "Account id").

What a sign-out ends: the user's Horizon session, the Keystone session, and the browser's WebSSO Keystone token, which the receiver revokes. Only other Keystone tokens, such as application credentials or tokens issued through the CLI, live until they expire.

Migration: Keystone keys a federated user by (identity provider, protocol, `unique_id`) and derives its public
user id from the domain and `unique_id`. Where the ConfigMap `csso-account-id` says `username`, `unique_id` is the user name; with
the switch on it is the Keycloak `sub`. Each existing user of such an installation therefore gets a new shadow user at their next login. The mapped `member` role on the
project is granted again to the new user at that login. Roles come from the group mapping at every
sign-in; one granted by hand is withdrawn at the next. Anything owned by the
old user (key pairs, application credentials, user-scoped resources) stays with the old shadow user and does not
follow. Enable the switch on a deployment with no such state, or move it across first. In the same step, disable the
accounts identified by the user name, because they stay enabled together with their EC2 credentials and trusts; keep them until you no longer need the way back.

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
- `73-job-tenant-kogs.yaml` plus two CompositionDefinitions (`00`): tenant instances of neutron-kog (pinned 0.6.3; tag-set kinds since 0.3.0, the single-tag kind `NeutronTag` since 0.6.0)
  (`OpenstackNeutronOperatorKog`) and cinder-kog 0.2.1 (`OpenstackCinderProviderKog`, with `VolumeMetadataItem`), whose `authBridge.cloudsSecret`
  is that Secret. A KOG has one auth bridge per install and a Configuration cannot pick another, so these are installs
  of their own. **Every** `restdefinitions.*.resourceGroup` is moved to `tenant.network.openstack.krateo.io` (neutron) and
  `tenant.blockstorage.openstack.krateo.io` (cinder), so their CRDs never collide with a platform instance of the same KOG
  that keeps the default group and an admin Secret (for the umbrella's `external.networks`).
- The per-kind Configurations the tenant blueprints reference, in `krateo-system`, in those groups:
  `NeutronNetworkConfiguration`, `NeutronSubnetConfiguration`, `NeutronRouterConfiguration`,
  `NeutronRouterInterfaceConfiguration` all named `neutron-config`, and `VolumeConfiguration` named `cinder-config`
  (`openstack.tenantServiceUser.configurationNames`). Each names the Secret `<cloudsSecret>-caller-token`; see "The providers' token".

The password is generated by the Job from `/dev/urandom` on its first run into Secret `<name>-password` (key `password`),
never overwritten, never printed, and never in a rendered manifest. It has 32 characters from `A-Z`, `a-z` and `0-9`.

### What the service user can and cannot do

It can create and delete the project's networks, subnets, routers (with a gateway on an existing external network),
router interfaces and volumes. It cannot create external or shared networks, set `provider:*` attributes, or use networks
the project cannot see. The Job **refuses to continue** (and logs which assignment) if the user has any role assignment
other than `member` on the tenant project, in any scope, or belongs to any group.

### Rotation

If you put a password of your own into `<name>-password`, use a generated password of at least 32 characters. The same holds for the Secret
of `tenantUser.passwordSecretRef`.

Nothing rotates the password on a schedule. A password you change in `<name>-password` is applied
on the next run of the Job in this order: (1) Keystone password set with the admin token, (2) the clouds Secret rewritten,
(3) the new credential is verified, (4) the tenant auth bridges are restarted. Keystone revokes **every** token of a user when
its password is set, so from step 1 until a bridge runs with the new clouds file, requests for the tenant's networks and volumes are refused. The
providers repeat them, so an order takes longer and isn't lost; change the password when nobody is waiting for one.

### Switching it on and off

It works with `identityProvider.mode` `own` and `external`, on a new child and on an existing one: the user is a local user of the
child's Keystone, separate from how people sign in.

To switch it off, set `enabled: false` and change nothing else of `tenantServiceUser` in the same step: the names are how the chart finds
what to remove. While the switch is off and something is left, `77-job-tenant-service-user-removal.yaml` renders a Job that takes everything
away in this order:

1. It waits until the Jobs of the switched-on state are gone.
2. It waits until no network or volume order is left, in any namespace: no object of the two tenant groups, and no `OpenstackNetwork` or
   `OpenstackVolume` that uses them. **Until then it removes nothing** and names what is left in its log. It never deletes an order itself.
   Delete the orders, and place no new ones; it then goes on by itself. If the list can't be read, nothing is removed either.
3. The RestDefinitions of the two tenant providers, while the providers still run. Before that it sets `krateo.io/management-policy: observe-delete`
   on the two Compositions, so that the platform puts none back. A definition stays until the last object of its kind is gone.
   A ValidatingAdmissionPolicy lets this Job's account delete only definitions of the two tenant groups; the Job deletes none before it is in force.
4. The two tenant provider Compositions.
5. The Configurations and the two CompositionDefinitions. The neutron one stays while `openstack.platformNeutron.enabled` is true.
6. The Keystone user. A user of that name that this chart did not create stays.
7. The providers' token, the clouds Secret and, last, the password Secret.

**Where it stands**, without a log: `kubectl -n <namespace> get configmap csso-tenant-removal-status -o yaml`. `state` is `starting`,
`waiting-for-orders`, `orders-unreadable`, `removing`, `late-orders` or `done`; `orders` and `objects` say how many orders, and how many objects of the
two providers, are in the way. For `waiting-for-orders`, `orders-unreadable` and `late-orders` the Job also has a Warning event (`OrdersLeft`,
`OrdersUnreadable`, `LateOrders`). Names are only in the log.

**An order placed in the last seconds**, after the second empty reading, is served like any other: its network or volume is made, and the
providers stay until it is gone. `state` is `late-orders`. Delete the order; the removal then goes on by itself. An order that isn't deleted keeps
its network or volume, and the removal waits for it. An order placed after the definitions are gone makes nothing and says that its kind is unknown.

**Switched on again in such a moment**, networks and volumes go on working. A definition that is already being deleted stays until its last order is gone;
then the platform makes a new one, within a few minutes, and the Configuration is still there. In those minutes an order of that kind says that its kind is unknown, and goes on by itself.

An answer from the cluster or from Keystone that isn't clear is never taken as "gone"; the step is repeated. Switching on again at any point
is safe: the Jobs that create the user and the providers wait until the removal's pod is gone, and the second one until a provider Composition that
is being deleted is gone. Each of these waits ends after `waitTimeoutSeconds`: the pod fails, its last log line says what is in the way, and the Job tries again
some times before it is `Failed`. The release itself doesn't show this; look at the Jobs `csso-tenant-service-user-*` and `csso-tenant-kogs-*`. The removal's own Job, roles and policy belong to the
release: they go with the next upgrade after everything is removed, or with the one that switches on again. If the Job is stopped or fails before its end, they stay,
role and policy together, and nothing else is removed; delete the Job and upgrade the release, and it goes on where it was. A child that never had the switch on renders nothing of this.

The two CompositionDefinitions carry `helm.sh/resource-policy: keep` while the switch is on, because Helm would otherwise delete them before
their Compositions. If the switch was turned on with a version before this one, upgrade with it still on first, then switch it off. Uninstalling the
whole release leaves these two definitions; they go with the child.

### Attribution and teardown

OpenStack shows a tenant's networks and volumes as created by the service user (`<project>-svc`), in the tenant project,
not by the person who requested them. The user lives in the child's own Keystone: it goes away when the child is removed.
Deleting only the project leaves the user in Keystone (Keystone does not delete users with a project) with no assignment.

### Limits

Tenant children have no external network today. The network blueprint's router needs one, which only an admin-scoped
platform neutron-kog (the umbrella's `external.networks`) can create, so `router.enabled` is not usable on a tenant
child until `openstack.platformNeutron.enabled` ("Platform and tenant neutron instances") and the umbrella's external networks are in place. A tenant
instance must not use the default groups: the platform instance owns them. The CompositionDefinitions
`openstack-neutron-operator-kog` and `openstack-cinder-provider-kog` are shared by name with any other install of those
KOGs.

## Tenant project binding

With `tenantProjectBinding.enabled`, a tenant namespace (the label in `tenantProjectBinding.tenantLabel`) gets a ConfigMap `project-binding-<namespace>` in this release's namespace. It names the provider configurations of the namespace's project, written by this policy; a tenant's own rights end at its namespace, so it can't change it. It is written when the namespace is created with the label, and again when the label arrives or changes to the tenant value; any other change of a namespace triggers nothing. If the label is taken away the binding stays until the namespace goes (only the platform sets this label). The ConfigMap is owned by its Namespace, so deleting the namespace deletes it. The policy's write access goes to the account in `tenantProjectBinding.rbac.backgroundController` (default `kyverno-background-controller` in namespace `kyverno`, the account Kyverno's chart creates for a release and namespace named `kyverno`). Kyverno's chart already lets its background controller write ConfigMaps in every namespace, so this Role and RoleBinding are not what makes the policy work on that chart; they keep it working on a Kyverno that does not grant that. If Kyverno runs under another release name or namespace, set both values.

## Tags on networks and volumes

The tag kinds (`NeutronTag`, `VolumeMetadataItem`) arrive with neutron-kog 0.6.3 and cinder-kog 0.2.1, the tenant
KOG instances of `openstack.tenantServiceUser.enabled`. With the
openstack-network and openstack-volume blueprints, the labels of a composition whose keys are listed in the ConfigMap
`cmp-tag-properties` become tags (`key=value`) on its network and metadata on its volume. Adding, changing and removing
such a label is followed in OpenStack. Tags and metadata that somebody else set are left as they are.

**Updating needs no step.** Existing networks, subnets and volumes stay the same objects, with the same OpenStack id and
content, and the tags of existing compositions appear once the update is done.

## Going back to an earlier version (tag kinds)

**Delete the tag and metadata objects first, without taking the key list away.** The list may be used elsewhere in the
platform too.

1. Pause the network and volume compositions that have tags (annotation `krateo.io/paused=true`), so their objects are
   not created again.
2. Delete their `NeutronTag` and `VolumeMetadataItem` objects. This removes those tags and metadata in OpenStack.
3. Go back, then remove the annotation.

Going forward again afterwards is clean, and the tags come back.

**Known limit: objects still there.** If you go back with tag or metadata objects in place, the new kinds, their
controllers and the objects stay, and the tags stay in OpenStack. Going forward again, the two tenant KOG compositions
are not Ready, because the removal of the tag RestDefinitions is still waiting for those objects. To repair it, the
objects have to go: the tested way is to delete the ConfigMap `cmp-tag-properties`, wait until the objects are gone and
the compositions are Ready, and create it again. While it is away, whatever else reads that list is without it.

## The providers' token

The OpenStack providers need a token: their controllers send it to the auth bridge, which signs in to OpenStack. This chart creates it, in
these Secrets (key `token`), under the names the provider charts use by default:

| Secret | made by | used by |
| --- | --- | --- |
| `<keystone.adminSecret>-caller-token` | `10` (preflight) or `74`, whichever is first | the keystone provider's Configurations, and the Configurations of whoever declares the external networks |
| `<openstack.tenantServiceUser.cloudsSecret>-caller-token` | `73` | the tenant's neutron and cinder Configurations |

The token is random. An update to this version writes a new value, and the updates after it keep it. The value is in no manifest, no Helm record
and no log. The controllers read the Secret when they use it, so nothing restarts.

**The order of an update:** first this chart, until its Jobs are finished, then the providers. The Jobs make the Secret before they apply anything,
and stop when they can't.

**The order of going back:** first the providers, then this chart.

After the update the Secret `keystone-token` can be deleted; `tenant-kog-token` goes with the tenant service user.

**Uninstalling** this chart leaves `<keystone.adminSecret>-caller-token` in the namespace, because other providers there can use it. Delete it
when none does. The next installation uses the one it finds. The tenant's Secret goes with the tenant service user
(switch it off before you uninstall) and stays otherwise.

## Platform and tenant neutron instances

Off by default (`openstack.platformNeutron.enabled: false`; a default render, and a render with only
`openstack.tenantServiceUser.enabled`, are unchanged). The platform publishes external networks; tenants only read
them and attach routers. Two instances of neutron-kog therefore run in the child, as two Compositions of the **one**
CompositionDefinition `openstack-neutron-operator-kog` (it is rendered when either flag is on):

| | platform (`74-job-platform-neutron-kog.yaml`) | tenant (`73-job-tenant-kogs.yaml`) |
| --- | --- | --- |
| Composition / Helm release | `openstack.platformNeutron.name` (`platform-neutron-kog`) | `openstack.tenantServiceUser.kogs.neutron.name` (`tenant-neutron-kog`) |
| restdefinition groups | the defaults (`network.openstack.krateo.io`), no override; the three tag kinds (`network_tags`, `subnet_tags`, `router_tags`) are **off** (the platform tags nothing) | every one, the three tag kinds included, moved to `tenant.network.openstack.krateo.io` and enabled |
| credential | `authBridge.openrcSecret: keystone-keystone-admin` (`keystone.adminSecret`): the **admin** credential the OpenStack blueprint already provides, mounted by the bridge and re-read while it runs, so no new credential and no clouds file exists. |
| who writes through it | the platform (the umbrella's `NeutronNetwork` CRs for its external networks) | tenant blueprints |
| tag CR namespace | not applicable (no tag kinds) | `tagUniquenessPolicy.namespace` (neutron-kog 0.3.0's key) = `openstack.tenantServiceUser.tagNamespace`, default the chart namespace: a tag CR is admitted only there, so one resource cannot be tagged from two namespaces. Its policy also requires `metadata.name == spec.<resource>_id` (Kubernetes >= 1.30). |

To turn both on: `openstack.tenantServiceUser.enabled=true` and `openstack.platformNeutron.enabled=true` (the names,
Secrets and groups are the defaults). The chart refuses two equal names, and a platform name over 20 characters (the
auth-bridge Deployment name is `<release>-openstack-neutron-operator-kog-auth-bridge`, limited to 63).

**Coexistence.** neutron-kog renders only namespaced objects of its own, all named from the release name
(RestDefinitions `<release>-<kind>`, the OpenAPI ConfigMaps, the auth-bridge ConfigMap, Deployment and Service) and
no ClusterRole, webhook or CRD. The CRDs are generated by oasgen-provider per RestDefinition and are named
`<plural>.<group>`, so two groups never collide; the per-controller objects oasgen creates are named from the RestDefinition
(hence the release). That the two sets of generated controllers and cluster-scoped RBAC coexist is read from the
chart and oasgen-provider sources, not yet observed live. What does not coexist: both instances share one namespace
and one CompositionDefinition, so a chart version bump of the CD upgrades both together; and a Configuration kind
(`NeutronNetworkConfiguration`, ...) exists once per group, so each instance needs its own (this chart creates the tenant
ones; the umbrella that declares the external networks owns the platform's, which this chart does not create).

**Who creates external networks.** The openstack-as-a-service umbrella declares `NeutronNetwork` CRs in the default
group for them. This chart only installs the instance that reconciles them.

**What tenants can see and do.** `74` renders one namespaced Role and RoleBinding (`platform-neutronnetworks-reader`,
in `openstack.platformNeutron.networksNamespace`, default `namespace`): verbs exactly `get`, `list`, `watch` on the single
resource `neutronnetworks` of group `network.openstack.krateo.io`, bound to the groups in
`openstack.platformNeutron.readerGroups` (default `devs`, bound as written and with the `oidc:` prefix, in the form
`groupsFullPath` selects). The blueprint reads the external network's id through
`router.externalNetwork.resourceGroup` (default `network.openstack.krateo.io`) and `router.externalNetwork.name`.
Tenants get no write verb, no other kind of the default groups, and nothing cluster-wide. Set `readerGroups` to the
groups your tenants' tokens carry; this chart cannot know them.

**Router gateway (to be measured live).** Neutron's default policy lets a project member set an external gateway on
their own router, but not `enable_snat: false` and not a fixed external IP. Unmeasured: whether the `member` service
user's router gateway call succeeds against the platform's external network on this child, and which fields it may set.
