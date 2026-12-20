---
name: k8s-operator
description: "Delivers a Kubernetes operator that converges on every run: structural CRDs, level-triggered reconcile, safe finalizers, least-privilege RBAC, envtest/kind/chaos-proven behaviour, Day-2 operations, multi-cluster fleets, backup/restore and disaster recovery, quotas/cost, observability, supply-chain (SLSA/Sigstore) and audit/compliance, and an upgrade path that keeps stored objects readable. Use when writing, reviewing, testing, debugging, or operating a controller (kubebuilder/controller-runtime or kube-rs), designing a CRD API, adding a webhook or conversion, proving reconcile behaviour with envtest, running Day-2 upgrades/drains/quota/cost, designing fleet topology and DR drills, adding traces/metrics/audit, or verifying signed images/provenance. Not for general cluster administration unrelated to the operator, Helm-only chart work, or RBAC escalation auditing. 中文：写/审 controller、CRD/版本/转换、reconcile、finalizer、RBAC、envtest/kind/混沌测试、升级与发布、Day-2 运维、多集群、备份恢复与容灾、配额与成本、可观测性、供应链安全（SLSA/Sigstore）、审计与合规。"
license: MIT
metadata:
  version: "3.2.0"
---

# Kubernetes Operator

An operator is a control loop over an API you own. Its job is not to execute a script once; it is to make the cluster's observed state match the declared state, on every event, in any order, forever — including after a crash mid-way, a user edit, an out-of-band deletion, and a version upgrade.

Two consequences drive every rule here:

- **Level-triggered, not edge-triggered.** The request names an object; it does not say what changed. Re-read, recompute the whole desired state, and converge.
- **The API is the product.** Users keep the CRD after your controller is gone. Schema, defaults, validation, versioning and status are contracts enforced by the API server — the only checks that cannot be bypassed by a client.

## When to Use

Four modes:

- **Author** — a new CRD and controller, a new kind in an existing operator, a webhook, or a conversion path.
- **Review** — read an existing operator for correctness: reconcile shape, ownership and drift, finalizer ordering, RBAC breadth, CRD evolution, test layers, upgrade safety.
- **Debug** — chase one symptom: a hot loop, a deletion that never finishes, flapping conditions, a CR the API server rejects, a controller that works in envtest and breaks in kind.
- **Operate / fleet / recover** — Day-2 freshness: leader handoff and node drains, version skew and upgrades, support bundles, namespace quotas and cost attribution, multi-cluster topology and hub failure, backup/restore and DR drills.

## Workflow

*Go commands below use kubebuilder/controller-runtime; Rust substitutes crdgen, `cargo test`/`clippy`, and kube-rs patterns in [rust-kube-rs.md](references/rust-kube-rs.md).*

