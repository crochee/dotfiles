---
name: k8s-operator
description: "Delivers a Kubernetes operator that converges on every run: structural CRDs, level-triggered reconcile, safe finalizers, least-privilege RBAC, envtest/kind/chaos-proven behaviour, and an upgrade path that keeps stored objects readable. Use when writing, reviewing, testing, debugging, or shipping a controller (kubebuilder/controller-runtime or kube-rs), designing a CRD API, adding a webhook or conversion, or proving reconcile behaviour with envtest. Not for cluster administration, Helm-only chart work, or RBAC escalation auditing. 中文：写/审 controller、CRD/版本/转换、reconcile、finalizer、RBAC、envtest/kind/混沌测试、升级与发布。"
license: MIT
metadata:
  version: "2.0.0"
---

# Kubernetes Operator

An operator is a control loop over an API you own. Its job is not to execute a script once; it is to make the cluster's observed state match the declared state, on every event, in any order, forever — including after a crash mid-way, a user edit, an out-of-band deletion, and a version upgrade.

Two consequences drive every rule here:

- **Level-triggered, not edge-triggered.** The request names an object; it does not say what changed. Re-read, recompute the whole desired state, and converge.
- **The API is the product.** Users keep the CRD after your controller is gone. Schema, defaults, validation, versioning and status are contracts enforced by the API server — the only checks that cannot be bypassed by a client.

## When to Use

Three modes:

- **Author** — a new CRD and controller, a new kind in an existing operator, a webhook, or a conversion path.
- **Review** — read an existing operator for correctness: reconcile shape, ownership and drift, finalizer ordering, RBAC breadth, CRD evolution, test layers, upgrade safety.
- **Debug** — chase one symptom: a hot loop, a deletion that never finishes, flapping conditions, a CR the API server rejects, a controller that works in envtest and breaks in kind.

## Workflow

1. **Fix the API contract.** Version, schema shape, defaults, required fields, immutability, status subresource, printer columns, conditions. Write the CRD before the controller. *Exit:* `controller-gen` output applies to envtest, and a sample CR round-trips. → [crd.md](references/crd.md)
2. **Decide ownership and identity.** Who owns each child, how names are derived (deterministic), what happens when a child is deleted or adopted by someone else, and which fields are the controller's to write. *Exit:* every child is traceable to one owner and one field manager. → [reconcile.md](references/reconcile.md)
3. **Shape the reconcile.** Read the CR, compute desired state, diff, write, set conditions once, return. Choose SSA or patch per resource, the requeue policy per branch, and the error class per failure. *Exit:* a second reconcile from a settled state performs zero writes. → [reconcile.md](references/reconcile.md)
4. **Prove it at the right layer.** Fake client for branch logic, envtest for API semantics, kind for workloads and garbage collection, chaos for drift repair. *Exit:* every risk names its owning layer; no API-semantics assertion sits on the fake client. → [testing.md](references/testing.md)
5. **Harden the edge.** Least-privilege RBAC from markers, webhook TLS and `failurePolicy`, input limits, secret handling, and tenancy boundaries. *Exit:* RBAC diff is explainable line by line; each negative path is tested. → [rbac.md](references/rbac.md), [security.md](references/security.md)
6. **Make it observable.** Conditions with stable reasons, events on state transitions (not on every pass), metrics for reconcile rate/errors/duration, and a triage playbook. *Exit:* a stuck object is diagnosable from `kubectl describe` plus two metrics. → [observability.md](references/observability.md)
7. **Ship and upgrade.** Image and packaging, CRD apply order, storage-version migration, OLM/bundle if distributed, and a tested upgrade from the previous release. *Exit:* upgrade test passes with `status.storedVersions` clean; rollback path is written down. → [shipping.md](references/shipping.md)

## Quick Decisions

