# Review Matrix and Anti-Patterns

**Load this reference when:** reviewing an existing operator or a diff, approving a production readiness gate, checking a design against the full operational matrix (read path, reconcile, CRD, Day-2, fleet, DR, scale, observability, supply chain, audit), or mapping a review smell to its concrete replacement.



Each row is **Check → How to verify → Source**. Run tests where a test is possible; read the code or rendered manifests where the check is structural. Findings should cite the row, the file/symbol or test, and the missing evidence.

| Check | How to verify | Source |
|---|---|---|
| Reconcile re-reads and handles `NotFound` | read the first 20 lines of `Reconcile` | `[CRT]` |
| Idempotent: second pass zero writes | interceptor counting writes, or an envtest diff of `resourceVersion`s | `[CRT]` |
| No cached object mutated | `Get`/`List` deep-copy by default; predicates and handlers get shared pointers — grep mutations there and any `UnsafeDisableDeepCopy` | `[CRT]` |
| Cache scoped for high-cardinality kinds | read `cache.Options` in `main.go`; compare watched kinds to what reconcile reads; confirm no predicate is used as cache scope | `[CACHE]` |
| Cache reads covered by RBAC and no fallback | generated Role has `list;watch` for every cached type; `APIReader`/`DisableFor` paths carry a reason | `[RBAC]` |
| Indexes match queries | every `MatchingFields` key has an `IndexField` (and `WithIndex` in fake tests) | `[CRT]` |
| Stale reads tolerated | second reconcile under a lagging cache; read-your-writes only with version caveats checked | `[CACHE]` |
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
| Day-2 resilience | PDB allows one disruption, PriorityClass is dedicated (preemption policy chosen), requests/limits set, liveness process-only and readiness checks cache sync explicitly, graceful shutdown timeout < termination grace period | `[PDB]` |
| Upgrade/skew test and storage migration | previous release → new CRD/image; webhook `matchPolicy: Equivalent`; `storedVersions` clean after migration | `[SKEW]` |
| Quota and cost behavior | quota rejection → condition + bounded retry; CR child caps in schema; labels propagated; no unbounded cache/orphan spend | `[QUOTA]` `[OPENCOST]` |
| Fleet topology and failure modes | per-cluster vs hub-spoke decision recorded; hub outage/partition does not stop spokes or delete state; per-cluster RBAC/credentials | `[MCAST]` |
| Restore drill evidence | restore into a clean target with measured RTO/RPO; data and user path validated; storage-class mapping tested; operator does not duplicate or delete data | `[DR]` |
| Hyperscale sharding and watch cost | shard watches are narrowed (label/namespace/shardSelector), leases + drain handoff tested, no double writes; watcher count/API-server CPU measured; no predicate-only sharding | `[SHARD]` `[WATCHDISP]` |
| Cache memory and transforms | object size measured, custom transforms keep predicate/index fields, no `Update` of transformed objects, CRD schema/Secret cache trade-off decided | `[XPCACHE]` |
| Remote client hygiene | clients/RESTMappers cached by credential digest with bounded size; no `client.New` per reconcile; discovery request rate monitored | `[XPCACHE]` |
| Queue/API feedback | concurrency/QPS chosen from queue depth + API latency; APF class documented; failover/rebalance time measured under target object count | `[APF]` `[SHARDWATCH]` |
| Observability hygiene | conditions/reasons stable, context logs, no secret bodies, native histograms/traces with sampling, no high-cardinality labels, SLO burn-rate alerts with runbooks | `[OBS]` `[OTEL]` |
| Supply chain enforcement | digest pinned, keyless identity/issuer pinned, provenance/VSA level verified, SBOM/VEX attached, admission policy rejects unsigned/wrong-signer/below-level images | `[SLSA]` `[KYVERNO]` |
| Audit / compliance | ordered audit policy excludes secret bodies, off-cluster immutable sink, drop/overflow alert, human-vs-SA attribution, expiring policy exceptions, release evidence bundle | `[AUDIT]` |
| Admission security | ValidatingAdmissionPolicy/CEL first; manifest-based baseline protects policy resources; webhook-bound token issuance is alpha 1.38 (token issuance only; automatic presentation not in-tree; verification helper ships in 1.38) | `[MBAC]` `[WHKEP]` |
| Test layers honest | no API-semantics assertion on the fake client; kind E2E path-triggered | `[ENVTEST]` |
| Steady-state quiet + restart storm | idle soak shows ~zero reconciles/writes/series growth; cold restart N CRs bounded QPS/queue; shared auth token count ~1 per identity; metric series bounded after deletes | `[CARD]` `[AUTHSTORM]` |
| Child watch set | fixed kinds use scoped `Owns`/`Watches`; dynamic kinds through inventory do not add informers or cache per kind | `[RTRACK]` |
| Short-circuit correctness | deletion/finalizer path never skipped; completed marker expires/invalidates; no timestamp writes; drift event still repairs | `[CRT]` |
| Upgrade path tested | previous CRD → new CRD → `storedVersions` check | `[K8SAPI]` |