1. **Fix the API contract.** Version, schema shape, defaults, required fields, immutability, status subresource, printer columns, conditions. Write the CRD before the controller. *Exit:* `controller-gen` output applies to envtest, and a sample CR round-trips. → [crd.md](references/crd.md)
2. **Decide ownership and identity.** Who owns each child, how names are derived (deterministic), what happens when a child is deleted or adopted by someone else, and which fields are the controller's to write. *Exit:* every child is traceable to one owner and one field manager. → [reconcile.md](references/reconcile.md)
3. **Shape the reconcile.** Read the CR, compute desired state, diff, write, set conditions once, return. Choose SSA or patch per resource, the requeue policy per branch, and the error class per failure. Scope the manager cache and register field indexes for every lookup. *Exit:* a second reconcile from a settled state performs zero writes, and the cache holds only what the controller reads. → [reconcile.md](references/reconcile.md), [performance.md](references/performance.md)
4. **Prove it at the right layer.** Fake client for branch logic, envtest for API semantics, kind for workloads and garbage collection, chaos for drift repair. *Exit:* every risk names its owning layer; no API-semantics assertion sits on the fake client. → [testing.md](references/testing.md)
5. **Harden the edge.** Least-privilege RBAC from markers, webhook TLS and `failurePolicy`, input limits, secret handling, and tenancy boundaries. *Exit:* RBAC diff is explainable line by line; each negative path is tested. → [security.md](references/security.md)
6. **Make it observable.** Conditions with stable reasons, events on state transitions (not on every pass), metrics for reconcile rate/errors/duration, and a triage playbook. *Exit:* a stuck object is diagnosable from `kubectl describe` plus two metrics. → [observability.md](references/observability.md)
7. **Ship and upgrade.** Image and packaging, CRD apply order, storage-version migration, OLM/bundle if distributed, and a tested upgrade from the previous release. *Exit:* upgrade test passes with `status.storedVersions` clean; rollback path is written down. → [operations.md](references/operations.md)
8. **Operate it (Day-2, fleet, recovery).** Run the controller as a resilient workload (replicas/PDB/priority/graceful shutdown), define quota/cost ownership, choose per-cluster vs fleet topology, and prove a restore into a clean target. *Exit:* a node drain/upgrade keeps the controller leading within budget, quota exhaustion surfaces as a condition, and a restore drill validates data + user path with measured RTO/RPO. → [operations.md](references/operations.md), [fleet-dr.md](references/fleet-dr.md)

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
| Server-side apply (`r.Apply`/apply configuration or unstructured, stable field owner) | the controller owns specific fields and other actors own others |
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
| Only some updates matter | predicate on that source with `builder.WithPredicates`; include finalizer/annotation/status transitions a Generation-only filter would drop (allow deletion/finalizer cleanup explicitly) |
| Too many reconciles on a busy cluster | `MaxConcurrentReconciles` from measurement; predicates to drop irrelevant events |
| High-cardinality kind in memory (Secret, ConfigMap, Pod, Event, Node) | manager-level `cache.Options.ByObject` with `Namespaces`/`Label`/`Field`/`Transform`; `DisableFor` (client.Options.Cache) bypasses reads only and does not remove a `For`/`Owns`/index informer — never a predicate |
| Read `MatchingFields` on a field | register `IndexField` at setup; `MatchingLabels` is an O(n) walk, not an index |
| Need current state after a write or before `Start` | `mgr.GetAPIReader()` on that named path, or `client.Options.Cache.DisableFor` when no watch/index needs an informer; never a cache-miss-to-API fallback |
| Retry storm on a permanent failure | return success + `Ready=False` with a stable reason; errors are for transients |
| Multiple replicas | leader election with a dedicated `Lease`; webhooks and probes stay ungated; PDB allows one disruption, graceful handoff on shutdown |

| Scale, fleet, recovery, cost concern | Answer |
|---|---|
| Controller vs cluster count | per-cluster operator is the default; hub-spoke (OCM/Karmada) or `multicluster-runtime` only for a proven fleet-level need; no cross-cluster owner refs |
| Backup vs DR target | back up declarations/objects, stored data, and external state separately; GitOps rebuilds declarations, not data; restore into a clean target and validate data + user path |
| Volume snapshots across PVCs | one `VolumeGroupSnapshot` (GA 1.36, driver-dependent) or quiesce/app-native backup; per-PVC snapshots can be mutually inconsistent |
| Namespace quota / cost | `ResourceQuota` + `LimitRange`, `count/<resource>.<group>` for CRs, controller namespace headroom; labels + OpenCost `max(request, usage)` for attribution |
| 10k+ CRs on one process | label-scoped sharding with shard leases + drain handoff (e.g. `kubernetes-controller-sharding`), or namespace sharding; a hash predicate alone does not cut watch/cache/bandwidth |
| API server watch CPU climbing | CRD watch dispatch is O(watchers) per event; bound watchers, avoid shard sprawl; server-side sharded list/watch (KEP-5866) is beta 1.38 (gate default-on) with uid/namespace hash keys and client-go sharded informer helpers |
| Cache memory dominated by large objects | custom `cache.Transform` (e.g. strip CRD schema, Pod annotations/status); transformed objects are read-only, never `Update` them back |
| Remote/target cluster clients | reuse/cache clients + RESTMapper by credential digest; never build a client per reconcile (aggregated discovery scales with CRD count) |
| Steady-state CRs still reconcile constantly | short-circuit on cheap cached checks after deletion handling; no timestamp/heartbeat writes; `observedGeneration` is freshness, not health; list children once, not per child |
| Pod restart hammers API / external auth | cache/Reflector paging; paced manager Runnable after cache sync; initial-work rate limiter; one shared client + `singleflight` per identity, not per CR |
| Child kinds are user-defined or huge | `.Owns()` only for fixed bounded kinds with scoped cache; dynamic kinds use inventory/ResourceTracker + periodic jittered reconcile (accept stale window) |
| Metric series explosion | bounded labels by code; no CR/pod/UID/error-string labels; 1.2M-series Tekton incident; trace/log per-object detail; monitor series budget |

