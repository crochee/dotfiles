**Load this reference when:** reconcile is slow, the API server is under pressure from the controller, memory grows with cluster size, the queue lags, or you need a scale test.

## The cost model

An operator's cost is three numbers, and only one of them is CPU:

1. **API calls** per reconcile — writes, direct reads, and list calls that bypass the cache.
2. **Cache memory** — every object the manager watches is stored, decoded, and indexed in the process.
3. **Queue latency** — time from an event to a reconcile starting, governed by concurrency and rate limits.

A profile showing `encoding/json` or `runtime.mapaccess` at the top is usually a symptom of (1) or (2), not a Go micro-optimization.

## Reads: list once, index once

- **Never `Get` in a loop.** Listing ten children by name is ten API calls (or ten cache lookups plus ten allocations); one `List` with a label selector is one.
- **Use `IndexField` for lookups the design needs repeatedly** — CRs have no field selectors, so `client.MatchingFields{".spec.configRef": name}` is the only indexed way to ask "which CRs reference this".
- **`APIReader` (uncached) for the rare linearizable read** — checking whether a lease exists, or reading immediately after a write. In a hot path it is an API-server load problem; name the reason in a comment.
- **`client.List` returns deep copies by default.** For a read-only loop over thousands of objects, that allocation dominates; `UnsafeDisableDeepCopy` on the cache is the escape hatch, and it is only safe if nothing mutates the result.

## Cache memory

The cache is the operator's largest memory consumer in a big cluster. It is configurable per object type:

```go
Cache: cache.Options{
	ByObject: map[client.Object]cache.ByObject{
		&corev1.Secret{}: {Label: labels.SelectorFromSet(labels.Set{"app.kubernetes.io/managed-by": "thing-operator"})},
		&appsv1.Deployment{}: {
			Label:     labels.SelectorFromSet(labels.Set{"app.kubernetes.io/managed-by": "thing-operator"}),
			Transform: cache.TransformStripManagedFields(),
		},
	},
	DefaultTransform: cache.TransformStripManagedFields(),
}
```

- **`TransformStripManagedFields`** removes the `managedFields` blob from cached objects — often a third of the memory for objects with heavy kubectl/SSA history, and nothing in the reconcile reads it.
- **A `Label` selector** keeps unmanaged objects out of the cache entirely; the reconcile must then list with the same selector, or it will not see what it did not cache.
- **`Namespaces`** for a namespace-scoped deployment; a cluster-wide watch of every Pod in a 5 000-node cluster is gigabytes for objects the operator may never read.
- **`DisableFor`** a kind you read rarely and directly (via `APIReader`); the trade is an API call instead of permanent memory.
- **Do not watch high-churn kinds you do not own.** Watching Pods to detect "my Deployment's pods are ready" is a reconcile per pod event; use the Deployment's status or a predicate.

## Writes: the expensive half

| Path | Bytes | Conflicts | Use |
|---|---|---|---|
| Server-side apply with a stable field owner | only the fields you own | rare, resolvable by ownership | default for owned children |
| Merge patch of a computed diff | small | rare | narrow changes |
| Full `Update` | the whole object | every concurrent writer | only when you truly own every field |
| `Status().Patch` | small | rare | the only status write path |

- **One status write per pass, only when it differs.** Compare the computed status with the stored one; a write per pass doubles API traffic and fires a watch event to every consumer.
- **SSA ownership conflicts are diagnosis, not noise.** `kubectl get <obj> --show-managed-fields -o yaml` names the field owner that disagrees; fighting it with `ForceOwnership` hides a design bug (two controllers writing the same field).
- **Batch child writes.** Creating ten children one at a time is ten round trips and ten watch events; where the API allows, apply them in one pass and let the rate limiter smooth the burst.

## Concurrency and rate limiting

- **`MaxConcurrentReconciles` defaults to 1** — a single slow reconcile serializes the entire queue, which is why the first tuning answer is often "raise it", and why a per-reconcile timeout matters more than raw parallelism. Raise it from measurement: reconcile duration × object count ÷ target latency, capped by what the API server and downstream tolerate.
- **Per-item exponential backoff** is the default limiter; its base and max decide whether a broken dependency produces a retry storm or a slow burn. Tune the base to the dependency's recovery time.
- **A global bucket** bounds the fleet: `BucketRateLimiter` alongside the per-item limiter prevents a thousand newly-created CRs from issuing a thousand simultaneous lists.
- **A permanent failure should not consume the limiter.** Return success with `Ready=False`; otherwise the object retries forever at the backoff ceiling and pollutes error-rate alerts.

## Predicates: cut reconciles at the source

- `GenerationChangedPredicate` for spec-only controllers (status writes no longer re-trigger).
- `LabelChangedPredicate` when labels drive selection.
- A custom predicate that compares only the fields you read, for high-churn kinds.
- **Filtering in the predicate is cheaper than filtering in `Reconcile`:** the event never enters the queue, the object never wakes a worker, and the queue metrics stay honest.

## Scale testing

- **Hundreds of CRs in kind** is a cheap, reliable test and finds the quadratic loop (a `List` per child, a `Get` per reference). Create them with a script, not by hand.
- **Measure four things:** reconcile duration p99, queue latency p99, API request rate, and resident memory as CR count rises. A curve that bends upward is a design problem; a flat line at the wrong level is a tuning problem.
- **Report numbers as a hypothesis, not a spec.** Published accounts of very large clusters show throughput degrading non-linearly once watch caches dominate; your operator's curve depends on object size, watch scope, and write frequency. Measure yours at 2× and 5× the expected steady state.

## Profiling a controller

```console
go tool pprof -top http://127.0.0.1:8082/debug/pprof/profile?seconds=30
go tool pprof -inuse_space http://127.0.0.1:8082/debug/pprof/heap
go tool pprof -top -cum http://127.0.0.1:8082/debug/pprof/profile?seconds=30
```

- **`-inuse_space` tells you what the cache holds; `-alloc_space` tells you what reconcile allocates.** The two fixes are unrelated: shrink the cache versus reuse or avoid copies.
- **`go tool trace`** when the symptom is latency rather than CPU: scheduler stalls, GC pauses, and blocked syscalls on cache sync.
- **`-race` is for tests, not production**; a race-enabled binary is several times slower and its memory profile is not yours.

## Sources

| Tag | Source |
|---|---|
| `[CRT]` | controller-runtime cache and client options — https://pkg.go.dev/sigs.k8s.io/controller-runtime/pkg/cache |
| `[K8SAPI]` | Server-side apply and field ownership — https://kubernetes.io/docs/reference/using-api/server-side-apply/ |
| `[PROF]` | Go diagnostics (pprof, trace) — https://go.dev/doc/diagnostics |