## Anti-patterns



Each row is a failure that compiles, passes a fake-client test, and then misbehaves in a cluster. The table lists additional patterns; the common ones below have full replacements and detection commands.

|Anti-pattern |Looks like |Replace with |
|---|---|---|
|Unbounded children |one child per item in a user-supplied list, no cap, no pruning |cap in the CRD (`maxItems` + CEL), name children deterministically, delete the orphans each pass |
|Batch work in one reconcile |the CR lists 500 children and the loop creates them serially |one reconcile per owner (fan out into child CRs) or reconcile a work queue with bounded progress |
|Secrets in status |token, kubeconfig, password, full Secret contents in `status` |reference the Secret by name; status holds a hash or a version, never the material |
|Cache mutation |mutating an object received in a predicate or event handler (the informer's shared pointer), or mutating `Get`/`List` results with `UnsafeDisableDeepCopy` set |`DeepCopy` event/handler objects before mutation; leave unsafe deep copy off |
|Get-only RBAC for cached reads |role grants `get` on a kind the client reads via `r.Get` |add `list;watch` for the informer; cache selectors do not narrow RBAC |
|Predicate-only sharding |N replicas each watch/cache every CR and drop non-owned events in a predicate | narrow the watch with shard labels/namespace or server-side shard selector; add lease + drain handoff |
|Transform written back |a stripped cached object passed to `Update` | `Patch`/SSA owned fields or re-read full object; transforms are read-only views |
|New client per reconcile | `client.New` inside reconcile or for every remote-cluster call | cache clients + RESTMapper by credential digest, bounded; discovery scales with CRD count |
|Forced relist on watch blip | custom watch loop calls List on every disconnect | resume watch from last RV with jitter; relist only on 410/expiry (client-go Reflector does this) |
|Audit bodies on secrets | `RequestResponse` on `secrets`, token requests, or secret-bearing CRs | `Metadata` for secret-bearing resources; `Request` only for non-sensitive changes |
|Events as audit trail | relying on `kubectl describe` events/status for compliance history | audit policy + immutable off-cluster sink; Events are aggregated and expire |
|"Any signature" verification | `cosign verify` with only a key/tag, no identity/issuer; `VSA PASSED` without level | pin issuer + subject/workflow, verifier, builder/source and minimum SLSA level |
|CI signing only | image signed in CI, cluster accepts any tag/digest | enforce digest + signature + attestation at admission; test denial cases |
|Permanent policy exception | namespace excluded forever, no owner/expiry | bounded waiver with approval/audit; re-evaluate periodically |
|High-cardinality telemetry | CR name/UID in metric labels; OTel traces of every reconcile unsampled | bounded metric labels; collector sampling/redaction; trace IDs in logs |
|Relying on read-after-write |write a child, then immediately `Get` it through the cache and branch on the value |make reconcile idempotent; let the watch converge; direct read only for named linearizable decisions |
|Unindexed field list |`MatchingFields` with no `IndexField`, or `MatchingLabels` assumed to be indexed |register `IndexField`; `MatchingLabels` is still an O(n) walk over cached objects |
|Waiting for readiness in reconcile |poll a Deployment in a loop until available, or block on a slow cloud API | initiate, record progress in status, requeue or watch; a bounded context is not async design |
|Zero-disruption PDB |`minAvailable: 100%` or `maxUnavailable: 0` on the operator | leave room for one disruption; PDB only affects voluntary eviction, not node failure |
|Quota error treated as retryable forever |`return err` on `exceeded quota` every backoff | `QuotaExceeded` condition + one event + bounded retry; controller namespace has headroom |
|Global controller for independent clusters |one process holds every cluster's kubeconfig and pushes directly | per-cluster operator (default) or pull-based hub; no cross-cluster owner refs; see fleet-dr.md |
|Backup without restore drill |green `Completed` backups, never restored into a clean cluster | restore object + data + external state, validate user path, measure RTO/RPO |
|Polling instead of watching |a timer that lists every child each pass |`Owns`/`owns()` watch plus a long `RequeueAfter` only for external state |
|Timestamp churn |`status.lastReconcileTime` written each pass |remove it; the resource's own metadata already carries when it changed |
|"Done" marker as a silent switch |`observedGeneration == generation` or a completed annotation skips all checks, including deletion/finalizer handling and drift |handle deletion first; verify cheap cached children/UIDs and expiry; invalidate on spec/child/UID changes; keep watches/polls for external state |
|Per-CR authenticated clients |one external client or token per CR/Secret; restart triggers login stampede |share by endpoint + identity + credential version, `singleflight` cold start, bounded cache, rotation invalidation |
|Dynamic kinds via type-wide informers |one `.Owns()`/informer per user-chosen kind, each caching every instance |fixed child kinds use scoped watches; dynamic/huge kinds use an inventory + periodic reconcile with jittered staleness bound |
|Unpaged startup sweep |`APIReader.List` of all CRs in `main`/setup, or batch work before cache sync |cache/Reflector paging (or Limit + Continue for direct reads); paced manager Runnable after cache sync; rate-limited initial work |
|Cross-object status batcher |buffer several CRs' status writes in one process "to reduce API calls" |one changed-only `Status().Patch` per reconcile; batch only external telemetry with bounded flush |
|Unbounded metric labels after deletion |unique pod/CR label on a `LastValue`/gauge; series never disappear |bounded label keys/value domains; per-job series budget; trace/log per-object detail; relabel only as backstop |
|Latency-driven polling without guardrails |global API latency sets `RequeueAfter`, no hysteresis/caps, delays retries or critical sync |optional adaptive polling with bounds/jitter/reset; use APF/rate limits; never delay error backoff/freshness SLO |

### Sleeping in reconcile

The process has a work queue, a rate limiter and a backoff. A sleep inside reconcile holds a worker for the duration, hides the wait from the metrics that would show it, and is cancelled badly on shutdown.

```go
// wrong
time.Sleep(30 * time.Second)
return ctrl.Result{}, nil

// right
return ctrl.Result{RequeueAfter: 30 * time.Second}, nil
```

Same in Rust: `Ok(Action::requeue(Duration::from_secs(30)))`. If the wait is for an external system, make the wait *observable*: set a condition saying "waiting for the load balancer to become active", so a human reading `kubectl describe` knows why nothing is happening.

Detection: `grep -rn 'time.Sleep\|tokio::time::sleep' --include='*.go' --include='*.rs'`; any hit on the reconcile path is a defect.

### Mutating spec from the controller

A controller that writes to `spec` fights the user and every GitOps reconciler: the commit is authoritative, the controller rewrites it, the syncer rewrites it back, and the object oscillates. It also makes `spec` no longer a statement of intent, which breaks every read of the object, including your own.

Replace with one of:

- **A status field** when the controller observed or adjusted something: `status.effectiveReplicas`.
- **A separate CR** when the controller owns policy: the user creates `ThingPolicy`, the controller reads it.
- **A default in the CRD** when the value is a default and not a decision.

Detection: any `r.Update` / `api.patch` that touches `.spec`, or a mutating webhook on your own CRD.

### `GenerateName` without adoption

`GenerateName` makes the API server pick a name, so the controller cannot find its child again by name. The result is a new Deployment every reconcile until the quota is exhausted.

Pick one:

- **Deterministic name** — `fmt.Sprintf("%s-deploy", thing.Name)` — and patch it by name.
- **Label plus adoption** — list by the owner label, adopt the first match, delete the rest, and only create when the list is empty.

The second needs a label selector that cannot match another CR's children: owner name plus UID. A label of just `app: thing` matches the user's own Deployment and the controller adopts something it did not create.

### Status containing unstructured data

Copying a child into status looks convenient and fails in three ways: the CRD schema has to be structural (so the copy needs a full type or a `preserve-unknown-fields` hole that disables validation), the copy goes stale the moment the child changes, and every write is large enough to matter.

Replace with the observation the consumer actually needs: `availableReplicas`, `currentImage`, `endpoint`, plus a condition carrying the reason. If a consumer truly needs the child, it can read the child — that is what the API is for.

Detection: `preserve-unknown-fields` in the CRD, `runtime.RawExtension` / `serde_json::Value` / `DynamicObject` in the status struct.

### Retry storms from permanent failures

Returning an error for an unsatisfiable spec gives the user a controller that logs a traceback every few seconds, emits warning events until the event API throttles them, and never tells them what is wrong in a place they will look.

|Failure |Return |
|---|---|
|API server 5xx, timeout, `Conflict` after retries |error — backoff is correct |
|Missing dependency that will appear (a CR the other operator has not created yet) |`RequeueAfter` with a condition |
|Invalid spec, unsupported combination, immutable field changed |`Ready=False`, stable reason, `return nil` |

The distinction is "will retrying change anything". If not, retrying is noise. The condition is the channel for the user; the event is the notification that it changed.

### CRD churn

Renaming `spec.replicaCount` to `spec.replicas` in place deletes the user's intent from every stored object — the field is pruned on the next write, and nothing records what it was. Changing a field from integer to string breaks every client on the next read.

The only safe edit inside a served version is additive. Everything else is:

1. New version with the new shape; old version still served.
2. Conversion webhook (or identical schemas if the change is representational only).
3. Round-trip test: old → hub → old is deep-equal.
4. `storedVersions` migration once the old version stops being served.

A "temporary" conversion webhook that is never retired is its own anti-pattern: it is an availability dependency on the read path of version one.

### Predicate used as cache scope

A predicate runs inside the controller's event pipeline after the informer has already listed, watched, cached and indexed every object of the kind. It cuts reconciles; it does not cut memory or API load. A controller that watches all Secrets "because the predicate filters them" still holds every Secret and still needs `list;watch` on Secrets.

Replace with manager-level `cache.Options.ByObject` (`Namespaces`, `Label`, `Field`, `Transform`) or `DisableFor` + direct reads, and keep the predicate for event filtering only. Remember a filtered cache makes non-matching objects return `NotFound` from `Get`/`List`. Detection: `Cache` options in `main.go` missing for high-cardinality kinds that appear in `Watches`/`Owns`/`For`. See [performance.md](performance.md).

### GenerationChangedPredicate as a blanket filter

`GenerationChangedPredicate` is a useful optimization, not a universal rule. Two failures follow from applying it indiscriminately:

- **`WithEventFilter` applies to every watch in the builder.** If the controller `Owns` Deployments and filters globally on generation, Deployment status changes (generation unchanged) never enqueue the CR, so readiness is noticed only on the next unrelated event or resync.
- **Setting `deletionTimestamp`, adding/removing a finalizer, and editing annotations do not bump generation** (CRD update strategy compares non-metadata content only). A bare generation filter drops those updates and can strand a finalizing object; compose it with an explicit deletion transition (`old.DeletionTimestamp == nil && new.DeletionTimestamp != nil`) and finalizer transition, or omit the predicate.

Apply predicates per source with `builder.WithPredicates`, allow the deletion/annotation/finalizer transitions explicitly (custom predicate or `predicate.Or`), and fix status write churn by diffing status first. Detection: `WithEventFilter(predicate.GenerationChangedPredicate{})` plus `Owns` or finalizers.

### Cache-miss to API fallback

```go
// wrong: one object now has two read paths with different visibility rules
err := r.Get(ctx, key, &secret)
if apierrors.IsNotFound(err) {
    err = r.APIReader.Get(ctx, key, &secret)
}
```

This hides real bugs: an object outside a cache label/namespace filter is invisible on purpose, a deleted object is reported as stale-but-present, and the controller now has two consistency models. Pick one path per query — cached, or direct for a named reason — and document it. Detection: `GetAPIReader` or a second client near a `Get` with `IsNotFound`.


## Sources

| Tag | Source |
|---|---|
| `[APF]` | API Priority and Fairness — https://kubernetes.io/docs/concepts/cluster-administration/flow-control/ |
| `[AUDIT]` | Kubernetes Auditing — https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/ |
| `[AUTHSTORM]` | Infisical operator rebuild: shared client per identity — https://infisical.com/blog/kubernetes-operator-rebuild |
| `[CACHE]` | "How the controller-runtime Cache Actually Works" (2026) — https://kubernetes.io/blog/2026/07/29/controller-runtime-cache-explained/ |
| `[CARD]` | Tekton issue #9393: unbounded metric cardinality (1.2M series) — https://github.com/tektoncd/pipeline/issues/9393 |
| `[CEL]` | Kubernetes CEL validation — https://kubernetes.io/docs/reference/using-api/cel/ |
| `[CRT]` | controller-runtime docs — https://pkg.go.dev/sigs.k8s.io/controller-runtime |
| `[DR]` | CNCF, "Kubernetes disaster recovery: Guidance from three reproducible failure scenarios" — https://www.cncf.io/blog/2026/09/10/kubernetes-disaster-recovery-guidance-from-three-reproducible-failure-scenarios/ |
| `[ENVTEST]` | envtest & `setup-envtest` — https://book.kubebuilder.io/reference/envtest.html |
| `[K8SAPI]` | Kubernetes API conventions & CRD docs — https://kubernetes.io/docs/concepts/extend-kubernetes/api-extension/custom-resources/ |
| `[KYVERNO]` | Kyverno ImageValidatingPolicy — https://kyverno.io/docs/policy-types/image-validating-policy/ |
| `[MBAC]` | Manifest-Based Admission Control — https://kubernetes.io/docs/reference/access-authn-authz/manifest-admission-control/ |
| `[MCAST]` | Multicluster operators: a distributed approach — https://developers.redhat.com/articles/2026/10/multicluster-operators-a-distributed-approach |
| `[OBS]` | Kubernetes Observability — https://kubernetes.io/docs/concepts/cluster-administration/observability/ |
| `[OPENCOST]` | OpenCost allocation specification — https://opencost.io/docs/specification/ |
| `[OTEL]` | OpenTelemetry documentation — https://opentelemetry.io/docs/ |
| `[PDB]` | PodDisruptionBudget — https://kubernetes.io/docs/tasks/run-application/configure-pdb/ |
| `[QUOTA]` | Resource quotas — https://kubernetes.io/docs/concepts/policy/resource-quotas/ |
| `[RBAC]` | RBAC good practices — https://kubernetes.io/docs/concepts/security/rbac-good-practices/ |
| `[RTRACK]` | KubeVela ResourceTracker pattern — https://kubevela.io/blog/2026/04/26/kubevela-resourcetracker-deep-dive/ |
| `[SHARD]` | Controller sharding reference design — https://github.com/timebertt/kubernetes-controller-sharding |
| `[SHARDWATCH]` | KEP-5866 Server-Side Sharded List and Watch (alpha 1.36, beta 1.38) — https://www.kubernetes.dev/resources/keps/5866/ |
| `[SKEW]` | Kubernetes version skew policy — https://kubernetes.io/releases/version-skew-policy/ |
| `[SLSA]` | SLSA specification v1.2 — https://slsa.dev/spec/v1.2/ |
| `[WATCHDISP]` | KEP-6034 CRD indexed watch dispatch issue (closed not-planned) — https://github.com/kubernetes/enhancements/issues/6034 |
| `[WHKEP]` | KEP-6060 / Kubernetes docs, authenticating to admission webhooks (token issuance only) — https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/#authenticating-to-admission-webhooks |
| `[XPCACHE]` | Crossplane provider memory and client caching — https://blog.crossplane.io/cutting-provider-memory-by-80-crossplane-runtime-v2-4-and-client-caching/ |