| Observability / supply chain / compliance concern | Answer |
|---|---|
| Metrics and latency | controller-runtime built-ins + native histograms (beta 1.37, dual-scrape during migration) + SLO burn-rate alerts; no CR name/UID labels |
| Tracing and logs | OTel spans at reconcile with context propagation, collector sampling/redaction, trace IDs in structured logs; `logf.FromContext` |
| Image verification | Pin digest; verify Sigstore keyless identity **and** issuer, provenance/VSA builder and SLSA level at admission (Kyverno `ImageValidatingPolicy`/policy-controller); CI signing alone is advisory |
| Provenance and SBOM | SLSA v1.2 Build/Source tracks, signed provenance/VSA as OCI referrers, SBOM + VEX retained; multi-arch platform images attested |
| Tamper-resistant guardrails | ValidatingAdmissionPolicy/CEL by default; manifest-based admission control (beta 1.37) protects policy objects; webhook-bound token issuance is alpha 1.38 (`APIServerWebhookAuthenticationToken`; automatic token presentation is not part of the alpha, while a verification helper ships in 1.38 as `k8s.io/component-helpers/auth/admission`) |
| Audit and compliance | kube-apiserver audit policy (never bodies for Secret-bearing resources), off-cluster immutable sink, delivery alerts, expiring policy exceptions, reproducible release evidence bundle |

## Output Contract

| Deliverable | Must contain |
|---|---|
| CRD | The applied manifest, its schema decisions (required/optional, defaults, CEL rules), and the version policy. |
| Reconcile | The ownership table (child → owner ref → field manager), the return policy per branch, the cache scope for high-cardinality kinds, and every `APIReader`/`DisableFor` path with its reason. |
| Tests | For each layer used: the command, the failure it would catch, and what it cannot prove. |
| Operations | The HA shape (replicas, PDB, priority, probes, shutdown budget), quota/cost ownership, support-bundle command, and upgrade/skew matrix. |
| Backup / DR | RPO/RTO, what is backed up per layer (objects, volumes, external state), restore order, and the last restore-drill evidence. |
| Fleet (if any) | Topology decision, per-cluster identity/RBAC, partition and decommission policy, and mixed-version support. |
| Supply chain | Image digest, signature identity/issuer policy, provenance/VSA and verified SLSA level, SBOM/VEX, admission verification policy and its denial test. |
| Compliance / audit | Audit policy (no secret bodies), immutable off-cluster sink + retention, delivery alert, policy-exception process, and the reproducible compliance evidence bundle. |
| Commands | Quoted output of the Verification Checklist for the current tier. |
| Upgrade | The previous version, the migration step, and the `storedVersions` check after rollout. |

## Guardrails

Short rules only; rationale, edge cases and sources live in the linked references.

**Reconcile and writes**

- Re-read the CR every pass; `NotFound` is success; a converged second pass performs zero writes. ([reconcile.md](references/reconcile.md))
- No blocking work, sleeps or unowned goroutines; every return is done, requeue, transient error, or condition. ([reconcile.md](references/reconcile.md))
- Filter events per source, never globally; scope the cache at the manager, never with a predicate. ([reconcile.md](references/reconcile.md), [performance.md](references/performance.md))
- `spec` is user-owned; write `status` only, once per pass and only when it differs; finalizers are added before external state and removed only after confirmed cleanup. ([reconcile.md](references/reconcile.md))
- Short-circuit only after deletion/finalizer handling and only on verified cached facts; `observedGeneration` alone is not convergence. ([reconcile.md](references/reconcile.md), [performance.md](references/performance.md))

**Reads, RBAC and scale**

- Cached reads need `list;watch`; scope high-cardinality caches with selectors/`Transform`/`DisableFor`; transformed objects are read-only projections. ([security.md](references/security.md), [performance.md](references/performance.md))
- Shard by narrowing watches and handing off ownership; measure watcher/API-server cost, queue/API latency, object size and failover time. ([performance.md](references/performance.md))
- `.Owns()` is for fixed bounded kinds; dynamic kinds use an inventory; never create an informer per CR. ([performance.md](references/performance.md))
- Startup/restart is paced through cache sync, queue and rate limits; external clients are shared per identity. ([performance.md](references/performance.md))

**Operations and trust**

