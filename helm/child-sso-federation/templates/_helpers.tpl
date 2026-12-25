{{/*
Common name/label helpers.
*/}}
{{- define "child-sso.name" -}}child-sso-federation{{- end -}}

{{- define "child-sso.namespace" -}}
{{- .Values.namespace | default "krateo-system" -}}
{{- end -}}

{{- define "child-sso.labels" -}}
app.kubernetes.io/name: child-sso-federation
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: child-sso-federation-{{ .Chart.Version }}
{{- end -}}

{{/* -------- per-tenant host derivation (baseHost is REQUIRED) -------- */}}
{{- define "child-sso.baseHost" -}}
{{- required "baseHost is required (e.g. tenant1.example.com)" .Values.baseHost -}}
{{- end -}}

{{/* -------- run-specific inputs with NO default: the render fails naming the key -------- */}}
{{- define "child-sso.mfa.username" -}}
{{- required "mfa.username is required when mfa.enabled=true (the Keycloak user enrolled with password + TOTP); set it, or set mfa.enabled=false" .Values.mfa.username -}}
{{- end -}}
{{/* The groups allowed to delete Compositions after step-up, as a JSON list: mfa.adminGroups, else the single mfa.adminGroup (the
     deprecated alias). A list so that both the bare and the full-path form of a group are accepted while a platform moves
     between them. At least one is required, and none may be empty. */}}
{{- define "child-sso.mfa.adminGroups" -}}
{{- $l := .Values.mfa.adminGroups | default list -}}
{{- if not $l -}}{{- $l = compact (list .Values.mfa.adminGroup) -}}{{- end -}}
{{- if not $l -}}{{- fail "mfa.adminGroup is required when mfa.enabled=true (the Keycloak group allowed to delete Compositions after step-up; mfa.adminGroups, a list, may be set instead); set it, or set mfa.enabled=false" -}}{{- end -}}
{{- range $l -}}{{- if not (toString . | trim) -}}{{- fail "mfa.adminGroups must not contain an empty entry" -}}{{- end -}}{{- end -}}
{{- $l | toJson -}}
{{- end -}}
{{/* The first admin group: the one the bootstrap creates and enrols the step-up user in. "x" and "/x" name the same Keycloak group
     (build-user.py normalises both to "/x"), so one group serves every form in the list. */}}
{{- define "child-sso.mfa.adminGroup" -}}
{{- first (include "child-sso.mfa.adminGroups" . | fromJsonArray | default (list "")) -}}
{{- end -}}
{{/* identityProvider.mode own: the realm groups that give a Keystone role. {member, reader, memberClaim, readerClaim}: the bare names (what the
     realm job creates) and the values the groups claim carries (the path "/x" when groupsFullPath is true, else "x"). Empty member = the first mfa
     admin group. A nested path is refused: the job creates top-level groups only. */}}
{{- define "child-sso.own.groups" -}}
{{- $g := (.Values.keystone.groups | default dict) -}}
{{- $m := ($g.member | default "" | toString | trim | trimPrefix "/") -}}
{{- if not $m -}}{{- if .Values.mfa.enabled -}}{{- $m = (include "child-sso.mfa.adminGroup" . | trim | trimPrefix "/") -}}{{- end -}}{{- end -}}
{{- if not $m -}}{{- fail "keystone.groups.member is empty and mfa.enabled is false: nobody would be let in to OpenStack. Name the realm group whose members get the member role (keystone.groups.member)" -}}{{- end -}}
{{- $r := ($g.reader | default "" | toString | trim | trimPrefix "/") -}}
{{- range $n := list $m $r -}}
{{- if and $n (or (contains "/" $n) (contains "," $n) (contains ";" $n) (regexMatch "[\\x00-\\x1f\\x7f\"\\\\]" $n)) -}}{{- fail (printf "keystone.groups: %q must be a top-level group name: no /, comma, semicolon, quote or backslash inside it" $n) -}}{{- end -}}
{{- end -}}
{{- if and $r (eq $r $m) -}}{{- fail "keystone.groups.reader must differ from the member group: one group gets one role" -}}{{- end -}}
{{- $pre := ternary "/" "" (eq (toString (.Values.groupsFullPath | default false)) "true") -}}
{{- dict "member" $m "reader" $r "memberClaim" (printf "%s%s" $pre $m) "readerClaim" (ternary (printf "%s%s" $pre $r) "" (ne $r "")) | toJson -}}
{{- end -}}
{{- define "child-sso.openstack.project" -}}
{{- required "openstack.project is required (the Keystone project federated users are provisioned into)" .Values.openstack.project -}}
{{- end -}}

