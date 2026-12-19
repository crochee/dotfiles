# Security and RBAC

**Load this reference when:** designing what a CR is allowed to reference, scoping RBAC and tenancy, handling secrets, hardening webhooks, designing the supply chain (SLSA provenance, Sigstore signing, SBOM/VEX, admission image verification), or reviewing an operator that runs with cluster-wide privileges. RBAC sections cover deriving roles from call sites, namespace vs cluster scope, and escalation.


## The confused deputy

An operator holds permissions the user does not. Every field of a CR is therefore an **instruction to act with the operator's identity**, and a user who can create that CR can borrow those privileges.

| CR field | Escalation if unchecked |
|---|---|
| `spec.serviceAccountName` | run workloads as a privileged SA |
| `spec.image` | run an arbitrary image with the operator's pull secret and network position |
| `spec.volumes[].hostPath` | read the node filesystem |
| `spec.securityContext.privileged` / `hostNetwork` / `hostPID` | escape the container sandbox |
| `spec.envFrom[].secretRef` | copy any secret in the namespace into a pod the user controls |
| `spec.namespace` | create resources in a namespace the user cannot write |
| `spec.rbac` / role bindings | grant themselves permissions |
| `spec.webhookURL` | make the operator call an attacker endpoint with credentials in headers |

Mitigations, in order of strength:

1. **Do not expose the field.** If the CRD does not need `privileged`, no schema field means no path.
2. **Restrict the domain in the schema.** CEL: image registry prefix allowlist, namespace must equal the CR's namespace, `hostPath` enumerated by type.
3. **Validate references in a webhook** when the rule needs to read another object (does that SA exist, is it labelled `platform.example.com/tenant: <tenant>`).
4. **Admission policy cluster-wide** (`ValidatingAdmissionPolicy`) for rules that must apply regardless of which operator created the CR.
5. **Separate operator per tenant** when the isolation requirement is regulatory, not just hygiene.

**A CR must never be able to name a privileged ServiceAccount, a `ClusterRole`, or a `ClusterRoleBinding`.** If the product needs "bring your own SA", restrict it to SAs labelled for the purpose and validate ownership. Multi-tenant isolation patterns are in the Kubernetes multi-tenancy guide. `[MULTITEN]`

## RBAC and the token