- Backups are evidence only after a clean-target restore with measured RTO; the backup store lives outside production and recovery. ([fleet-dr.md](references/fleet-dr.md))
- A fleet hub is not an execution SPOF; no destructive cleanup on a missing heartbeat; no cross-cluster owner references. ([fleet-dr.md](references/fleet-dr.md))
- Quota, PDB, cost and orphan cleanup are correctness contracts. ([operations.md](references/operations.md))
- Events, conditions, metrics and traces are signals, not audit evidence; audit ships off-cluster; metric/trace labels are cardinality budgets. ([compliance.md](references/compliance.md), [observability.md](references/observability.md))
- Enforce digest, signer identity, provenance and level at admission; regenerate RBAC from markers; wire readiness to cache sync. ([security.md](references/security.md), [operations.md](references/operations.md))

## Review Mode

**Route:** load [references/review.md](references/review.md) before reviewing an existing operator or a diff. It holds the full check matrix (check → how to verify → source) across read path/cache/RBAC, reconcile/finalizers, CRD/conversion, Day-2/skew/quota, fleet/DR, sharding/performance, observability, supply chain, audit and test honesty. Do not duplicate that table here.

**Short gate (all reviews):**

- [ ] Reconcile re-reads, handles `NotFound`, and a second pass performs zero writes; deletion/finalizer handling is not short-circuited.
- [ ] Cache scope, RBAC (`list;watch`), and indexes are explicit; no predicate-only cache scope; full-cache high-cardinality kinds are bounded or transformed safely.
- [ ] Every return path is classified (done / requeue / transient error / condition); no blocking work; lease loss stops the leader; permanent errors become conditions.
- [ ] CRD schema is structural; defaults/CEL/conversion round-trip tested; `storedVersions` is clean after migration.
- [ ] Day-2, quota/cost, fleet and restore-drill failure modes have an owner and tested evidence.
- [ ] Hyperscale behavior is measured: shard/watch scope, queue depth/API latency, failover time, and cache object size.
- [ ] Supply chain, audit and observability controls are enforced, alert-backed, and have evidence.

## References

| File | Load when |
|---|---|
| [references/crd.md](references/crd.md) | Versioning and promotion, structural schema, defaults and nullability, list/map merge semantics, CEL validation and its limits, subresources, printer columns, conditions, conversion. |
| [references/reconcile.md](references/reconcile.md) | **Reconcile, Go, finalizers:** level-triggered shape, idempotency, read path, requeue policy, conflict retry, SSA field ownership, status storms, rate limits, leader election, Go/kubebuilder scaffolding (`main.go`, clients, writes, watches/indexers, predicates, events, status), finalizer ordering and re-entrant cleanup. |
| [references/performance.md](references/performance.md) | **Read path, cache and hyperscale:** cache read/write split, staleness and read-your-writes, manager-level cache scope (`ByObject`, selectors, `Transform`, `DisableFor`), metadata-only watches, `APIReader`, `IndexField`; churn/short-circuits, sharding and drain handoff, KEP-5866, O(watchers) CRD watch dispatch, failover/warmup, object-size transforms, `.Owns()` vs inventory, restart/auth storms, remote client caching, APF feedback and scale tests. |
| [references/security.md](references/security.md) | **Security and RBAC:** confused-deputy CR fields, markers-to-roles, verbs per path, namespaced vs cluster scope, privilege escalation, RBAC checklist, secrets, webhook TLS/auth KEP-6060, SLSA v1.2, Sigstore/VSA/SBOM/VEX, admission verification (Kyverno/policy-controller), manifest-based admission, runtime/network hardening. |
| [references/architecture.md](references/architecture.md) | Project layout at scale, multi-controller managers, library vs operator, webhook and conversion topology, multi-tenancy, sharding, controller-runtime wiring. |
| [references/testing.md](references/testing.md) | **The test spine:** fake-client limits, envtest as the default integration layer, kind E2E, `operator-chaos` drift experiments, fuzz targets, scale tests, upgrade and RBAC verification, mutation of the decision layer, CI tiers. |
| [references/review.md](references/review.md) | **Review matrix and anti-patterns:** full check → how to verify → source table across read path, reconcile, CRD, Day-2, fleet, DR, scale, observability, supply chain, audit and test honesty, plus concrete anti-pattern replacements. |
| [references/observability.md](references/observability.md) | Conditions/reasons, events vs logs vs metrics vs traces, structured/contextual logging, native histograms, OpenTelemetry tracing/sampling, SLO burn-rate alerts, secure metrics, support bundles, triage and pprof. |
| [references/compliance.md](references/compliance.md) | **Audit and compliance:** kube-apiserver audit levels/stages/backends, audit policy for operator CRDs without secret bodies, immutable off-cluster retention, audit alerts/tests, controls-as-code evidence, policy exceptions, data protection/erasure, multi-cluster audit, release evidence bundle. |
| [references/operations.md](references/operations.md) | **Ship and operate:** images/multi-arch, kustomize/Helm/OLM, CRD apply order, storage-version migration, upgrade/rollback, release evidence, operational readiness, HA/PDB/priority/probes/graceful shutdown, node drains, Kubernetes skew, support bundles, `ResourceQuota`/`LimitRange`, capacity, cost attribution and orphan cleanup. |
| [references/fleet-dr.md](references/fleet-dr.md) | **Fleet and DR:** multi-cluster topology, pull vs push, hub failure/partitions, cluster identity/credentials, split-brain fencing, decommission, fleet testing; RPO/RTO, four recovery layers, backup scope, Velero restore semantics, `VolumeGroupSnapshot`, restore drills and evidence. |
| [references/rust-kube-rs.md](references/rust-kube-rs.md) | The same design in Rust: `kube::runtime::Controller`, reconciler errors, watch configuration, finalizer helpers, and the testing trade-offs without envtest. |