{{/* -------- the OpenStack blueprint version: ONE source, openstack.compositionVersion --------
     The Openstack CR's apiVersion is derived from it (core-provider serves a chart version X.Y.Z as composition.krateo.io/vX-Y-Z),
     so the CR can only address the version the platform registered. The same value must be the chart version of the Openstack
     CompositionDefinition the platform registers; nothing else in this chart carries an OpenStack version.
     Required, no default. Refused when below the floor of anything the CR sets. Floors (tags of krateo-blueprints/krateo-openstack-blueprint):
       0.3.74  the CR always sets network.underlayMTU, which the umbrella chart's values schema declares from 0.3.74 (first tag with it; below it the field is ignored)
       0.3.77  the CR always sets scheduling.controlPlaneNodeLabel (umbrella chart schema, first tag with it)
       0.3.50  keystone.backchannelLogout.enabled sets conf.horizon.backchannel_logout and needs the Horizon receiver
               including the WebSSO token revoke; both are in 0.3.50 and later (0.3.48 has the receiver, 0.3.50 the revoke).
     The highest floor of what is enabled applies, so the back-channel floor is today below the base floor. */}}
{{- define "child-sso.openstack.compositionVersion" -}}
{{- if hasKey (.Values.compositionApiVersions | default dict) "openstack" -}}
{{- fail "compositionApiVersions.openstack is removed: the OpenStack version has one source. Set openstack.compositionVersion (X.Y.Z, the chart version of the Openstack CompositionDefinition on the platform) and drop compositionApiVersions.openstack" -}}
{{- end -}}
{{- $v := required "openstack.compositionVersion is required when openstack.instantiate=true (X.Y.Z, the chart version of the Openstack CompositionDefinition registered on the platform; the Openstack CR's apiVersion is derived from it); set it, or set openstack.instantiate=false" .Values.openstack.compositionVersion | toString -}}
{{- if not (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+$" $v) -}}
{{- fail (printf "openstack.compositionVersion %q is not a release version X.Y.Z" $v) -}}
{{- else -}}
{{- $floors := list (dict "need" "the Openstack CR (network.underlayMTU)" "min" "0.3.74") -}}
{{- $floors = append $floors (dict "need" "the Openstack CR (scheduling.controlPlaneNodeLabel, which the umbrella chart declares from 0.3.77; below it the field is ignored and the control plane waits for openstack-control-plane=enabled)" "min" "0.3.77") -}}
{{- if or .Values.keystone.backchannelLogout.enabled (include "child-sso.external" .) -}}
{{- $floors = append $floors (dict "need" "the Horizon back-channel receiver (keystone.backchannelLogout.enabled, or identityProvider.mode=external, which always sets it)" "min" "0.3.50") -}}
{{- end -}}
{{- if include "child-sso.external" . -}}
{{- $floors = append $floors (dict "need" "the console button (identityProvider.mode=external publishes it as status.url)" "min" "0.3.77") -}}
{{- end -}}
{{- if (.Values.openstack.consoleRequiresAcr | default "") -}}
{{- $floors = append $floors (dict "min" "0.3.83" "sentence" "openstack.compositionVersion %s is below 0.3.83, the first release that has spec.console.requiresAcr (openstack.consoleRequiresAcr); older releases refuse that field. Set 0.3.83 or later.") -}}
{{- end -}}
{{- range $f := $floors -}}
{{- if semverCompare (printf "<%s" $f.min) $v -}}
{{- if $f.sentence -}}{{- fail (printf $f.sentence $v) -}}{{- end -}}
{{- fail (printf "openstack.compositionVersion %s is below %s, which %s needs; set a version >= %s" $v $f.min $f.need $f.min) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- printf "composition.krateo.io/v%s" (replace "." "-" $v) -}}
{{- end -}}

{{/* "Is this Openstack release MIN or later": "true" or "". An empty or malformed version answers "" (never a template error): the sentences of
     child-sso.openstack.compositionVersion ("is required", "is not a release version X.Y.Z") are the only thing that refuses it.
     Input: dict "v" <version> "min" <X.Y.Z>. */}}
{{- define "child-sso.openstack.atLeast" -}}
{{- $v := .v | default "" | toString -}}
{{- if and (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+$" $v) (semverCompare (printf ">=%s" .min) $v) -}}true{{- end -}}
{{- end -}}

{{/* -------- openstack.caBundleRef: a private CA for the identity provider, by NAME only --------
     Empty (the default): nothing is set. Set: {kind, name, key} of a ConfigMap or Secret in the Openstack object's namespace that holds the
     CA certificate (PEM). The chart never reads or copies the bundle: it passes the reference into the Openstack object, at both places the
     openstack blueprint reads it, from openstack 0.3.48 on (below this chart's 0.3.74 floor, so no further version check):
       componentValues.keystone.oidc.caBundleRef                              {kind, name, key}  (keystone chart values.schema.json oidc.caBundleRef)
       componentValues.horizon.conf.horizon.backchannel_logout.ca_bundle_ref  {kind, name, key}  (horizon chart values.schema.json; only while
                                                                                                   keystone.backchannelLogout.enabled)
     Both schemas declare the same three sub-keys, kind in ConfigMap|Secret (default ConfigMap); they are mapped one by one below.
     Returns the JSON object, or "" when unset. */}}
{{- define "child-sso.openstack.caBundleRef" -}}
{{- $r := .Values.openstack.caBundleRef | default dict -}}
{{- if $r -}}
{{- $kind := $r.kind | default "ConfigMap" -}}
{{- if not (has $kind (list "ConfigMap" "Secret")) -}}{{- fail (printf "openstack.caBundleRef.kind %q must be ConfigMap or Secret" $kind) -}}{{- end -}}
{{- if not $r.name -}}{{- fail "openstack.caBundleRef.name is required when openstack.caBundleRef is set (the ConfigMap or Secret holding the CA certificate); remove openstack.caBundleRef to use the system trust store" -}}{{- end -}}
{{- if not $r.key -}}{{- fail "openstack.caBundleRef.key is required when openstack.caBundleRef is set (the data key holding the PEM certificate, e.g. ca.crt)" -}}{{- end -}}
{{- dict "kind" $kind "name" $r.name "key" $r.key | toJson -}}
{{- end -}}
{{- end -}}

{{/* -------- openstack.osInterface and openstack.underlayMTU: infrastructure-dependent, REQUIRED, no default --------
     Neither value can be guessed: which OpenStack catalog interface a KOG auth bridge can reach depends on where it runs
     relative to OpenStack, and the tunnel NIC MTU depends on the host network. A default would silently assume one provider.
     Each fails the render naming the key, only where the feature that needs it is on. */}}
{{- define "child-sso.openstack.osInterface" -}}
{{- $v := .Values.openstack.osInterface | default "" | toString -}}
{{- if not (has $v (list "public" "internal" "admin")) -}}
{{- fail "openstack.osInterface is required and has no default: set it to public, internal or admin (the catalog interface the OpenStack operator auth bridges use as OS_INTERFACE; internal only where the OpenStack internal endpoints are reachable). To keep the behaviour of earlier versions set openstack.osInterface: internal" -}}
{{- end -}}
{{- $v -}}
{{- end -}}
{{- define "child-sso.openstack.underlayMTU" -}}
{{- if not .Values.openstack.underlayMTU -}}
{{- fail "openstack.underlayMTU is required when openstack.instantiate=true and has no default: set it to the tunnel NIC MTU of the nodes the OpenStack runs on (an integer, 1280 to 9216). To keep the behaviour of earlier versions set openstack.underlayMTU: 1460; or set openstack.instantiate=false" -}}
{{- end -}}
{{- int .Values.openstack.underlayMTU -}}
{{- end -}}

{{/* openstack.controlPlaneNodeLabel: the label that selects the nodes the OpenStack control plane runs on ({key, value}, both or neither). Default in values.yaml
     kubernetes.io/os=linux: it is on every Linux node of every provider, whereas the umbrella chart's own default (openstack-control-plane=enabled) is on none.
     Both must be non-empty strings that are valid Kubernetes label key / value (the patterns of the openstack chart's values.schema.json); the value is written
     quoted, so yes, on, true and numbers stay strings. */}}
{{- define "child-sso.openstack.controlPlaneNodeLabel.check" -}}
{{- $l := .Values.openstack.controlPlaneNodeLabel | default dict -}}
{{- $k := (get $l "key" | default "") | toString -}}
{{- $v := (get $l "value" | default "") | toString -}}
{{- if or (and $k (not $v)) (and $v (not $k)) -}}
{{- fail (printf "openstack.controlPlaneNodeLabel: key and value are set together (key %q, value %q); set both, or neither to take the default in values.yaml" $k $v) -}}
{{- end -}}
{{- if not $k -}}
{{- fail "openstack.controlPlaneNodeLabel: key and value must not be empty (they select the nodes the OpenStack control plane runs on)" -}}
{{- end -}}
{{- if not (regexMatch "^([a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*/)?[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?$" $k) -}}
{{- fail (printf "openstack.controlPlaneNodeLabel.key %q is not a Kubernetes label key" $k) -}}
{{- end -}}
{{- if not (regexMatch "^[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?$" $v) -}}
{{- fail (printf "openstack.controlPlaneNodeLabel.value %q is not a Kubernetes label value (1 to 63 characters, letters, digits, '-', '_' and '.', starting and ending with a letter or digit)" $v) -}}
{{- end -}}
{{- end -}}
{{- define "child-sso.openstack.controlPlaneNodeLabel.key" -}}
{{- include "child-sso.openstack.controlPlaneNodeLabel.check" . -}}
{{- .Values.openstack.controlPlaneNodeLabel.key | toString | quote -}}
{{- end -}}
{{- define "child-sso.openstack.controlPlaneNodeLabel.value" -}}
{{- include "child-sso.openstack.controlPlaneNodeLabel.check" . -}}
{{- .Values.openstack.controlPlaneNodeLabel.value | toString | quote -}}
{{- end -}}

{{/* storageClass: empty, or a StorageClass name (lower-case letters, digits, '-' and '.', 253 characters at most). Refused otherwise, at render. */}}
{{- define "child-sso.storageClass" -}}
{{- $c := .Values.storageClass | default "" | toString -}}
{{- if and $c (not (regexMatch "^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$" $c)) -}}
{{- fail (printf "storageClass %q is not a valid StorageClass name (lower-case letters, digits, '-' and '.', at most 253 characters)" $c) -}}
{{- end -}}
{{- $c -}}
{{- end -}}

{{- define "child-sso.host.keycloak" -}}
{{- .Values.hosts.keycloak | default (printf "keycloak.%s" (include "child-sso.baseHost" .)) -}}
{{- end -}}

{{- define "child-sso.host.keystone" -}}
{{- .Values.hosts.keystone | default (printf "keystone.%s" (include "child-sso.baseHost" .)) -}}
{{- end -}}

{{- define "child-sso.host.horizon" -}}
{{- .Values.hosts.horizon | default (printf "horizon.%s" (include "child-sso.baseHost" .)) -}}
{{- end -}}

{{- define "child-sso.host.portal" -}}
{{- .Values.hosts.portal | default (include "child-sso.baseHost" .) -}}
{{- end -}}

{{/* The OIDC issuer — https URL, byte-identical across all consumers. With identityProvider.mode external it is the platform's
     issuer, exactly as given. */}}
{{- define "child-sso.issuer" -}}
{{- if include "child-sso.external" . -}}
{{- (include "child-sso.external.config" . | fromJson).issuer -}}
{{- else -}}
{{- .Values.issuer | default (printf "https://%s/realms/%s" (include "child-sso.host.keycloak" .) .Values.realm) -}}
{{- end -}}
{{- end -}}

{{- define "child-sso.discoveryURL" -}}
{{- printf "%s/.well-known/openid-configuration" (include "child-sso.issuer" .) -}}
{{- end -}}

{{/*
-------- lookup-preserve generated secret pair --------
Computed ONCE per render and cached on .Values._gen so every consumer (the
keystone KeycloakClient CR AND the Openstack vhost) sees byte-identical values.
On re-render the existing Secrets are re-emitted (lookup) so nothing rotates.
*/}}
{{- define "child-sso.computeSecrets" -}}
{{- if not (hasKey .Values "_gen") -}}
{{-   $ns := include "child-sso.namespace" . -}}
{{-   $exClient := (lookup "v1" "Secret" $ns "keystone-oidc-client") -}}
{{-   $exCrypto := (lookup "v1" "Secret" $ns "keystone-oidc-crypto") -}}
{{-   $ks := "" -}}
{{-   $cp := "" -}}
{{-   if and $exClient $exClient.data (hasKey $exClient.data "KEYSTONE_CLIENT_SECRET") -}}
{{-     $ks = index $exClient.data "KEYSTONE_CLIENT_SECRET" | b64dec -}}
{{-   else -}}
{{-     $ks = randAlphaNum 40 -}}
{{-   end -}}
{{-   if and $exCrypto $exCrypto.data (hasKey $exCrypto.data "OIDC_CRYPTO_PASSPHRASE") -}}
{{-     $cp = index $exCrypto.data "OIDC_CRYPTO_PASSPHRASE" | b64dec -}}
{{-   else -}}
{{-     $cp = randAlphaNum 40 -}}
{{-   end -}}
{{-   $_ := set .Values "_gen" (dict "ks" $ks "cp" $cp) -}}
{{- end -}}
{{- end -}}

{{- define "child-sso.keystoneClientSecret" -}}
{{- include "child-sso.computeSecrets" . -}}{{- .Values._gen.ks -}}
{{- end -}}

{{- define "child-sso.oidcCryptoPassphrase" -}}
{{- include "child-sso.computeSecrets" . -}}{{- .Values._gen.cp -}}
{{- end -}}

{{/*
-------- MFA demo-user credentials (lookup-preserve) --------
The step-up demo user's password + TOTP secret. Computed ONCE and cached on
.Values._mfa; re-emitted from the live Secret on re-render so the MFA bootstrap Job
resets the SAME password/OTP every run (idempotent, never rotates).
*/}}
{{- define "child-sso.computeMfaSecrets" -}}
{{- if not (hasKey .Values "_mfa") -}}
{{-   $ns := include "child-sso.namespace" . -}}
{{-   $ex := (lookup "v1" "Secret" $ns "mfa-demo-cred") -}}
{{-   $pw := "" -}}
{{-   $totp := "" -}}
{{-   if and $ex $ex.data (hasKey $ex.data "KC_PASS") -}}
{{-     $pw = index $ex.data "KC_PASS" | b64dec -}}
{{-   else -}}
{{-     $pw = randAlphaNum 24 -}}
{{-   end -}}
{{-   if and $ex $ex.data (hasKey $ex.data "TOTP_SECRET") -}}
{{-     $totp = index $ex.data "TOTP_SECRET" | b64dec -}}
{{-   else -}}
{{-     $totp = randAlphaNum 32 -}}
{{-   end -}}
{{-   $_ := set .Values "_mfa" (dict "pw" $pw "totp" $totp) -}}
{{- end -}}
{{- end -}}

{{- define "child-sso.mfaPassword" -}}
{{- include "child-sso.computeMfaSecrets" . -}}{{- .Values._mfa.pw -}}
{{- end -}}

{{- define "child-sso.mfaTotpSecret" -}}
{{- include "child-sso.computeMfaSecrets" . -}}{{- .Values._mfa.totp -}}
{{- end -}}

{{/*
-------- generic init-container wait-loop --------
Usage: {{ include "child-sso.waitloop" (dict "cmd" "<test cmd>" "msg" "<desc>" "root" . "onTimeout" "<optional shell>") }}
Renders a container spec entry (image + shell that polls until `cmd` succeeds). `onTimeout`, when given, runs just
before the timeout exit; use it to print a named cause (for example a CRD that is absent) instead of only the generic gate.
*/}}
{{- define "child-sso.waitloop" -}}
- name: wait
  image: {{ .root.Values.images.tools | quote }}
  imagePullPolicy: {{ .root.Values.images.toolsPullPolicy }}
  command:
    - /bin/sh
    - -c
    - |
      set -eu
      deadline=$(( $(date +%s) + {{ .root.Values.waitTimeoutSeconds }} ))
      echo "[wait] gate: {{ .msg }}"
      until {{ .cmd }}; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
          echo "[wait] TIMEOUT waiting for: {{ .msg }}" >&2
          {{- with .onTimeout }}
          {{ . }}
          {{- end }}
          exit 1
        fi
        echo "[wait] not ready ({{ .msg }}); retrying in 5s"
        sleep 5
      done
      echo "[wait] ready: {{ .msg }}"
{{- end -}}

{{/* -------- tenant service user (openstack.tenantServiceUser) -------- */}}
{{- define "child-sso.tsu.name" -}}
{{- .Values.openstack.tenantServiceUser.name | default (printf "%s-svc" (include "child-sso.openstack.project" .)) -}}
{{- end -}}
{{- define "child-sso.tsu.passwordSecret" -}}
{{- .Values.openstack.tenantServiceUser.passwordSecret | default (printf "%s-password" (include "child-sso.tsu.name" .)) -}}
{{- end -}}
{{/* All eight neutron-kog restdefinitions, each moved to the tenant group (indented for the Composition spec). */}}
{{- define "child-sso.tsu.neutronRds" -}}
{{- $g := .Values.openstack.tenantServiceUser.kogs.neutron.resourceGroup -}}
{{- range $rd := list "network" "subnet" "router" "router_interface" "port" "security_group" "security_group_rule" "floatingip" -}}
{{ printf "    %s:\n      enabled: true\n      resourceGroup: %s\n" $rd $g }}
{{- end -}}
{{- /* 0.3.0 added three tag kinds (enabled by default). Tenants use them: on, and in the tenant group like every other kind. */ -}}
{{- range $rd := list "network_tags" "subnet_tags" "router_tags" -}}
{{ printf "    %s:\n      enabled: true\n      resourceGroup: %s\n" $rd $g }}
{{- end -}}
{{- end -}}

{{/* -------- identityProvider.mode: own (default) or external --------
     "true" when the platform's own OIDC issuer is trusted directly (no Keycloak, database, operators or step-up bootstrap in the child). */}}
{{- define "child-sso.external" -}}
{{- $m := (.Values.identityProvider | default dict).mode | default "own" | toString -}}
{{- if not (has $m (list "own" "external")) -}}{{- fail (printf "identityProvider.mode %q must be own or external" $m) -}}{{- end -}}
{{- if eq $m "external" -}}true{{- end -}}
{{- end -}}

{{/* The signing keys: identityProvider.external.jwksUri when set, else the issuer's Keycloak certs endpoint (the path own mode uses; it fits Keycloak only).
     The validated identityProvider.external block as JSON: {issuer, jwksUri, clientId, group, readerGroup, sessionSeconds, moduleSessionSeconds}. Fails naming the key.
     The group is matched against the groups claim by Keystone, which splits that claim on a semicolon, and by this chart as one
     list entry, so a comma or a semicolon in it would let one name stand for two: refused here, whatever the platform sends. */}}
{{- define "child-sso.external.config" -}}
{{- $e := ((.Values.identityProvider | default dict).external | default dict) -}}
{{- $issuer := $e.issuer | default "" | toString -}}
{{- if not $issuer -}}{{- fail "identityProvider.external.issuer is required when identityProvider.mode=external (the platform's OIDC issuer, exactly as its tokens carry it); set it, or set identityProvider.mode=own" -}}{{- end -}}
{{- /* Characters a URL may carry without quoting: the issuer goes unquoted into YAML and into an Apache directive, and the jwksUri into YAML. */ -}}
{{- if not (regexMatch "^https://[A-Za-z0-9._~:@%+-]+(/[A-Za-z0-9._~:@%+/-]*[A-Za-z0-9._~:@%+-])?$" $issuer) -}}{{- fail "identityProvider.external.issuer must be an https URL without a query, a fragment or a trailing slash, made only of letters, digits and . _ ~ : @ % + - / (it is compared byte for byte with the issuer of the tokens, and written into YAML and an Apache directive)" -}}{{- end -}}
{{- /* A URL may carry a user and a password before the host (user:password@host); an issuer never does. */ -}}
{{- if contains "@" (first (splitList "/" (last (splitList "://" $issuer)))) -}}{{- fail "identityProvider.external.issuer must not contain a user or password" -}}{{- end -}}
{{- $jwks := $e.jwksUri | default "" | toString -}}
{{- if not $jwks -}}{{- $jwks = printf "%s/protocol/openid-connect/certs" $issuer -}}{{- end -}}
{{- if not (regexMatch "^https://[A-Za-z0-9._~:@%+-]+(/[A-Za-z0-9._~:@%+/-]*)?$" $jwks) -}}{{- fail "identityProvider.external.jwksUri must be an https URL without a query or a fragment, made only of letters, digits and . _ ~ : @ % + - /" -}}{{- end -}}
{{- if contains "@" (first (splitList "/" (last (splitList "://" $jwks)))) -}}{{- fail "identityProvider.external.jwksUri must not contain a user or password" -}}{{- end -}}
{{- $client := $e.clientId | default "" | toString -}}
{{- if not $client -}}{{- fail "identityProvider.external.clientId is required when identityProvider.mode=external (the OIDC client id of this child's public client)" -}}{{- end -}}
{{- if not (regexMatch "^[A-Za-z0-9._:@-]+$" $client) -}}{{- fail (printf "identityProvider.external.clientId %q may hold only letters, digits and . _ : @ -" $client) -}}{{- end -}}
{{- $group := $e.group | default "" | toString -}}
{{- if not (trim $group) -}}{{- fail "identityProvider.external.group is required when identityProvider.mode=external (the groups claim value that admits a user, exactly as the token carries it)" -}}{{- end -}}
{{- if or (contains "," $group) (contains ";" $group) -}}{{- fail (printf "identityProvider.external.group %q must not contain a comma or a semicolon: Keystone splits the groups claim on a semicolon, so such a name could stand for two groups" $group) -}}{{- end -}}
{{- if regexMatch "[\\x00-\\x1f\\x7f\"\\\\]" $group -}}{{- fail "identityProvider.external.group must not contain a control character, a double quote or a backslash" -}}{{- end -}}
{{- /* The reader group (optional): the group whose members get the role `reader`. Same shape as the member group; it may not be the same value. */ -}}
{{- $reader := $e.readerGroup | default "" | toString -}}
{{- if $reader -}}
{{- if eq (trim $reader) (trim $group) -}}{{- fail (printf "identityProvider.external.readerGroup %q must differ from identityProvider.external.group: one group gets one role" $reader) -}}{{- end -}}
{{- if or (contains "," $reader) (contains ";" $reader) -}}{{- fail (printf "identityProvider.external.readerGroup %q must not contain a comma or a semicolon: Keystone splits the groups claim on a semicolon, so such a name could stand for two groups" $reader) -}}{{- end -}}
{{- if regexMatch "[\\x00-\\x1f\\x7f\"\\\\]" $reader -}}{{- fail "identityProvider.external.readerGroup must not contain a control character, a double quote or a backslash" -}}{{- end -}}
{{- end -}}
{{- $ttl := int ($e.sessionSeconds | default 3600) -}}
{{- if or (lt $ttl 60) (gt $ttl 3600) -}}{{- fail (printf "identityProvider.external.sessionSeconds %d must be between 60 and 3600: it is the lifetime of the Keystone token, which ends the Horizon session, and Horizon's own idle timeout is 3600 s" $ttl) -}}{{- end -}}
{{- $mod := int ($e.moduleSessionSeconds | default 60) -}}
{{- if or (lt $mod 15) (gt $mod 300) -}}{{- fail (printf "identityProvider.external.moduleSessionSeconds %d must be between 15 and 300: it is the life of the Apache module's own session, which bounds how long a user removed from the group can still fetch a Keystone token in the same browser" $mod) -}}{{- end -}}
{{- dict "issuer" $issuer "jwksUri" $jwks "clientId" $client "group" $group "readerGroup" $reader "sessionSeconds" $ttl "moduleSessionSeconds" $mod | toJson -}}
{{- end -}}

{{/*
One writer for the Keycloak of an own sign-in (identityProvider.mode own), the platform installer. From 0.6.0 this release creates none of: the
CompositionDefinition for the kind Keycloak, the CompositionDefinition for the kind KeycloakConfigKog, the Keycloak object, the KeycloakConfigKog
object. The platform installer's `keycloak` feature brings all four. An earlier release of this chart registered the two definitions (names
keycloak-operator-blueprint and keycloak-config-kog; the second has the SAME name and namespace as the installer's) and applied the two objects.
This guard refuses to render unless it can show that nothing still belongs to a definition this release is about to remove:
 - keycloak.source must be `installer`; with its own Keycloak and any other value the render is refused, saying what to set.
 - on a cluster that serves CompositionDefinition (a render without one checks nothing):
   * an "own old definition" is one named keycloak-operator-blueprint, or one for the chart .../keycloak or .../keycloak-config-kog that carries
     the Helm release annotations of THIS release. It never counts as the installer's.
   * the installer's definition for .../keycloak must exist, at 0.14.0 or later (compared as versions), and be Ready; the installer's definition
     for .../keycloak-config-kog must exist and be Ready.
   * while an own old definition exists, every application of its kind is looked at, in ALL namespaces and at EVERY version the cluster serves
     for the kind (from the CRD, from every definition of the kind, and the own versions); any carrying the old definition's name in the label
     krateo.io/composition-definition-name refuses the render, naming it. If the kind is served at no version at all, or an application can't be
     read, the render is refused as well: not being able to tell is not the same as none.
*/}}
{{- define "child-sso.keycloakDefinition.guard" -}}
{{- if not (include "child-sso.external" .) -}}
{{-   if ne ((.Values.keycloak | default dict).source | default "profile") "installer" -}}
{{-     fail "child-sso-federation 0.6.0 does not run a Keycloak of its own: with identityProvider.mode own the Keycloak is the platform installer's (its keycloak feature). Set keycloak.source to installer, and turn the installer's keycloak feature on. (The platform's selfservice-krateo passes this with childKrateo.keycloak.source installer.)" -}}
{{-   end -}}
{{-   if .Capabilities.APIVersions.Has "core.krateo.io/v1alpha1/CompositionDefinition" -}}
{{-     $list := lookup "core.krateo.io/v1alpha1" "CompositionDefinition" "" "" -}}
{{-     $items := dig "items" (list) $list -}}
{{-     $oldDefs := dict -}}
{{-     $kcOk := false -}}
{{-     $kogOk := false -}}
{{-     $bad := "" -}}
{{-     $vers := dict "Keycloak" (dict) "KeycloakConfigKog" (dict) -}}
{{-     range $cd := $items -}}
{{-       $name := dig "metadata" "name" "" $cd -}}
{{-       $url := dig "spec" "chart" "url" "" $cd -}}
{{-       $ver := dig "spec" "chart" "version" "" $cd -}}
{{-       $kind := "" -}}
{{-       if hasSuffix "/keycloak-config-kog" $url -}}{{- $kind = "KeycloakConfigKog" -}}{{- else if hasSuffix "/keycloak" $url -}}{{- $kind = "Keycloak" -}}{{- end -}}
{{-       if $kind -}}
{{-         $mine := and (eq (dig "metadata" "annotations" "meta.helm.sh/release-name" "" $cd) $.Release.Name) (eq (dig "metadata" "annotations" "meta.helm.sh/release-namespace" "" $cd) $.Release.Namespace) -}}
{{-         if regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+" $ver -}}{{- $_ := set (index $vers $kind) (printf "v%s" ($ver | replace "." "-")) true -}}{{- end -}}
{{-         if or $mine (and (eq $kind "Keycloak") (eq $name "keycloak-operator-blueprint")) -}}
{{-           $_ := set $oldDefs $name $kind -}}
{{-         else -}}
{{-           $ready := false -}}
{{-           range $c := (dig "status" "conditions" (list) $cd) -}}{{- if and (eq (dig "type" "" $c) "Ready") (eq (dig "status" "" $c) "True") -}}{{- $ready = true -}}{{- end -}}{{- end -}}
{{-           if eq $kind "KeycloakConfigKog" -}}
{{-             if $ready -}}{{- $kogOk = true -}}{{- else -}}{{- $bad = printf "%s (KeycloakConfigKog, version %s) is not Ready" $name $ver -}}{{- end -}}
{{-           else if not (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+" $ver) -}}{{- $bad = printf "%s has the version %q, which is not a version" $name $ver -}}
{{-           else if semverCompare "<0.14.0" $ver -}}{{- $bad = printf "%s is at version %s" $name $ver -}}
{{-           else if not $ready -}}{{- $bad = printf "%s (version %s) is not Ready" $name $ver -}}
{{-           else -}}{{- $kcOk = true -}}{{- end -}}
{{-         end -}}
{{-       end -}}
{{-     end -}}
{{-     if not (and $kcOk $kogOk) -}}
{{-       $what := "none is installed in this cluster" -}}
{{-       if $bad -}}{{- $what = $bad -}}{{- end -}}
{{-       fail (printf "child-sso-federation with its own Keycloak needs the platform installer's CompositionDefinitions for the kinds Keycloak (chart .../keycloak, 0.14.0 or later) and KeycloakConfigKog (chart .../keycloak-config-kog), both Ready, and this release does not register either: %s (Keycloak: %v, KeycloakConfigKog: %v). Turn on the installer's keycloak feature at a release that pins them, wait until both are Ready, then install this release again." $what $kcOk $kogOk) -}}
{{-     end -}}
{{-     range $oldName, $kind := $oldDefs -}}
{{-       $crd := lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" (printf "%ss.composition.krateo.io" ($kind | lower)) -}}
{{-       range $v := (dig "spec" "versions" (list) $crd) -}}{{- if and (eq (dig "served" false $v) true) (ne (dig "name" "" $v) "vacuum") -}}{{- $_ := set (index $vers $kind) (dig "name" "" $v) true -}}{{- end -}}
{{-       end -}}
{{-       $served := list -}}
{{-       range $v, $_ := (index $vers $kind) -}}
{{-         if $.Capabilities.APIVersions.Has (printf "composition.krateo.io/%s/%s" $v $kind) -}}{{- $served = append $served $v -}}{{- end -}}
{{-       end -}}
{{-       if not $served -}}
{{-         fail (printf "the earlier definition %s of this release still exists and the kind %s is served at no version this render can read, so it can't tell whether an application still belongs to that definition. Nothing is removed. Move the %s application to the platform installer's definition with the selfservice handover step first, then install this release again." $oldName $kind $kind) -}}
{{-       end -}}
{{-       range $v := $served -}}
{{-         $apps := lookup (printf "composition.krateo.io/%s" $v) $kind "" "" -}}
{{-         if not $apps -}}
{{-           fail (printf "the earlier definition %s of this release still exists and the %s objects at %s can't be read, so it can't tell whether an application still belongs to that definition. Nothing is removed." $oldName $kind $v) -}}
{{-         end -}}
{{-         range $a := (dig "items" (list) $apps) -}}
{{-           if eq (dig "metadata" "labels" "krateo.io/composition-definition-name" "" $a) $oldName -}}
{{-             fail (printf "the %s %s/%s (%s) still belongs to the definition %s of an earlier release of this chart. It has to be moved to the platform installer's definition by the selfservice handover step first; this release removes nothing before that." $kind (dig "metadata" "namespace" "" $a) (dig "metadata" "name" "" $a) $v $oldName) -}}
{{-           end -}}
{{-         end -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- end -}}

{{/* Refusals that apply only in identityProvider.mode external: settings of the own-Keycloak mode that would be silently ignored. */}}
{{- define "child-sso.external.guards" -}}
{{- if include "child-sso.external" . -}}
{{- $_ := include "child-sso.external.config" . -}}
{{- if .Values.tenantUser.username -}}{{- fail "tenantUser.username is set but identityProvider.mode=external: the portal identity is the platform's, this chart creates no basic-auth user. Unset tenantUser.username" -}}{{- end -}}
{{- end -}}
{{- end -}}

{{/* -------- openstack.consoleRequiresAcr: the level Horizon's console asks for at every sign-in --------
     The value, or "" when empty. It needs the platform's own Keycloak (identityProvider.mode external), where the claim `acr` is issued.
     The pattern of the schema is checked again here (a value set through --set-string or a library chart skips nothing, but the text goes
     into an Apache configuration, so it is never trusted). */}}
{{- define "child-sso.openstack.consoleRequiresAcr" -}}
{{- $l := (.Values.openstack.consoleRequiresAcr | default "") | toString -}}
{{- if $l -}}
{{- if not (regexMatch "^[A-Za-z0-9._-]{1,64}$" $l) -}}{{- fail "openstack.consoleRequiresAcr may hold only letters, digits, dot, underscore and dash (at most 64): it is written into an Apache configuration" -}}{{- end -}}
{{- if not (include "child-sso.external" .) -}}{{- fail "openstack.consoleRequiresAcr needs identityProvider.mode external: the level comes from the platform's own Keycloak" -}}{{- end -}}
{{- if not .Values.openstack.instantiate -}}{{- fail "openstack.consoleRequiresAcr is set but openstack.instantiate is false: this chart does not write the Openstack object, so the check would not exist" -}}{{- end -}}
{{- $l -}}
{{- end -}}
{{- end -}}