Role derivation, verbs per path, scope and escalation are in [RBAC implementation](#rbac-implementation). Security posture:

- **The manager needs its own token** (in-cluster config); **workloads it creates usually do not** — set `automountServiceAccountToken: false` on pods unless the app calls the API.
- **No `*` verbs or resources**, no `escalate`/`bind`, `impersonate`, `nodes/proxy`, `serviceaccounts/token` create, webhook-config writes, or CSR approval/`signers`; avoid `system:auth-delegator`/`cluster-admin` (the former's non-namespaced permissions require a `ClusterRoleBinding`).
- **Watch implies read:** cache selectors and predicates reduce memory/events but **not** RBAC; `list` on Secrets returns full objects.
- **Fleet credentials multiply the blast radius:** one least-privilege identity per cluster, short-lived/rotatable credentials, explicit registration/approval, revocation on decommission; never copy a cluster-admin kubeconfig into a CR or ConfigMap. See [fleet-dr.md](fleet-dr.md).

## Secrets

- **Reference, never inline.** A secret in a CR is a secret in `etcd`, in every backup, in every `kubectl get -o yaml`, and in the audit log.
- **Never in status, events, or logs.** Condition messages and error strings are the usual leaks: an error that includes the connection string with the password is a breach.
- **Do not cache every secret.** A cluster-wide informer on `Secret` gives the controller read access to all of them and keeps them in memory. For a few named Secrets use `client.Options.Cache.DisableFor` (or `APIReader`) with `get` + `resourceNames`; `DisableFor` only bypasses client reads, so ensure no `For`/`Owns`/`Watches`/index still creates an informer for `Secret`. If an informer is unavoidable, scope the cache by namespace and label, and prefer a `PartialObjectMetadata` watch for existence/change signals without the payloads. Remember the cache selector does not narrow RBAC: the SA still needs `list;watch` on the whole type in scope. `[CACHE]`
- **Rotation:** re-read the secret on each reconcile that uses it (cheap through the cache), or watch it and requeue the CRs that reference it via an index. A secret captured in a struct field at startup never rotates.
- **`immutable: true`** on secrets you generate prevents accidental edits, but it is irreversible and blocks rotation: `data` can no longer be changed, and immutability cannot be unset. Use it only when recreation is part of the rotation story (delete/recreate the Secret and restart/update consumers); never for rotating credentials without that path implemented and tested.
- **Encryption at rest** is a cluster setting; an operator that stores credentials must document the dependency rather than assume it.

## Webhooks

A webhook is an availability dependency on every write to its resources. Treat it like a public API:

- **TLS with a rotating cert**, and a reload path that does not require a restart loop: cert-manager into the webhook Secret plus `caBundle` injection, or a controller that rewrites the `ValidatingWebhookConfiguration`.
- **`timeoutSeconds` defaults to 10 s (allowed range 1–30) and must stay below the API server's request timeout (`--request-timeout`, default 60 s).** Set it from your webhook latency SLO and alert before it expires; a slow webhook turns into failed writes, including the controller's own status updates.
- **`failurePolicy` is a written decision**: `Fail` protects the invariant and can take the resource type down; `Ignore` keeps writes flowing and admits invalid objects.
- **Do not expose the webhook port through the ingress.** Only the API server is the intended caller; a public endpoint is reachable by anyone with network access unless you configure webhook client authentication (existing kubeconfig-based client auth or KEP-6060).
- **Bound the payload.** The API server limits request size, but a webhook that decodes a large object into `map[string]any` and walks it can still burn CPU; validate with typed structs and reject early.
- **Idempotent, side-effect-free handlers** (`sideEffects: None`); a webhook that writes to the cluster can deadlock admission.

## Denial of service through the API

- **Huge CRs**: cap list sizes and string lengths in the schema; a CR with a 10 MB `spec.items` is an `etcd` object limit problem and a reconcile latency problem.
- **Expensive CEL**: a rule over a large list costs per element; keep rules O(fields), and reject list sizes that make the rule quadratic.
- **Unbounded external calls in reconcile**: every outbound call needs a timeout and a circuit breaker, or a slow dependency stalls the worker and the queue.
- **A reconcile that lists without a selector** across a large cluster: memory and API pressure from a single object.

## Supply chain: source, build, artifacts, admission

A controller has cluster-wide write access and runs with a privileged service account: it is the highest-value artifact in the cluster. A signature proves *who signed* an artifact; **provenance proves how and from what source it was built**, and **policy at admission decides whether the cluster accepts it**. Treat those as three separate controls.

### Source and build (SLSA v1.2)

SLSA v1.2 (current Approved spec) has two tracks, each with levels; do not mix them into one number. `[SLSA]`

| SLSA track | Levels | What it buys |
|---|---|---|
| **Build** | L0 none; **L1** provenance exists (how it was built); **L2** signed provenance generated by a hosted build platform; **L3** hardened build platform where build steps cannot influence provenance or reach its signing key | L1 documents the build; L2 prevents tampering after the build; L3 prevents tampering during the build |
| **Source** | L1 version-controlled source; L2 preserves history and generates source provenance; L3 enforces organizational technical controls; L4 requires two-party review of protected-branch changes by two trusted persons | Confidence that the tested commit is the built commit and changes went through controls |

- **Protected source:** branch protection/rulesets, required reviews, signed tags/commits where supported, no direct pushes to release branches, CODEOWNERS for build files. This maps to SLSA Source L2–L4; declare the level you actually meet.
- **Build without credentials and isolate the provenance step.** GitHub Actions: declare top-level `permissions: {}` or `contents: read` (or `read-all`; there is no `read-only` value), pin third-party actions by full commit SHA, grant `id-token: write` only to the job that produces provenance, build with no registry credentials, and use a reusable provenance workflow whose file path is a pinned signing identity (`subject` in the OIDC certificate). Use `actions/attest-build-provenance` for SLSA Build L3; do not let the build script write its own "higher-level" provenance.
- **Provenance policy is configuration, not trust.** Declare allowed signer identities, trusted builder IDs, allowed source repositories and claimed level, and evaluate with the SLSA verifier. A provenance predicate is self-asserted unless signed by a trusted builder at a trusted level; a `PASSED` status alone is not enough.
- **Reproducible builds make the digest checkable independently:** pinned Go toolchain and `go.sum`, `-trimpath`, `-buildvcs` (commit recorded), no timestamps/locals in output, deterministic ldflags, `CGO_ENABLED=0`, and build in a clean ephemeral environment. Record build parameters/inputs in provenance.
- **Multi-arch:** attest each platform image/manifest, not only the index. If a manifest list has no provenance of its own, its level is the **lowest** level of its platform images; container runtimes still pull platform images.
- **Attestations are bound to digests and immutable.** Produce one provenance/attestation set per artifact digest, store as OCI 1.1 referrers or alongside the image, retain per policy, and never overwrite an attestation for an existing digest — rebuild under a new digest instead. `[SLSA]`

### Artifacts and attestations

- **Pin image digest in every manifest and install artifact**, not only in the release notes; tags are mutable. The operator's controller image should be deployed as `repo/image@sha256:…`.
- **Publish an SBOM** (SPDX 3 or CycloneDX) and a **VEX** document (e.g. OpenVEX) for vulnerability findings you have assessed as not exploitable. Bind VEX statements to the image digest and SBOM component/version, record assessment time, and re-evaluate stale statements as scanners/CVEs update (VEX has no built-in expiry). SBOM answers "what is inside"; VEX answers "what did we decide about this CVE"; neither replaces provenance.
- **Sign and attach as OCI referrers** (provenance, SBOM, VEX, verification summary, build-environment attestation). `cosign tree <image>` shows what is attached; `cosign verify-attestation --type …` checks a specific predicate.
- **SLSA Verification Summary Attestation (VSA)** lets a distributor evaluate provenance once and publish a concise signed result. Kubernetes' image promoter has published signed VSAs for `registry.k8s.io` images since October 2026; verify the VSA signature, **artifact subject digest, predicate type (`https://slsa.dev/verification_summary/v1`), `resourceUri`, signer identity, verifier ID, `PASSED`, and claimed `verifiedLevels`** (e.g. `SLSA_BUILD_LEVEL_3`). `PASSED` alone can include `SLSA_BUILD_LEVEL_UNEVALUATED`; a policy added after promotion does not retroactively create a summary; images promoted before October 2026 may lack one, so roll out a requirement in logging mode first. `[VSA]`

```console
cosign verify registry.example.com/thing-operator@sha256:… \
  --certificate-identity "https://github.com/acme/thing-operator/.github/workflows/provenance.yml@refs/tags/v1.2.3" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com"

cosign verify-attestation registry.example.com/thing-operator@sha256:… \
  --type slsaprovenance1 \
  --certificate-identity "https://github.com/acme/thing-operator/.github/workflows/provenance.yml@refs/tags/v1.2.3" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" | jq -e …
```

### Sigstore: what keyless signing proves

- **Keyless model:** Fulcio issues a short-lived certificate bound to an OIDC identity; Rekor is an append-only transparency log; the Trust Root is distributed via TUF. The signature proves the holder of the identity signed the artifact at that time, and transparency makes misissuance/forgery detectable. `[SIGSTORE]`
- **It does not prove the artifact is safe, from a trusted repository, or built at SLSA L3.** That is what provenance, source policy, and your verification policy add.
- **For keyless signing, always pin issuer + subject identity** (`--certificate-oidc-issuer`, `--certificate-identity` or a bounded regexp); accepting any signature identity is not a policy. Key-based verification with a pinned key/KMS identity is valid, provided key custody and rotation are defined. Verify transparency log entries for keyless signatures (`insecureIgnoreTlog: false`; never disable in production).
- **Trust root and offline clusters:** ship/mirror the Sigstore TUF root and trust material; use OCI signatures/attestations with a local registry; if policy allows, key-based/KMS signing with rotation is a fallback, but document why keyless was rejected and how keys are protected.
- **Monitor your identity's Fulcio certificate transparency and Rekor logs** for unexpected signing events from your OIDC identity; the CA does not monitor on your behalf. `[SIGSTORE]`
- **Cosign v3** defaults to the Sigstore protobuf bundle and OCI 1.1 referrer format; **v2.5+** can opt in for `cosign attest` with `--new-bundle-format`, and **v2.6+** for `sign`/`verify`. Pin cosign ≥2.6 or v3 in CI and admission.

### Enforce at admission, not only in CI

CI signing is advisory unless the cluster refuses unsigned/untrusted images. Signing a good image does not stop someone pushing another tag or digest to the registry.

- **Kyverno `ImageValidatingPolicy`** (stable in Kyverno v1.20, CEL-based) and **Sigstore `policy-controller` `ClusterImagePolicy`** verify image signatures and attestations at admission. Use Kyverno's `validationConfigurations` (`mutateDigest: true`, `verifyDigest: true`, `required: true`) or enforce digest-pinned Pods to close the tag→digest TOCTOU window. `[KYVERNO]` `[POLICYCTRL]`
- **Policy shape:** match images by registry/repository; require keyless identity + issuer (and Fulcio extensions such as source repo/runner environment); require provenance type/builder/source repo and minimum SLSA level (e.g. L3 for node agents/privileged controllers); optionally require SBOM/VEX and reject vulnerabilities above policy; use `warn`/audit mode first, then enforce with a documented break-glass path.
- **Multi-arch:** evaluate the platform image the runtime will pull, not only the index; test an unsigned tag, wrong signer, wrong builder, downgraded level, and a valid image with Kyverno CLI/policy tests and kind — envtest cannot verify signatures or run admission policy engines.
- **Protect the verifier itself:** policies and trust roots are security-critical; restrict who can edit Kyverno/policy-controller CRDs/webhook configs, sign policy bundles, pin the policy engine image, and monitor denials/failures. `[K8SAPI]`
- **In-cluster runtime verification option:** an NRI supply-chain plugin or equivalent can verify before container creation; it complements admission (covers bypassing admission) but adds a runtime dependency — choose one enforcement point with clear coverage.

## Admission hardening: webhook auth and static policies

- **Webhook-bound token issuance (alpha, Kubernetes 1.38, KEP-6060, gate `APIServerWebhookAuthenticationToken`).** By default kube-apiserver does not authenticate itself to admission webhooks; existing kubeconfig-based webhook client auth is opt-in. Without a webhook's own authentication, anyone with network access can POST a forged `AdmissionReview` (the CVE-2025-1974 ingress-nginx class). The 1.38 alpha implements **token issuance** via `TokenRequest`: set `.spec.boundObjectRef` to a `ValidatingWebhookConfiguration`/`MutatingWebhookConfiguration`, `.spec.attestations.admissionReviewAPIGroups` to one API group or `*`, a single `.spec.audiences` entry matching the webhook endpoint, and `.spec.expirationSeconds` ≤ 600. The requester needs `create` on `serviceaccounts/token` for the target ServiceAccount; the ServiceAccount named in the `TokenRequest` needs `attest` on `authentication.k8s.io` resource `admissionReviewAPIGroups` with `resourceNames` set to the group or `*` (grant `*` only where required). Automatic token acquisition/presentation by kube-apiserver/aggregated API servers is **not** part of this alpha; a webhook-side verification helper ships in 1.38 as `k8s.io/component-helpers/auth/admission` (callers still acquire/present tokens or use `TokenReview`, whose `.status.user.extra` carries the webhook binding and `attestation.authentication.kubernetes.io/admissionReviewAPIGroups`). Admission webhooks only. `[WHKEP]`
- **Manifest-based admission control (alpha 1.36, beta 1.37).** Gate `ManifestBasedAdmissionControlConfig` is enabled by default since 1.37, but behavior is opt-in via `staticManifestsDir` in the `AdmissionConfiguration` passed with `--admission-control-config-file`. It loads `ValidatingAdmissionPolicy`, `MutatingAdmissionPolicy`, and webhooks from API-server host files, active from startup, independent of etcd, and can intercept updates/deletes of admission-configuration objects themselves. Names must end in `.static.k8s.io`; policies cannot use `paramKind`/`paramRef` and webhooks must use `clientConfig.url` (no Service); API-based objects may not use that suffix while the gate is enabled. `staticOrder` exists only from Kubernetes 1.38 — setting it before all API servers are 1.38+ prevents 1.37 servers from starting. Protect a small reviewed baseline (deny privileged, protect policy objects, require signatures); leave tenant policies API-based. `[MBAC]`
- **Webhooks remain an availability dependency:** TLS rotation, short `timeoutSeconds`, `failurePolicy` decision, `matchPolicy: Equivalent`, no ingress exposure, and idempotent handlers ([architecture.md](architecture.md)). `[K8SAPI]`

## Runtime hardening for the controller and its children

- **Pod Security Standards `restricted`** as the baseline (enforce on the operator namespace; audit/warn during migration): `runAsNonRoot`, `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, `seccompProfile: RuntimeDefault`, no privilege escalation, no host namespaces/paths. `[PODSEC]`
- **Minimal image:** distroless/scratch, non-root UID, read-only root filesystem, no shell/package manager, pinned base digest; set `terminationMessagePolicy` and resource limits.
- **ServiceAccount token hygiene:** `automountServiceAccountToken: false` unless the pod talks to the API; modern clusters mount a projected, time-bound token by default, not a legacy Secret token. When needed, use an explicit projected token with a narrow `audience`/`expirationSeconds`, never a long-lived Secret token or a cluster-admin kubeconfig.
- **NetworkPolicy:** default-deny ingress/egress in tenant and operator namespaces; allow DNS, API server, metrics scrape, and the operator's required external endpoints; block cloud metadata `169.254.169.254` unless explicitly needed. The operator should not have broad internet egress by default.
- **Dependencies are API surface:** `controller-runtime`, `client-go`, and Kubernetes libraries track cluster skew; pin them and follow the supported skew policy. Run `govulncheck`/OSV scanning, track the Kubernetes CVE feed, rebuild for base-image fixes, and record VEX decisions for accepted findings.
- **OLM bundle permissions are code:** the CSV's `permissions`/`clusterPermissions` are the RBAC a user reviews before install; generate them from markers so they cannot drift. `[RBAC]`

## Compliance and audit

Technical audit logging, retention, audit policy, compliance evidence and data-protection duties are in [compliance.md](compliance.md). Security-relevant obligations: audit writes to your CRDs and children, alert on unexpected subjects writing CRs or the operator SA performing verbs outside its design, monitor webhook/policy configuration changes, and keep the policy/admission objects tamper-resistant via manifest-based policy.


## RBAC implementation



The controller's role is the blast radius of a bug in the controller. Derive it from call sites, generate it from markers, and review the generated file — the marker is what you meant, the YAML is what the API server enforces.

### From markers to a role

Go/kubebuilder uses `+kubebuilder:rbac` markers next to the reconciler; `make manifests` (or `controller-gen rbac:roleName=...`) writes `config/rbac/role.yaml`.

```go
// +kubebuilder:rbac:groups=example.com,resources=things,verbs=get;list;watch
// +kubebuilder:rbac:groups=example.com,resources=things/status,verbs=get;update;patch
// +kubebuilder:rbac:groups=example.com,resources=things/finalizers,verbs=update
// +kubebuilder:rbac:groups=apps,resources=deployments,verbs=get;list;watch;create;delete
```

Facts that trip people up:

- **`resources` and `subresources` are separate rules.** A `.../status` rule grants nothing on the parent object, and `get` on the parent does not imply `update` on its status.
- **`.../finalizers` with `verbs=update` is the grant required to set `ownerReferences[].blockOwnerDeletion` on a dependent pointing at that owner** (`OwnerReferencesPermissionEnforcement`; controller-runtime sets this by default). Adding/removing a finalizer on the object itself is an `update`/`patch` on the parent resource.
- **A marker without a matching call is a lie the diff will not catch.** Read the generated YAML against the code, not against your intent.
- **`config/rbac/role.yaml` is generated, never hand-edited.** A hand edit is overwritten at the next `make manifests`, and the marker set is then the only truth — which is why the marker set must be complete.
- Marker changes without regenerating produce a cluster-only failure: local tests use the fake client, which ignores RBAC entirely. That is the most common "works here, forbidden there".

For Rust there is no marker mechanism: the role is a manifest you write. Keep it next to the controller source and review it with the same questions below.

### Which verbs a path needs

|Call |Needed |
|---|---|
|`Get` on the CR through the cache-backed client |`list`, `watch` on the CR (the informer calls List/Watch; `get` is still conventional and needed for direct reads) |
|`Get` on the CR through `APIReader` / `DisableFor` / unstructured |`get` on the CR resource |
|`List` with a field index |`list`, `watch` on the CR; the index is local |
|`Patch`/`Update` the CR's status |`update`, `patch` on `<resource>/status` |
|Add or remove a finalizer |`update` (or `patch`) on the CR resource; plus `update` on `<resource>/finalizers` if children set `blockOwnerDeletion` |
|`Create` a child |`get`, `create` on the child |
|`CreateOrUpdate` / `Apply` a child |`get`, `create`, `patch` on the child |
|`Delete` a child |`delete` on the child, plus `get` to confirm |
|Watch a child to map it back to CRs |`list`, `watch` on the child |
|Read a referenced Secret or ConfigMap (direct) |`get` on that resource, ideally with `resourceNames`; `resourceNames` also works for `list`/`watch` only when the request carries a matching `metadata.name` field selector |
|Read a referenced Secret or ConfigMap through the cache |`list`, `watch` on the resource in the cache's namespace/scope; a default informer does not send `metadata.name` field selectors, so `resourceNames` alone does not authorize it (a single-name `ByObject.Field` cache can) |
|`deletecollection` (e.g. `DeleteAllOf`) |requires the `deletecollection` verb on the resource; `delete` does not imply it, and `resourceNames` cannot restrict it — prefer explicit per-object deletes |

**`list` and `watch` are the price of the cache.** `controller-runtime` registers an informer for every type the cache serves, even when the code only calls `r.Get()`. A controller whose RBAC grants only `get` fails at startup with `forbidden` on list/watch — local tests use the fake client and never see it. Every type the controller watches is also held in memory in full (and `list` returns the full objects, so `list` on Secrets is read access to every Secret in scope). Cache `ByObject` label/field/namespace selectors reduce memory, **not** RBAC: the service account still holds `list;watch` on the type.

**`resourceNames` nuance:** it is honoured for `list`/`watch` only with a matching `metadata.name` field selector (a default informer does not send one), never restricts top-level `create`/`deletecollection`, and an empty list matches everything. For named Secrets, avoid the informer: `DisableFor` + `APIReader` with `get` + `resourceNames`; see [performance.md](performance.md) and [Secret handling](#secrets).

### Scope

|Situation |Role kind |Why |
|---|---|---|
|CR is namespaced and the operator runs per namespace |`Role` + `RoleBinding` |smallest possible; the controller can only exist there |
|CR is namespaced but the operator is installed once and reconciles all namespaces |`ClusterRole` + `ClusterRoleBinding` for reads; a namespaced `Role` for writes is not possible without a per-namespace bootstrap, so write verbs stay in the ClusterRole and the code confines itself to the CR's namespace |the controller must see events everywhere to do its job |
|CR is cluster-scoped |`ClusterRole` + `ClusterRoleBinding` for everything it touches |scope follows the resource |
|CRs can be namespaced or cluster-scoped via a shared parent |the union |the code must handle both paths |

A cluster role for reads is a normal cost, but a cluster role for writes on a namespaced operator means a bug can rewrite any namespace. If the CR's spec can express "only my namespace", enforce that in the controller and say so in the review.

### Escalation

The API server refuses to create a role that grants more than the creator has, unless the creator holds `escalate` (for rules) or `bind` (for role bindings). A controller that creates RBAC for other users is therefore limited by its own permissions — and it must also limit what it copies from user input. Copying a `ClusterRole` reference from a CR into a `RoleBinding` is privilege escalation handed to whoever can write the CR; validate an allow-list of role names instead.

Reviewers should be able to answer, for every rule:

- Which function calls this verb?
- Why is the scope cluster-wide — is the CR cluster-scoped, or is this convenience?
- Could `resourceNames` replace the broad rule? (For `get`/`update`/`patch`/`delete` on named objects, or `list`/`watch` only with a matching `metadata.name` field selector; never top-level `create`/`deletecollection`; empty list = all.)
- Is `secrets` read? If so, which secret, and what stops a CR from naming another tenant's?
- Is there a rule with `*` in groups, resources or verbs? `*` in `verbs` survives review and then silently widens when a new verb is added to Kubernetes.
- Does the service account have `create` on `roles`/`clusterroles` or `patch` on `serviceaccounts`? Those are escalation paths.
- High-risk verbs to check explicitly: `get` on `nodes/proxy` (kubelet API, bypasses admission/audit), `create` on `serviceaccounts/token` (mint tokens), `attest` on `authentication.k8s.io` resource `admissionReviewAPIGroups` (with `create` on `serviceaccounts/token`: webhook-bound token issuance, KEP-6060), write on `validatingwebhookconfigurations`/`mutatingwebhookconfigurations`, `certificatesigningrequests/approval` or `signers`, and `aggregationRule` on a ClusterRole it can create or edit.
- If `system:auth-delegator` or `cluster-admin` is granted, is it a **ClusterRoleBinding** (a namespaced RoleBinding does not grant the non-namespaced TokenReview/SubjectAccessReview permissions) and why is it needed?

### Checklist

- Every verb in the generated role maps to a call site; every call site is covered by a verb.
- Every type read through the cache has `list` and `watch`; direct-only reads (`APIReader`, `DisableFor`, unstructured) have `get` and avoid broad `list` where possible.
- Cache selectors are not being mistaken for RBAC scope; any `resourceNames` on `list`/`watch` is paired with a matching `metadata.name` field selector (and not an empty list).
- Status subresources have their own rules; `<resource>/finalizers` `update` is needed for `blockOwnerDeletion` on owner references (finalizer metadata itself is updated on the parent resource).
- The role was regenerated after the marker change, and the diff was reviewed.
- Cluster-scoped rules are justified by the CR's scope, not by convenience.
- No `*` verbs, no unused resources, no `secrets` access beyond a named need.
- A controller that mints RBAC uses an allow-list rather than copying user-provided rules.

## Sources

| Tag | Source |
|---|---|
| `[RBAC]` | RBAC good practices — https://kubernetes.io/docs/concepts/security/rbac-good-practices/ |
| `[K8SAPI]` | Admission webhooks and policy — https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/ |
| `[PODSEC]` | Pod Security Standards — https://kubernetes.io/docs/concepts/security/pod-security-standards/ |
| `[MULTITEN]` | Multi-tenancy isolation — https://kubernetes.io/docs/concepts/security/multi-tenancy/ |
| `[CACHE]` | "How the controller-runtime Cache Actually Works" — https://kubernetes.io/blog/2026/07/29/controller-runtime-cache-explained/ |
| `[SLSA]` | SLSA specification v1.2 (Build and Source tracks, provenance, distribution) — https://slsa.dev/spec/v1.2/ |
| `[VSA]` | Kubernetes Contributors, "One Signed Answer: SLSA Verification Summaries for registry.k8s.io Images" (2026) — https://www.kubernetes.dev/blog/2026/10/28/registry-k8s-io-verification-summaries/ |
| `[SIGSTORE]` | Sigstore security model — https://docs.sigstore.dev/about/security/ |
| `[KYVERNO]` | Kyverno `ImageValidatingPolicy` — https://kyverno.io/docs/policy-types/image-validating-policy/ |
| `[POLICYCTRL]` | Sigstore policy-controller — https://docs.sigstore.dev/policy-controller/overview/ |
| `[WHKEP]` | KEP-6060 / Kubernetes docs, authenticating to admission webhooks (token issuance only) — https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/#authenticating-to-admission-webhooks |
| `[MBAC]` | Manifest-Based Admission Control (beta 1.37) — https://kubernetes.io/docs/reference/access-authn-authz/manifest-admission-control/ |
| `[AUDIT]` | Kubernetes Auditing — https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/ |