## Verification Checklist

Every change:

- [ ] **Go:** `controller-gen` regenerates and `make manifests` produces no diff; CRD applies to envtest; `go test ./...` and envtest suites pass (`KUBEBUILDER_ASSETS` set).
- [ ] **Rust:** `cargo test`, `cargo clippy --all-targets -- -D warnings`, crdgen output has no diff, and the generated CRD applies to kind (Rust has no Go envtest binding), where the sample CR is accepted.
- [ ] A second reconcile performs zero writes (asserted, not assumed).
- [ ] Every `return` in the diff is classified: done, requeue duration, transient error, or condition.
- [ ] RBAC diff reviewed: no new `*`, no new cluster-scoped write without a reason.

Before a release:

- [ ] kind E2E green on the real image, including workload startup and cascade deletion.
- [ ] `operator-chaos` experiment set green: drift repaired, RBAC loss surfaced, finalizer unblocked.
- [ ] Upgrade from the previous release: objects readable, `storedVersions` clean, conditions stable.
- [ ] Scale run (hundreds of CRs) with reconcile latency and memory recorded; for 10k+, shard/rebalance and failover drills run with per-shard and API-server metrics.
- [ ] Node drain and leader-kill drill: new leader converges within the stated budget; no zero-disruption PDB.
- [ ] Steady-state soak: converged CRs show ~zero reconcile/write churn, metric series bounded after deletion, and a cold restart of N CRs paces API QPS and external auth (shared identity token count ~1); dynamic child kinds do not grow the watch/cache set.
- [ ] Restore drill into a clean target: data and user path validated, RTO/RPO measured, storage classes mapped, operator quiesces or converges without duplicate/data loss.
- [ ] Quota-exhaustion path tested: stable condition/event, bounded retry, no hot loop; child fan-out capped in the CRD.
- [ ] Supply chain verification run: digest-pinned image verifies with pinned identity/issuer, provenance/VSA level meets policy, SBOM/VEX attached; admission rejects unsigned/wrong-signer/below-level images and allows the valid release.
- [ ] Audit policy tested: no Secret bodies, human vs operator-SA writes distinguishable, RBAC/webhook/CRD changes at `Request`, off-cluster sink retention/delivery alert verified; release evidence bundle reproducible.

## Sources

