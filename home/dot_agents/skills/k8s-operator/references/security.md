**Load this reference when:** designing what a CR is allowed to reference, scoping RBAC and tenancy, handling secrets, hardening webhooks, or reviewing an operator that runs with cluster-wide privileges.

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

**A CR must never be able to name a privileged ServiceAccount, a `ClusterRole`, or a `ClusterRoleBinding`.** If the product needs "bring your own SA", restrict it to SAs labelled for the purpose and validate ownership.

## RBAC and the token

RBAC generation and review are covered in [rbac.md](rbac.md); the security-relevant rules:

- **The manager needs its own token** (in-cluster config). The **workloads it creates usually do not**: set `automountServiceAccountToken: false` on pods unless the app talks to the API.
- **No `*` verbs or resources**, no `secrets` read cluster-wide, no `escalate`/`bind` on roles, no `impersonate`.
- **Cluster-scoped watch implies cluster-scoped read** of whatever it watches — the cache is a permission too. Scope the cache by namespace or label and the RBAC to match.
- **A `RoleBinding` to `system:auth-delegator` or `cluster-admin`** in a controller manifest is a finding, not a shortcut.

## Secrets

- **Reference, never inline.** A secret in a CR is a secret in `etcd`, in every backup, in every `kubectl get -o yaml`, and in the audit log.
- **Never in status, events, or logs.** Condition messages and error strings are the usual leaks: an error that includes the connection string with the password is a breach.
- **Do not cache every secret.** A cluster-wide informer on `Secret` gives the controller read access to all of them and keeps them in memory; scope the cache by label or namespace and read the rest through `APIReader`.
- **Rotation:** re-read the secret on each reconcile that uses it (cheap through the cache), or watch it and requeue the CRs that reference it via an index. A secret captured in a struct field at startup never rotates.
- **`immutable: true`** on secrets you generate prevents accidental edits that break a running workload.
- **Encryption at rest** is a cluster setting; an operator that stores credentials must document the dependency rather than assume it.

## Webhooks

A webhook is an availability dependency on every write to its resources. Treat it like a public API:

- **TLS with a rotating cert**, and a reload path that does not require a restart loop: cert-manager into the webhook Secret plus `caBundle` injection, or a controller that rewrites the `ValidatingWebhookConfiguration`.
- **`timeoutSeconds` shorter than the API server's request timeout** (default 10 s); a slow webhook turns into failed writes, including the controller's own status updates.
- **`failurePolicy` is a written decision**: `Fail` protects the invariant and can take the resource type down; `Ignore` keeps writes flowing and admits invalid objects.
- **Do not expose the webhook port through the ingress.** Only the API server calls it; a public endpoint is an unauthenticated admission surface.
- **Bound the payload.** The API server limits request size, but a webhook that decodes a large object into `map[string]any` and walks it can still burn CPU; validate with typed structs and reject early.
- **Idempotent, side-effect-free handlers** (`sideEffects: None`); a webhook that writes to the cluster can deadlock admission.

## Denial of service through the API

- **Huge CRs**: cap list sizes and string lengths in the schema; a CR with a 10 MB `spec.items` is an `etcd` object limit problem and a reconcile latency problem.
- **Expensive CEL**: a rule over a large list costs per element; keep rules O(fields), and reject list sizes that make the rule quadratic.
- **Unbounded external calls in reconcile**: every outbound call needs a timeout and a circuit breaker, or a slow dependency stalls the worker and the queue.
- **A reconcile that lists without a selector** across a large cluster: memory and API pressure from a single object.

## Supply chain for a controller

- **Pin by digest**, verify signatures at admission (`cosign` + policy-controller/Kyverno), and publish an SBOM — a controller runs with cluster-wide write access, so it is the highest-value image in the cluster.
- **Minimal image**: distroless or scratch, non-root, read-only root filesystem, `seccompProfile: RuntimeDefault`, all capabilities dropped, no shell.
- **Dependencies are API surface**: `controller-runtime`, `client-go`, and the Kubernetes libraries track cluster skew; pin them and follow the supported skew policy.
- **OLM bundle permissions are code**: the CSV's `permissions`/`clusterPermissions` are the RBAC a user reviews before install; generate them from markers so they cannot drift.

## Audit

- Enable audit logging for writes to your CRDs and to the resources the controller writes; the audit log is the only record of who changed what when a CR is the attack vector.
- Alerts on: writes to your CRD by unexpected subjects, the controller's SA performing verbs outside its design, and webhook configuration changes.

## Sources

| Tag | Source |
|---|---|
| `[RBAC]` | RBAC good practices — https://kubernetes.io/docs/concepts/security/rbac-good-practices/ |
| `[K8SAPI]` | Admission webhooks and policy — https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/ |
| `[PODSEC]` | Pod Security Standards — https://kubernetes.io/docs/concepts/security/pod-security-standards/ |
| `[K8SAPI]` | Multi-tenancy isolation — https://kubernetes.io/docs/concepts/security/multi-tenancy/ |