| API evolution need | Choice |
|---|---|
| Field still in design, no consumer | stay `v1alpha1`; change freely |
| One or two consumers, schema settling | `v1beta1` + deprecation warnings on removals |
| External consumers | `v1`, additive only; new version for anything else |
| Rename or restructure a stored field | new version + hub/spoke conversion + round-trip test |
| Cross-field invariant, no external state | CEL `x-kubernetes-validations` |
| Invariant needing another object or a call | validating webhook or reconcile-time condition — never CEL |
| Same invariant for every resource in the cluster | `ValidatingAdmissionPolicy` instead of shipping a webhook |

| Write path | Use when |
|---|---|
| Server-side apply (`client.Apply`, stable field owner) | the controller owns specific fields and other actors own others |
| Merge/JSON patch | a narrow, computed change; fewer conflicts than a full update |
| Full `Update` | only when you truly own the whole object; expect `Conflict` |
| `Create` + treat `AlreadyExists` as success | deterministic child names, adoption not required |
| Adopt an existing object | only with an explicit, tested ownership check (labels + owner refs) |

| Test layer | Proves | Cannot prove |
|---|---|---|
| Unit + fake client | branching, idempotency, requeue decisions, error paths | defaulting, pruning, CEL, conversion, GC, RBAC |
| `envtest` (real apiserver + etcd) | schema, defaults, CEL, immutability, status subresource, `generation`, finalizer blocking | kubelet/scheduler/GC: no pods, no cascade deletion |
| `kind` | real image, workloads, owner-ref GC, upgrade rollout, RBAC enforcement | fast localisation — failures are minutes away |
| `operator-chaos` | drift repair after tampering, RBAC loss, finalizer blockage, leader-election disruption | whether your design is right |

| Watch / queue concern | Answer |
|---|---|
| Child changes must trigger the parent | `Owns(&appsv1.Deployment{})` (owner refs give the mapping for free) |
| A non-owned object affects the parent | `Watches(..., handler.EnqueueRequestsFromMapFunc(...))` + an index |
| Only some updates matter | `predicate.GenerationChangedPredicate`, `LabelChangedPredicate`, or a custom filter |
| Too many reconciles on a busy cluster | cache `ByObject` label selector + `MaxConcurrentReconciles` from measurement |
| Retry storm on a permanent failure | return success + `Ready=False` with a stable reason; errors are for transients |
| Multiple replicas | leader election with a dedicated `Lease`; webhooks and probes stay ungated |

## Output Contract

| Deliverable | Must contain |
|---|---|
| CRD | The applied manifest, its schema decisions (required/optional, defaults, CEL rules), and the version policy. |
| Reconcile | The ownership table (child → owner ref → field manager) and the return policy per branch. |
| Tests | For each layer used: the command, the failure it would catch, and what it cannot prove. |
| Commands | Quoted output of the Verification Checklist for the current tier. |
| Upgrade | The previous version, the migration step, and the `storedVersions` check after rollout. |

## Guardrails

- **Re-read the CR inside reconcile** — never trust the object from the event; a deleted object is a successful reconcile. `[K8SAPI]`
- **Second reconcile writes nothing** — create-then-`AlreadyExists`, patch-by-diff or SSA, delete-then-`NotFound`; a non-idempotent write is a hot loop with extra steps. `[CRT]`
- **Never mutate an object from the cache** — the shared informer cache hands out pointers; `DeepCopy` before any change. `[CRT]`
- **No `time.Sleep` and no goroutine without a stop** — return `RequeueAfter`; background work gets a context and a deadline. `[CRT]`
- **One status write per pass, only when it differs** — no changing timestamps in status, no per-item writes. `[K8SAPI]`
- **Permanent failure is a condition, not an error** — `Ready=False` with a stable `reason`; returning errors for a bad spec burns the backoff rate limiter and floods events. `[K8SAPI]`
- **Finalizers are added before external state exists, removed only after cleanup is confirmed** — and cleanup must be idempotent and bounded. `[K8SAPI]`
- **The flow of ownership is explicit** — never adopt a child you did not create without checking labels and owner refs; never fight another controller over one field. `[K8SAPI]`
- **`spec` is user-owned; the controller writes `status` only** — and `metadata` fields it owns (finalizers, labels it documents). `[K8SAPI]`
- **RBAC is generated from markers and reviewed as a diff** — no `*` verbs, no cluster-wide write unless the design says so. `[RBAC]`
- **Webhooks must have a `failurePolicy` you chose** and a TLS certificate that rotates without a restart loop. `[K8SAPI]`
- **CRDs are applied before the controller that uses them**, and a stored version is never dropped until `storedVersions` is clean. `[K8SAPI]`