| Tag | Source |
|---|---|
| `[K8SAPI]` | Kubernetes API conventions & CRD docs — https://kubernetes.io/docs/concepts/extend-kubernetes/api-extension/custom-resources/ |
| `[CRT]` | controller-runtime docs — https://pkg.go.dev/sigs.k8s.io/controller-runtime |
| `[CRTREL]` | controller-runtime releases — https://github.com/kubernetes-sigs/controller-runtime/releases |
| `[CACHE]` | "How the controller-runtime Cache Actually Works" (2026) — https://kubernetes.io/blog/2026/07/29/controller-runtime-cache-explained/ |
| `[STALE]` | "Staleness Mitigation and Observability for Controllers" (v1.36) — https://kubernetes.io/blog/2026/04/28/kubernetes-v1-36-staleness-mitigation-for-controllers/ |
| `[SKEW]` | Kubernetes version skew policy — https://kubernetes.io/releases/version-skew-policy/ |
| `[QUOTA]` | Resource quotas — https://kubernetes.io/docs/concepts/policy/resource-quotas/ |
| `[PDB]` | PodDisruptionBudget — https://kubernetes.io/docs/tasks/run-application/configure-pdb/ |
| `[OPENCOST]` | OpenCost allocation specification — https://opencost.io/docs/specification/ |
| `[DR]` | CNCF, "Kubernetes disaster recovery: Guidance from three reproducible failure scenarios" — https://www.cncf.io/blog/2026/09/10/kubernetes-disaster-recovery-guidance-from-three-reproducible-failure-scenarios/ |
| `[VELERO]` | Velero documentation — https://velero.io/docs/main/ |
| `[MCAST]` | Multicluster operators: a distributed approach — https://developers.redhat.com/articles/2026/10/multicluster-operators-a-distributed-approach |
| `[MCRT]` | multicluster-runtime — https://github.com/kubernetes-sigs/multicluster-runtime |
| `[AUTHSTORM]` | Infisical operator rebuild: shared client per identity — https://infisical.com/blog/kubernetes-operator-rebuild |
| `[CARD]` | Tekton issue #9393: unbounded metric cardinality (1.2M series) — https://github.com/tektoncd/pipeline/issues/9393 |
| `[RTRACK]` | KubeVela ResourceTracker pattern — https://kubevela.io/blog/2026/04/26/kubevela-resourcetracker-deep-dive/ |
| `[PAGSIZE]` | client-go pager defaults (`defaultPageSize = 500`) — https://github.com/kubernetes/client-go/blob/master/tools/pager/pager.go |
| `[TEKPERF]` | Tekton issue #9572: list hoisted out of per-task loop — https://github.com/tektoncd/pipeline/issues/9572 |
| `[SHARD]` | Controller sharding reference design — https://github.com/timebertt/kubernetes-controller-sharding |
| `[SHARDWATCH]` | KEP-5866 Server-Side Sharded List and Watch (alpha 1.36, beta 1.38) — https://www.kubernetes.dev/resources/keps/5866/ |
| `[WATCHDISP]` | KEP-6034 CRD indexed watch dispatch issue (closed not-planned) — https://github.com/kubernetes/enhancements/issues/6034 |
| `[WARMRT]` | controller-runtime warm replicas design (`EnableWarmup`, beta) — https://github.com/kubernetes-sigs/controller-runtime/blob/main/designs/warmreplicas.md |
| `[XPCACHE]` | Crossplane provider memory and client caching — https://blog.crossplane.io/cutting-provider-memory-by-80-crossplane-runtime-v2-4-and-client-caching/ |
| `[APF]` | API Priority and Fairness — https://kubernetes.io/docs/concepts/cluster-administration/flow-control/ |
| `[OBS]` | Kubernetes Observability — https://kubernetes.io/docs/concepts/cluster-administration/observability/ |
| `[NHIST]` | Kubernetes v1.37: Native Histograms Beta — https://kubernetes.io/blog/2026/09/11/kubernetes-v1-37-native-histograms-beta/ |
| `[TRACES]` | Traces for Kubernetes system components — https://kubernetes.io/docs/concepts/cluster-administration/system-traces |
| `[OTEL]` | OpenTelemetry documentation — https://opentelemetry.io/docs/ |
| `[AUDIT]` | Kubernetes Auditing — https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/ |
| `[SLSA]` | SLSA specification v1.2 — https://slsa.dev/spec/v1.2/ |
| `[VSA]` | SLSA Verification Summaries for registry.k8s.io images — https://www.kubernetes.dev/blog/2026/10/28/registry-k8s-io-verification-summaries/ |
| `[SIGSTORE]` | Sigstore security model — https://docs.sigstore.dev/about/security/ |
| `[KYVERNO]` | Kyverno ImageValidatingPolicy — https://kyverno.io/docs/policy-types/image-validating-policy/ |
| `[POLICYCTRL]` | Sigstore policy-controller — https://docs.sigstore.dev/policy-controller/overview/ |
| `[WHKEP]` | KEP-6060 API Server Authentication to Admission Webhooks — https://www.kubernetes.dev/resources/keps/6060 |
| `[MBAC]` | Manifest-Based Admission Control — https://kubernetes.io/docs/reference/access-authn-authz/manifest-admission-control/ |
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