## Review Mode

| Check | How to verify | Source |
|---|---|---|
| Reconcile re-reads and handles `NotFound` | read the first 20 lines of `Reconcile` | `[CRT]` |
| Idempotent: second pass zero writes | interceptor counting writes, or an envtest diff of `resourceVersion`s | `[CRT]` |
| No cached object mutated | grep `DeepCopy` before assignments; review list loops | `[CRT]` |
| Requeue policy per branch | every `return` classified: done / `RequeueAfter` / transient error / condition | `[CRT]` |
| Status written once, diffed | count `Status().Update/Patch` calls; check the equality guard | `[K8SAPI]` |
| Finalizer ordering | add before external create; remove after confirmed delete; cleanup idempotent | `[K8SAPI]` |
| Ownership and adoption explicit | owner refs on every child; adoption checks labels + refs | `[K8SAPI]` |
| CRD structural, no root `preserve-unknown-fields` | `kubectl get crd -o yaml`; `controller-gen` output review | `[CEL]` |
| Defaults on `spec` only; required fields additive | schema diff against the previous release | `[K8SAPI]` |
| CEL covers cross-field rules; no external lookups | read `x-kubernetes-validations` rules and their cost | `[CEL]` |
| Conversion round-trips losslessly | old → hub → old deep-equal test | `[K8SAPI]` |
| RBAC least privilege | `kubebuilder` markers vs rendered `Role`; `kubectl auth can-i --list` as the SA | `[RBAC]` |
| Webhook failure policy and TLS rotation | manifest review; cert reload test | `[K8SAPI]` |
| Watches cover every input the reconcile reads | list every `Get`/`List` input and match it to `Owns`/`Watches` | `[CRT]` |
| Leader election on, or replicas pinned with a reason | manager options + deployment replicas | `[CRT]` |
| Test layers honest | no API-semantics assertion on the fake client; kind E2E path-triggered | `[ENVTEST]` |
| Upgrade path tested | previous CRD → new CRD → `storedVersions` check | `[K8SAPI]` |

## References

| File | Load when |
|---|---|
| [references/crd.md](references/crd.md) | Versioning and promotion, structural schema, defaults and nullability, list/map merge semantics, CEL validation and its limits, subresources, printer columns, conditions, conversion. |
| [references/reconcile.md](references/reconcile.md) | Level-triggered shape, idempotency, cache vs direct reads, requeue policy, conflict retry and SSA field ownership, status storms, rate limits, leader election, unit-testability. |
| [references/finalizers.md](references/finalizers.md) | Ordering, re-entrant cleanup, external resources, deletion storms, stuck objects, uninstall without stranding. |
| [references/rbac.md](references/rbac.md) | Markers to roles, required verbs per path, namespaced vs cluster scope, privilege escalation, the RBAC review checklist. |
| [references/architecture.md](references/architecture.md) | Project layout at scale, multi-controller managers, library vs operator, webhook and conversion topology, multi-tenancy, sharding, controller-runtime wiring. |
| [references/testing.md](references/testing.md) | **The test spine:** fake-client limits, envtest as the default integration layer, kind E2E, `operator-chaos` drift experiments, fuzz targets, scale tests, upgrade and RBAC verification, CI tiers. |
| [references/observability.md](references/observability.md) | Conditions and reasons, events, metrics, reconcile SLOs and alerts, pprof, and the triage playbook for a stuck or flapping object. |
| [references/performance.md](references/performance.md) | Cache memory and `Transform`s, label-selector caches, API call counts, SSA vs update cost, concurrency and rate limiting, scale benchmarks, profiling a controller. |
| [references/security.md](references/security.md) | Tenancy isolation, secret handling, webhook TLS and rotation, SA token hygiene, supply-chain and image provenance for controllers. |
| [references/shipping.md](references/shipping.md) | Images and multi-arch, kustomize/Helm/OLM packaging, CRD apply order, storage-version migration, upgrade and rollback, release evidence. |
| [references/go-kubebuilder.md](references/go-kubebuilder.md) | Go project scaffolding: `main.go` manager options, controller shape, client semantics, writes, watches and indexes, predicates, events, status, operator-sdk differences. |
| [references/anti-patterns.md](references/anti-patterns.md) | Reviewing an operator that already exists: sleeping in reconcile, spec mutation, `GenerateName` without adoption, unstructured status, retry storms, CRD churn. |
| [references/rust-kube-rs.md](references/rust-kube-rs.md) | The same design in Rust: `kube::runtime::Controller`, reconciler errors, watch configuration, finalizer helpers, and the testing trade-offs without envtest. `[KUBERS]` |

## Verification Checklist

Every change:

- [ ] `controller-gen` regenerates and `make manifests` produces no diff.
- [ ] The CRD applies to envtest, and the sample CR is accepted.
- [ ] `go test ./...` passes; envtest suites pass with `KUBEBUILDER_ASSETS` set.
- [ ] A second reconcile performs zero writes (asserted, not assumed).
- [ ] Every `return` in the diff is classified: done, requeue duration, transient error, or condition.
- [ ] RBAC diff reviewed: no new `*`, no new cluster-scoped write without a reason.

Before a release:

- [ ] kind E2E green on the real image, including workload startup and cascade deletion.
- [ ] `operator-chaos` experiment set green: drift repaired, RBAC loss surfaced, finalizer unblocked.
- [ ] Upgrade from the previous release: objects readable, `storedVersions` clean, conditions stable.
- [ ] Scale run (hundreds of CRs) with reconcile latency and memory recorded.

## Sources

| Tag | Source |
|---|---|
| `[K8SAPI]` | Kubernetes API conventions & CRD docs — https://kubernetes.io/docs/concepts/extend-kubernetes/api-extension/custom-resources/ |
| `[CRT]` | controller-runtime docs — https://pkg.go.dev/sigs.k8s.io/controller-runtime |
| `[KUBEBUILDER]` | Kubebuilder book — https://book.kubebuilder.io/ |
| `[ENVTEST]` | envtest & `setup-envtest` — https://book.kubebuilder.io/reference/envtest.html |
| `[CEL]` | Kubernetes CEL validation — https://kubernetes.io/docs/reference/using-api/cel/ |
| `[RBAC]` | RBAC good practices — https://kubernetes.io/docs/concepts/security/rbac-good-practices/ |
| `[OLM]` | Operator Lifecycle Manager — https://olm.operatorframework.io/ |
| `[OCHAOS]` | operator-chaos — https://opendatahub-io.github.io/operator-chaos/ |
| `[KUBERS]` | kube-rs — https://kube.rs/ |
| `[HELM]` | Helm chart best practices (CRDs) — https://helm.sh/docs/chart_best_practices/custom_resource_definitions/ |
| `[PODSEC]` | Pod Security Standards — https://kubernetes.io/docs/concepts/security/pod-security-standards/ |
| `[PROF]` | Go diagnostics (pprof, trace) — https://go.dev/doc/diagnostics |
| `[SRE]` | Google SRE Workbook: alerting on SLOs — https://sre.google/workbook/alerting-on-slos/ |
