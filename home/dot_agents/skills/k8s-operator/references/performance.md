# Performance and Cache

**Load this reference when:** reconcile is slow, the API server is under pressure from the controller, memory grows with cluster size, the queue lags, the controller has thousands/tens of thousands of CRs, steady-state churn or restart/auth storms appear, dynamic child kinds overwhelm `.Owns()`, or you need a scale test, sharding, watch-resilience, memory-trimming, cache scope, stale-read or read-your-writes design.


## The cost model

At scale, an operator's cost is five numbers, and only one of them is CPU inside `Reconcile`:

1. **API calls** per reconcile — writes, direct reads, and list calls that bypass the cache.
2. **Cache memory** — every object the manager watches is stored, decoded, and indexed in the process; object size, not just object count, matters (CRD schemas, Pod specs/status, annotations).
3. **Queue latency** — time from an event to a reconcile starting, governed by concurrency and rate limits.
4. **API-server watch dispatch** — every watcher on a type is evaluated per event; CRD watch dispatch is currently O(watchers) per event, unlike indexed built-in types.
5. **Client/discovery cost** — building clients for remote clusters re-fetches aggregated discovery, which scales with the cluster's CRD count.

A profile showing `encoding/json` or `runtime.mapaccess` at the top is usually a symptom of (1), (2) or a missing index — not a Go micro-optimization. At 10k+ CRs, raising `MaxConcurrentReconciles` on one process cannot fix CPU/memory ceilings or a single-point-of-failure; plan scale-out and watch/memory budgets explicitly.

## Reconcile churn: short-circuit safely

Steady-state CRs still get reconciled for child events, status writes, periodic resyncs, and timestamps. At 10k+ CRs, "already converged" must be cheap, but a durable "done" flag can hide real drift and break level-triggering. Short-circuit on **cheap observations that match**, never on an unverified claim:

- **Handle deletion first.** `deletionTimestamp != nil` and finalizers take precedence over every short-circuit; skipping them strands objects forever.
- **`status.observedGeneration == metadata.generation` means "I saw this spec", not "the world is converged".** Also check the conditions/child generations/UIDs you already have in cache, and keep watches for drift. An external system whose state is not watchable still needs a poll (with jitter/cap, below) — the marker must not suppress it.
- **A "reconcile-completed" marker is a cache of a prior observation.** If you add one (annotation/condition), it must be invalidated by spec changes, child events, UID replacement, and a maximum verification age, and it must never bypass deletion/finalizer logic. Prefer the cheaper combination of generation comparison + cached child diff + precise predicates unless an expensive external call is the thing you are skipping.
- **No-op reconciles must write nothing.** Do not update a `lastReconciledAt` timestamp, heartbeat annotation, or unchanged condition. `meta.SetStatusCondition` only changes `lastTransitionTime` on a status transition; writing a fresh timestamp every pass creates the next event that re-triggers the pass.
- **Generation predicates filter own-status events, not child drift.** Pair `GenerationChangedPredicate` (with deletion handling) on the CR with child watches/indexes; if status is user-editable or observed by another controller, don't filter it blindly.
- **Apply children from one cached list, not per-child Gets/Updates.** A per-child API call inside a reconcile turns count of children into a wall of round trips; large pipeline controllers have hit per-task list/API loops (`[TEKPERF]`). List once by owner label/field index, diff, and SSA only what changed.

Avoid duplicating work when child events and a resync arrive together: the work queue deduplicates the key, and a cheap no-op check makes the duplicate pass bounded. Measure churn with `controller_runtime_reconcile_total{result="success"}` rate vs CR count and watch-event rate; if steady-state reconciles/sec keeps rising with no spec changes, find the writer producing the events, not the reconcile loop.

## Scale-out: beyond one process

When CR count is 10k+ (or per-instance memory/CPU/throughput saturates), do not keep raising concurrency on one replica. Scale the reconciliation work across instances, but know that **naive sharding multiplies watchers and still caches every object**:

| Approach | What it gives | What it costs | Use when |
|---|---|---|---|
| **Single active + leader election** (standby replicas) | HA, one writer; standby caches stay cold unless `EnableWarmup` (beta) is on | one process's CPU/memory ceiling; one active shard | <10k CRs or modest reconcile cost (the default) |
| **Namespace/tenant sharding** (one operator per set of namespaces) | Hard isolation, simple ownership, natural cache bounds (`Namespaces`) | coarse migration granularity; pre-planned namespace→instance map; multiple deployments | tenants/business units map cleanly to namespaces (e.g. per-department operator) |
| **Label-scoped sharding with a sharder** (e.g. `timebertt/kubernetes-controller-sharding`: `ControllerRing`, shard `Lease`s, admission webhook assigns a shard label, per-shard label selector on cache/watches) | all shards active, each caches/watches only its slice, leader election disabled; drain-label handoff prevents concurrent ownership | extra sharder component/webhook on the assignment path; rebalancing moves objects with a brief reconcile gap; `generateName` unsupported for top-level objects (hash key is GVK/ns/name) | general CRs at 10k+, where per-shard memory/CPU must actually drop |
| **Server-side sharded list/watch** (KEP-5866, alpha 1.36, beta 1.38; `ShardedListAndWatch` gate enabled by default; `ListOptions.shardSelector`) | API server filters list/watch by hash range before sending; avoids N replicas each receiving/deserializing the full stream | client-go v0.38 exposes `sharding.NewShardRangeSelector` + informer `WithShardSelector`/`NewShardedListWatch` (with `shardInfo`-absent fallback); controller-runtime v0.25 (k8s.io v0.37) has no cache hook, so use a custom ListerWatcher/`WithTweakListOptions` until upgraded; not a membership/handoff mechanism | huge object counts where N× full streams/network/deserialization is the bottleneck |
| **Hash-in-predicate only** (each replica watches everything, predicate drops non-owned events) | simplest to add; reduces reconcile work | **does not reduce watch volume, cache memory, API-server watcher scanning, or network**; membership changes need a separate ownership/fencing mechanism; every replica still holds all CRs | only small/medium scale where cache/watch cost is already acceptable |

Rules that make sharding correct:

- **Hash key must be stable and available at admission.** Use GVK + namespace + name (the sharder above does this), not UID (unset at CREATE admission) or `generateName`. Hash owned children by their controller owner reference so they stay with the owner's shard.
- **Ownership handoff needs mutual exclusion.** When a shard is added or removed, a naive hash ring gives a gap or two owners. The sharder pattern uses per-shard `Lease`s, graceful lease release, and a **drain label**: the old shard stops reconciling, removes its shard/drain labels, then the webhook assigns the object to the new shard. A shard that loses its lease must stop/cancel its controllers. Idempotent writes and optimistic concurrency are the safety net, not the handoff protocol.
- **A selector-based watch changes cache visibility.** When the shard label is removed, the API server emits a `DELETE` watch event to the old shard's watch; handle drain/label-loss events even if normal predicates would filter them. List with the same selector you cache with.
- **Keep the sharder off the object hot path.** The reference design no longer watches sharded objects; it assigns during admission (webhook only on unassigned CREATE/UPDATE), watches only shard leases, and does periodic metadata-only syncs with `resourceVersion=0` from the API server watch cache. Its webhook is HA, short timeout, `failurePolicy: Ignore`, relying on the periodic sync for unassigned objects.
- **Watch count is a cost of sharding.** N shards = N watch connections on the same CRD. See the next section: at large N, API-server watcher dispatch can become the bottleneck even when each shard caches only 1/N of the objects.

**Do not confuse a `ShardingPredicate` across replicas with sharding at scale.** A predicate-only design can avoid duplicate reconciles, but all replicas still list/watch/cache the full collection; for 100k CRs that is N× memory and N× watch traffic. Verify that a sharding library narrows the cache/watch (label selector, namespace, or server-side shard selector) and has an ownership handoff before adopting it.

## API server watch cost: the hidden O(n)

Built-in types index watch dispatch: a Pod watch with `fieldSelector=spec.nodeName=node-42` is routed to a per-value bucket (`TriggerFunc`), so an event is not compared against every watcher.

**CRDs do not have this today.** CRD storage creates `StoreOptions` without `TriggerFunc`/indexers; all watches on a CRD land in `allWatchers` and every event is evaluated against every watcher — O(watchers) per event. `selectableFields` (GA in Kubernetes 1.32) narrows which objects pass, but adds predicate-based filtering in that same O(n) watcher scan, not indexed dispatch. This cost is in kube-apiserver and cannot be fixed by optimizing the controller's Go code. `[WATCHDISP]`

Consequences and mitigations:

- **Keep the number of concurrent watchers on one CRD bounded.** Dozens of shards each watching the same CRD with selectors multiply API-server CPU; sharding helps per-instance memory/CPU but can hurt the API server. Measure kube-apiserver CPU and watch streams alongside per-pod memory.
- **A single shared watch is cheaper for the API server than N selector watches**; namespace and label selectors still help caches and delivered objects but do not turn the CRD scan into O(1). The trade is per-instance cache/throughput versus API-server watcher CPU.
- **KEP-6034 ("Indexed Watch Dispatch ... for CRD SelectableFields") is not planned**: the enhancement issue was closed `not-planned` on 2026-12-17 after going stale. Do not plan a design around indexed CRD watch dispatch arriving. Track SIG API Machinery, but design for the current O(watchers) behavior. `[WATCHDISP]`
- **Server-side sharded list/watch (KEP-5866, alpha 1.36, beta 1.38)** is the current upstream mechanism for horizontal scale: `ListOptions.shardSelector` accepts `shardRange(object.metadata.uid, start, end)` (or `metadata.namespace`, with `||` for non-contiguous ranges), using a deterministic 64-bit FNV-1a hash so all API server replicas agree. The response metadata carries `shardInfo.selector`; if `shardInfo` is absent, the server did not honor the selector and the client must fall back (e.g. filter locally). Beta 1.38 makes `ShardedListAndWatch` default-on and adds client-go helpers `sharding.NewShardRangeSelector`, informer `WithShardSelector`, and `cache.NewShardedListWatch`, plus server support for custom resources/unstructured clients; controller-runtime v0.25 (k8s.io v1.37) has no cache hook, so use a custom ListerWatcher/`WithTweakListOptions` there, and the sharded informer helper on client-go v0.38 with its `shardInfo` fallback. It is feature-gated (`ShardedListAndWatch`) and does not define ownership or rebalancing; a sharder/lease protocol remains your job. `[SHARDWATCH]`
- **Streaming list is stable in Kubernetes 1.38.** Informers open a watch (`sendInitialEvents=true` / streaming list from the API server watch cache) and get existing objects as a stream ending with a bookmark instead of paging a huge LIST from etcd; `WatchList`/`WatchListClient` are locked on in 1.38. Initial sync still allocates the full cache; scope/transform it. `[K8S138]`

### Watch reconnects and failover

- **client-go's Reflector already resumes from the last resourceVersion** after a transient watch drop and relists only when the RV is expired (`410 Gone`) or missing/too large. Do not add a custom reconnect that falls back to a full List on every disconnect — that turns a brief network blip into a cluster-wide LIST storm. If you own the watch loop, implement "watch again from last RV with jittered backoff; relist only on expiration", and bound concurrent reconnects per API server. This is the mechanism behind large-scale "watch-after-watch" designs; client-go gets it by default, custom clients must match it. Monitor `store_resource_version` and watch reconnect/error rate.
- **Warm standby needs explicit opt-in for controller sources.** The manager starts caches before leader election, but controller `For`/`Owns`/`Watches` sources start in `Controller.Start`, which runs **after** acquiring leadership; only informers created during setup (e.g. index fields) sync early. Without warmup, a new leader starts all sources and lists from scratch. controller-runtime v0.25 offers beta `controller.Options{EnableWarmup: ptr.To(true)}` / `ctrl.Options.Controller.EnableWarmup` (default false; warm replicas design, PR #3192) to start sources and queues while on standby; it duplicates initial list/watch traffic and raises `workqueue_depth` during warmup. Opt in deliberately, measure leader-failover time at target object count, and measure API-server/watch load from the standby. `[WARMRT]`
- **Readiness gates failover, and it is not automatic.** A replica that is not cache-synced must not report ready, or traffic/leader handoff happens before it can serve. controller-runtime's scaffold `readyz` is only `healthz.Ping`; add a custom check (see [operations.md](operations.md)). Keep liveness process-only. A standby without `EnableWarmup` intentionally has not started controller sources.
- **Resync is not a relist**: `SyncPeriod` re-emits cached objects; it does not refresh from the API server. Do not use it as a watch-recovery mechanism (see "Watch reconnects and failover" above).

## Child watches: `.Owns()` versus an inventory

`.Owns(&Child{})` registers a watch/informer for that fixed Go type and maps owner references back to the parent. It is the right default when the child kinds are known at build time and their cached cardinality is bounded. It is the wrong default when users choose the child kinds or when one type is huge:

| Pattern | Watch/cache set | Reaction | Use when |
|---|---|---|---|
| `.Owns()` / fixed `Watches` | one informer per child type; default cache is whole-type unless namespace/label/field-filtered; O(type) memory, cluster-wide watch | millisecond event-driven | fixed, few kinds with bounded objects; narrow the cache with selectors and `Transform` |
| Filtered `Watches` | fixed set of GVKs; cache narrowed by namespace/label/field; predicates map only relevant children | event-driven, lower memory | known kinds but high cardinality; watch only the slice you own |
| ResourceTracker / inventory pattern | controller watches only its own CRD(s) plus an inventory CR that records expected children (and optionally rendered specs); fixed watch set independent of child kinds | periodic reconcile (`RequeueAfter`) checks and self-heals; no instant child events | dynamic/user-defined kinds, platform engines, or kinds whose informers would cache the cluster; acceptable bounded staleness |
| One informer per child kind dynamically | number of informers grows with kinds; each caches its type unless scoped | event-driven | only with strict kind budget and filtered caches; never create an informer per CR |

KubeVela's ResourceTracker pattern is the reference for the third row: its Application controller watches three KubeVela CRDs and no rendered children; the tracker records the desired objects and periodic reconciliation re-applies and detects drift. The trade is explicit: loss of millisecond reaction, periodic API reads, and an inventory lifecycle to maintain (GC, schema, deletion). Budget the resync interval (jitter it, stagger across CRs) and rely on the parent's `RequeueAfter`; do not use this pattern for safety-critical immediate drift detection without a bounded SLO. `[RTRACK]`

## Clients and discovery at fleet scale

- **Reuse clients and REST mappers.** Creating a controller-runtime client per reconcile (common in controllers that talk to remote/target clusters) triggers aggregated discovery on first lookup; on a cluster with ~1,500-2,000 CRDs that is a multi-megabyte download per managed resource per reconcile. Crossplane's provider-kubernetes measured ~2.1 GiB peak RSS / ~1,000m CPU and 614 discovery requests per round; caching clients by credential digest cut the discovery traffic to 3 requests per round, and with the runtime cache defaults peak heap went from 450 MiB to 72 MiB. Cache the built client (including HTTP transport and RESTMapper) per credential set; bound the cache, rotate on credential change, and expose hit/miss/eviction metrics. `[XPCACHE]`
- **Do not build a client inside `Reconcile`** for the same cluster or for every external request; construct once in `main`/context or cache with a bounded keyed cache.
- **Share authenticated clients by identity, not by CR.** A restart with one client per CR makes every CR authenticate at once (the Infisical v1 failure mode: OOM restart → all resources re-auth → rate limit). Key the cache by endpoint + auth identity + credential version (object UID/resourceVersion, not raw secret material), use `singleflight` so only one goroutine performs the token exchange/connection setup per identity, reuse HTTP transports, and invalidate on credential rotation. Bound the cache (LRU/TTL), never share a client across distinct tenants/identities, and test concurrent cold starts for the number of token requests (`-race` + counting fake authenticator). `[AUTHSTORM]`
- **One long-lived client per cluster** is not enough if credentials differ per tenant; the sharing key is the effective identity and permission set, not the namespace.
- **Keep discovery small on the source cluster too**: strip CRD schemas from cache, avoid storing large unstructured objects, and watch specific GVRs instead of full discovery-driven caches where possible.

## Startup and restart storms

A restart is a fleet-wide event: every controller replica starts informers, lists caches, and enqueues every existing CR; external-auth operators add a login stampede.

- **Cache fill is not a manual List loop.** Informer Reflectors list through client-go's pager (default page size 500 when paging is used); on the fallback List path they disable pagination only when `resourceVersion` is non-empty and non-zero and `Limit` is unset, to use the API server watch cache (RV `"0"` still paginates; watch-list mode uses `WatchListPageSize`). Do not hand-write an unpaged `List` in `main` or `SetupWithManager`; if you must read directly, set `Limit` (e.g. 500) and follow `Continue` tokens with `APIReader` (see "Watch reconnects and failover" above). `[PAGSIZE]`
- **There is no operator "post-start hook".** That is a kube-apiserver extension point. controller-runtime starts HTTP/webhook servers, caches (synced), non-leader-election `Runnable`s, `Warmup` runnables (`Warmup(context.Context) error`), then leader-election runnables; plain `mgr.Add(fn)` defaults to the leader-election group unless it implements `NeedLeaderElection() false`. Controller sources enqueue initial objects when the controller starts (after leadership, or in warmup), not at manager cache sync. A custom runnable that registers additional informers must call `WaitForCacheSync` itself. Never batch-process CRs in `main` before cache sync.
- **Pace initial work.** A controller start enqueues all existing objects, but only after leadership (or warmup); in v0.25 the default priority queue assigns initial-list/resync entries low priority. Use an explicit global item rate limiter (e.g. composite `MaxOfRateLimiter` with a typed bucket) plus bounded `MaxConcurrentReconciles` so startup is a ramp. A `ReconciliationTimeout` bounds each pass (`controller.Options.ReconciliationTimeout`, v0.25). On standby replicas with `EnableWarmup`, the queue is already populated; without it, sources start on leadership.
- **Cap per-reconcile fan-out and stagger periodic work.** A periodic inventory/resync loop over thousands of CRs must not fire at once: jitter intervals per object (hash of UID/name) and do the sweep through the work queue, not an inline goroutine loop.
- **Make startup measurable:** count reconciles/sec and queue depth in the first minutes after restart, API QPS/429s, cache sync duration, and external auth calls per identity. A restart test belongs in the scale suite.

## Writes: the expensive half

| Path | Bytes | Conflicts | Use |
|---|---|---|---|
| Server-side apply with a stable field owner | only the fields you own | rare, resolvable by ownership | default for owned children |
| Merge patch of a computed diff | small | rare | narrow changes |
| Full `Update` | the whole object | every concurrent writer | only when you truly own every field |
| `Status().Patch` | small | rare | the only status write path |

- **One status write per pass, only when it differs.** Compare the computed status with the stored one; a write per pass doubles API traffic and fires a watch event to every consumer.
- **SSA ownership conflicts are diagnosis, not noise.** `kubectl get <obj> --show-managed-fields -o yaml` names the field owner that disagrees; fighting it with `ForceOwnership` hides a design bug (two controllers writing the same field).
- **There is no multi-object batch write API for Kubernetes resources.** Compute all desired children from one cache list, then issue only the changed SSA patches — with **bounded concurrency** (e.g. `errgroup.SetLimit`, a few workers per reconcile, shared API budget), not an unbounded goroutine per child and not a serial per-child read-modify-write. Every object is still a round trip; the savings come from fewer objects touched, smaller patches, and overlapped latency. On partial failure, record what succeeded and let the next level-triggered pass converge; do not hold a transaction assumption across objects.
- **Do not build a cross-CR "status batcher".** Status is per-object, optimistic-concurrency controlled, and needs immediate visibility; buffering several objects' status writes in one process adds stale status, lost-write, and shutdown-flush failure modes, and the API has no batch endpoint to justify it. One `Status().Patch` per reconcile when changed is already batched. Batch only external telemetry/metrics writes, with a bounded buffer, idempotency and flush-on-shutdown.

## Concurrency and rate limiting

- **`MaxConcurrentReconciles` defaults to 1** — a single slow reconcile serializes the entire queue, which is why the first tuning answer is often "raise it", and why a per-reconcile timeout matters more than raw parallelism. Raise it from measurement: reconcile duration × object count ÷ target latency, capped by what the API server and downstream tolerate. Concurrency is across different keys: the work queue never runs two reconciles for the same CR at once, so conflicts on one CR are not a reason to lower it (and there is no magic ceiling such as 10 — measure queue latency and API error rate).
- **Client-side rate limits are also part of the budget.** Bare `rest.Config` defaults to QPS 5 / burst 10, but controller-runtime's `ctrl.GetConfigOrDie()` sets `QPS=-1` when unset, disabling client-side rate limiting in favour of API Priority and Fairness. If you want client-side pacing, set `QPS`/`Burst` explicitly (a positive QPS re-enables it); otherwise budget through APF and monitor `rest_client_requests_total{code,method,host}` and `429`/`409`.
- **Close the feedback loop; do not tune by feel.** Watch `workqueue_depth`, `workqueue_queue_duration_seconds`, `controller_runtime_reconcile_time_seconds`, API request rate/latency, and `429`/`409` together. If queue depth and API latency both rise, concurrency or QPS is beyond the API server's capacity — raising workers makes it worse. Use API Priority and Fairness (`FlowSchema`/`PriorityLevelConfiguration`) to give the operator an isolated share of API concurrency (a cluster-admin decision; document the class you need rather than assuming you own it), and add admission/read backpressure before adding replicas.
- **Worker count is bounded by the API server and downstream capacity, not by CR count.** "Workers ≈ number of CRs" is not a usable rule at 10k+; thousands of idle workers add goroutines/memory and can multiply bursts when events arrive. Start small (default 1, tune upward with queue latency and API latency flat), and recognize that a workqueue deduplicates keys and never runs the same CR concurrently.
- **Per-item exponential backoff** is the default limiter. In controller-runtime v0.25 the priority queue is enabled by default and its default limiter is item-only (5ms–1000s); the classic 10 QPS/100 burst bucket applies only with `UsePriorityQueue=false`. Set the base/max to the dependency's recovery time.
- **A global bucket is explicit.** When using the default priority queue, compose a `MaxOfRateLimiter` with a typed bucket limiter (or supply a custom `RateLimiter`) to prevent a thousand newly-created CRs from issuing a thousand simultaneous lists; the default no longer includes one.
- **A permanent failure should not consume the limiter.** Return success with `Ready=False`; otherwise the object retries forever at the backoff ceiling and pollutes error-rate alerts.
- **Do not use `RequeueAfter` as the retry mechanism.** Transient failures return an error so the item-scoped backoff applies; `RequeueAfter` is for a known next poll/expiry. A timer and a real event for the same key coalesce in the queue, so no status bookkeeping is needed to avoid duplicate scheduling. At 10k CRs a short fixed interval is a permanent 10k/interval reconcile load — use watch where possible, jitter and lengthen polling to the allowed staleness.
- **Be careful with latency-adaptive `RequeueAfter`.** Lengthening polls when API latency/queue depth rises (and shortening when healthy) can help low-priority periodic sync, but a global metric is a feedback loop: hysteresis, min/max bounds, per-object jitter, and reset-on-change are mandatory. Never delay error retries (use backoff) or time-critical convergence; APF and client-side rate limits are the primary backpressure, and adaptive polling must not silently violate freshness SLOs.

## Predicates: cut reconciles at the source

- `GenerationChangedPredicate` for spec-only controllers (status writes no longer re-trigger).
- `LabelChangedPredicate` when labels drive selection.
- A custom predicate that compares only the fields you read, for high-churn kinds.
- **Filtering in the predicate is cheaper than filtering in `Reconcile`:** the event never enters the queue, the object never wakes a worker, and the queue metrics stay honest. Predicates do not reduce cache memory or API-server watch load — that is `cache.Options` (see "Watch reconnects and failover" above).

## Scale testing

- **Hundreds of CRs in kind** is a cheap, reliable test and finds the quadratic loop (a `List` per child, a `Get` per reference). Create them with a script, not by hand.
- **Measure seven things, per shard and aggregate:** reconcile duration p99, queue latency p99, API request rate/latency, API-server CPU/watch streams, resident memory, cache object count/bytes (not just heap total), and leader-failover/rebalance time. A curve that bends upward is a design problem; a flat line at the wrong level is a tuning problem.
- **Test the quiet steady state:** create N converged CRs, record events/reconciles/writes/series for several minutes, and assert the rate is near zero (no timestamp/heartbeat writers). Test a cold restart of the controller with all N CRs present and measure startup time-to-converged, peak API QPS, peak queue depth, and external token requests per identity (shared identity must be ~1, not N). Exercise dynamic child kinds through your inventory path and verify the watch/cache set does not grow with kinds. Also assert metric series count stays bounded while creating/deleting CRs (including after deletion — stale label sets must not accumulate).
- **At 10k+ scale, test the failure transitions too:** scale shards up/down and verify no double reconciliation during drain; kill a shard and measure takeover; drop a watch connection/force `410 Gone` and measure relist time/API traffic; restart a replica and measure cache sync. Do not only measure steady-state reconcile time.
- **Test the sharding/ownership handoff explicitly:** assert that at most one opener writes an object during rebalance, that drained objects stop reconciling on the old shard, and that `DELETE` watch events from label removal are handled. Use envtest/kind with a fake hook or the real sharder; a benchmark of reconcile throughput without rebalancing misses the hard part.
- **Report numbers as a hypothesis, not a spec.** Published accounts of very large clusters show throughput degrading non-linearly once watch caches dominate; your operator's curve depends on object size, watch scope, write frequency, and shard/watch count. Measure yours at 2× and 5× the expected steady state.

## Profiling a controller

```console
go tool pprof -top http://127.0.0.1:8082/debug/pprof/profile?seconds=30
go tool pprof -inuse_space http://127.0.0.1:8082/debug/pprof/heap
go tool pprof -top -cum http://127.0.0.1:8082/debug/pprof/profile?seconds=30
```

- **`-inuse_space` tells you what the cache holds; `-alloc_space` tells you what reconcile allocates.** The two fixes are unrelated: shrink the cache versus reuse or avoid copies.
- **`go tool trace`** when the symptom is latency rather than CPU: scheduler stalls, GC pauses, and blocked syscalls on cache sync.
- **`-race` is for tests, not production**; a race-enabled binary is several times slower and its memory profile is not yours.
- **Initial cache fill is a list or a streaming list.** Current client-go/controller-runtime versions open the watch with `sendInitialEvents=true` (streaming list: alpha 1.27, beta 1.32, client-go default-on since 1.35, stable in 1.38) and fall back to LIST when unsupported. Memory still holds every cached object; the streaming form mainly avoids buffering the whole initial response. Do not assume a plain LIST appears in API audit logs or metrics. `[K8S138]`
- **Staleness telemetry (recent client-go, Kubernetes 1.36+):** `store_resource_version` is emitted by client-go's shared-informer metrics only when an `InformerMetricsProvider` is registered (kube-controller-manager does; controller-runtime v0.25 does not by default). Either wire a provider or expose your own last-seen RV gauge; `stale_sync_skips_total` is KCM-only. controller-runtime v0.25+ adds an experimental read-your-writes client and a wait-duration metric — check version caveats. `[STALE]` `[CRTREL]`


## Read path and cache



`controller-runtime` is not a client that happens to cache. The cache is the operating model: **reads come from memory, writes go to the API server, and feedback arrives through a watch.**

| Call | Path | Consistency | Cost |
|---|---|---|---|
| `r.Get` / `r.List` (cache-backed) | local informer store | eventually consistent; may lag a write | a map/index lookup plus a deep copy; no API call |
| `r.Create` / `Update` / `Patch` / `Apply` / `Delete` | API server directly | linearizable at commit | a round trip; `409 Conflict` on stale `resourceVersion` |
| `mgr.GetAPIReader()` | API server directly | current at call time | a round trip plus deserialization |
| `r.Get`/`List` for `DisableFor` types or unstructured objects | API server directly | current at call time | a round trip per call |

Two consequences:

- **The cache is warmed before the first `Reconcile`.** The manager performs the initial list/watch (or streaming list) for registered informers and populates indexes before workers start. Even the first `Get` is fast. Before `mgr.Start()`, a cache-backed `Get`/`List` returns `ErrCacheNotStarted` (the client object itself is available); use `APIReader` for initialization reads.
- **Watch refreshes come through the Reflector; `SyncPeriod` resync is not a relist.** A resync re-emits the current store to handlers (`OnUpdate(old, old)`) with no API traffic. Since old and new are identical, `GenerationChangedPredicate` and other old-vs-new predicates drop it. A real relist happens only after `410 Gone` or an informer restart.

### Read-after-write and staleness

The cache catches up asynchronously after a write. Inside that window (usually milliseconds, with no upper bound), `Get` returns the previous object. This is the single most common source of controller bugs.

- **Do not rely on read-after-write in reconcile logic.** Make the loop idempotent: if a write has not appeared yet, the next reconcile (triggered by the watch or a requeue) converges it. Waiting with a sleep or a manual re-Get does not fix a race — a concurrent write can happen between any two calls.
- **A live read does not make a decision linearizable.** Checking, then acting, is still two steps unless the write itself is conditional (optimistic lock, SSA with ownership). See the controller-runtime FAQ and [reconcile.md](reconcile.md).
- **Never build "read cache, and if missing/stale, fall back to the API".** That is the split-brain pattern the cache prevents. Choose one path per query and state why.
- **Every object from an event is a snapshot, not the state.** Predicates and handlers can run after the store has moved past their event, including `NotFound` for an object deleted since. Re-read the CR inside `Reconcile`; never branch on an object carried in from an event.

### Read-your-writes consistency

- **controller-runtime v0.25+** has an experimental read-your-writes cache client. Configure it through the manager: `ctrl.Options{Client: client.Options{Cache: &client.CacheOptions{EnableReadYourWritesConsistency: ptr.To(true)}}}` (the manager fills `Cache.Reader`; a direct `client.New` with no `Cache.Reader` bypasses the cache and RYW has no effect). Reads block until the cache has observed all writes that started before the read; `DisableReadYourWritesConsistency` opts individual requests out; `EnableReadYourWritesConsistency` is `*bool`, default false. It is scoped per representation (typed/unstructured/`PartialObjectMetadata`) and exposes a wait-duration metric. The source warns it does not work correctly when a resource has more than one namespace configured, and the API may change — read the pinned version's docs before enabling in production. Until then, design the loop to tolerate stale reads. `[CRTREL]`
- **client-go v0.36+** (Kubernetes 1.36) added `AtomicFIFO`, `Store.LastStoreSyncResourceVersion()`, and `ConsistencyStore` (`WroteAt`, `EnsureReady`, `Clear`) so informer-based controllers can skip a reconcile when the store is behind their last write; client-go also exposes the `store_resource_version` metric. `kube-controller-manager` uses it for a few controllers behind feature gates; controller-runtime integration is separate — do not assume the APIs exist in your pinned version.

### Cache memory and scope

The cache is the operator's largest memory consumer in a big cluster, and **predicates do not bound it** — a predicate filters events, while the informer lists, watches, caches and indexes the whole type. Scope at the **manager**, before any controller runs (options are manager-wide, so every controller agrees):

```go
Cache: cache.Options{
	DefaultTransform: cache.TransformStripManagedFields(),
	ByObject: map[client.Object]cache.ByObject{
		&corev1.Secret{}: {
			Namespaces: map[string]cache.Config{"thing-system": {}},
			Label:      labels.SelectorFromSet(labels.Set{"app.kubernetes.io/managed-by": "thing-operator"}),
		},
		&appsv1.Deployment{}: {
			Label:     labels.SelectorFromSet(labels.Set{"app.kubernetes.io/managed-by": "thing-operator"}),
			Transform: cache.TransformStripManagedFields(),
		},
	},
}
```

- **`Namespaces` / `DefaultNamespaces`** bound a namespace-scoped deployment; a cluster-wide Pod watch on 5 000 nodes is gigabytes for objects the operator may never read.
- **`Label` / `Field`** are pushed into the watch, keeping non-matching objects out of memory entirely; `DefaultLabelSelector` / `DefaultFieldSelector` apply to every type. CR field selectors use `selectableFields` (stable Kubernetes 1.32, max 8); they are separate from local `IndexField`.
- **`Transform`** runs before an object lands in the store. `TransformStripManagedFields()` removes the `managedFields` blob (often ~30%+ of memory) and reads nothing reconcile needs. Object **size**, not just count, is the other axis: a CRD watcher needs only group/kind/`Established`, but a default cache stores every CRD's full OpenAPI schema. Crossplane's transform (drops schema/`managedFields`/last-applied) cut a provider from ~630 MiB to ~83 MiB on 2,045 CRDs; the same trim applies to Pod annotations/finalizers/status at 100k+ Pods. `[XPCACHE]`
- **A transformed object is a read-only projection — never write it back.** `Update` sends missing fields as absent and loses them. Use `Patch`/SSA with owned fields, or re-read the full object through `APIReader`/uncached path before a full `Update`. Keep fields used by predicates, indexes and identity (UID, resourceVersion, ownerReferences, labels), or those readers silently break. Custom transforms are per-type and must be tested against real objects. `[XPCACHE]`
- **`DisableFor`** (under `client.Options.Cache`, i.e. `client.CacheOptions.DisableFor`) makes the manager client's `Get`/`List` go direct for that type and prevents those reads from creating an on-demand informer. It does **not** remove an informer required by `For`/`Owns`/`Watches` or an index; that type is still listed, watched, cached and emits events. Crossplane's `--no-enable-secret-cache` traded ~12-18% more requests per round for memory that no longer scales with Secret count — keep the cache if the API server is the bottleneck; decide with measurements.
- **`ReaderFailOnMissingInformer`** defaults to `false`: a cache `Get`/`List` for a type with no informer starts a cluster-wide informer on demand. Set it to `true` for dynamic/unstructured GVKs or a strict watch set; missing types then return `ErrResourceNotCached` (not `NotFound`). Separately, `client.CacheOptions.Unstructured` defaults to `false`, so unstructured reads bypass the cache unless explicitly enabled.
- **A filtered cache hides out-of-scope objects:** `Get`/`List` return `NotFound`/an empty list even though the object exists; list with the same selector you cached with. Cache selectors do not narrow RBAC — the SA still needs `list;watch` on the whole type. See [security.md](security.md).
- **Do not watch high-churn kinds you do not own.** Watching Pods to detect "my Deployment's pods are ready" is a reconcile per pod event; use the Deployment's status or a predicate. `PartialObjectMetadata` (below) caches only `ObjectMeta`.

### High-cardinality kinds

| Kind | Why it hurts | Prefer |
|---|---|---|
| Secret | Helm release secrets are ~100 KiB each; caching all of them is huge and grants read access to all | label/namespace selector, or `DisableFor` + direct `Get` (with `resourceNames` RBAC), provided no controller watch/index still creates an informer |
| ConfigMap | similar payload size and cardinality | field selector by name, or direct read |
| Event | very high churn, rarely needed in a cache | do not watch; query the API when needed |
| Pod | thousands per cluster, churn from every kubelet | watch only if you must; narrow by namespace/label; prefer the owning workload's status |
| Node | `status.images` alone is tens of KiB per node | metadata-only or direct read |

### Metadata-only watches


When only existence, labels, annotations, owner refs or finalizers matter, use `metav1.PartialObjectMetadata` (`PartialObjectMetadataList`) with the GVK set. The store keeps `ObjectMeta` only — for Secrets the saving can be an order of magnitude. It cannot filter on `spec`/`status` fields, because those fields are absent. A metadata-only watch is also how you get change events for a type whose full objects you read directly. Use `builder.OnlyMetadata` or `builder.WatchesMetadata` for this; if you enable it for a type, read that type through `metav1.PartialObjectMetadata` too, because a typed `Get`/`List` can create a second full informer/cache (or use `APIReader`/`DisableFor`).

### Indexes: make lookup cheap before it is a list

```go
if err := mgr.GetFieldIndexer().IndexField(ctx, &corev1.Pod{}, "spec.nodeName",
    func(o client.Object) []string {
        pod := o.(*corev1.Pod)
        if pod.Spec.NodeName == "" { return nil }
        return []string{pod.Spec.NodeName}
    }); err != nil { return err }

var pods corev1.PodList
err := r.List(ctx, &pods, client.MatchingFields{"spec.nodeName": "node-1"})
```

- **`MatchingFields` needs an exact matching `IndexField`.** Without one, controller-runtime returns an error (it does not silently scan). The index name is an arbitrary string key — the same string must be used at registration and query time.
- **The indexed value is computed.** Return composite keys (`ns/name`), lowercased values, or time buckets (index `now.Truncate(5m)` to query "older than 5 minutes") as long as it is derivable from the object.
- **Equality only.** No ranges, sorting, or aggregates. The store index cannot depend on other objects.
- **`MatchingLabels` is not an index.** It still walks the candidate set under the store lock and evaluates the selector before deep-copying, so it skips copies but is O(n) in cached objects. Use namespace scope, a field index, or a cache label selector to shrink the walk itself. For a handful of deterministic names, direct `Get` is O(1) per lookup; for diffing all owned children, one indexed List beats a per-child `Get`/`Update` loop.
- **Indexes cost memory.** Each maps values to key sets. Index the lookups your design actually makes; do not index speculatively.
- **The fake client needs the same indexes** via `WithIndex`; a test that forgets it fails only at runtime.
- **Server-side field selectors are a different feature.** A CRD's `selectableFields` lets clients filter on the API server; it does not populate a controller-runtime store index. Register `IndexField` for cache-backed `List`.

### When to bypass the cache

Use `mgr.GetAPIReader()` (or `DisableFor`) for:

- **Reads before `mgr.Start()`** — the cache client returns `ErrCacheNotStarted`.
- **One-off reads of a type you do not watch** — starting an informer for one operation is expensive.
- **Genuine pagination** through `client.Limit` + `client.Continue` — the cache client rejects incoming `Continue`, treats `Limit` only as truncation (an arbitrary subset, not a stable first page), and sets a sentinel `ListResult.Continue` on its own responses; never follow it as a cursor.
- **Rare linearizable decisions** where a stale answer changes an external side effect.

Keep a direct read out of hot paths, and write the reason in a comment. `APIReader` is not a staleness workaround: it does not prevent concurrent writes between reads and decisions.

### Ownership and mutation rules

- **`r.Get` / `r.List` return deep copies by default.** Mutate them freely; `UnsafeDisableDeepCopy` is safe only if nothing (including other controllers) mutates the result.
- **Predicates and event handlers receive the informer's shared objects** with no copy. Mutating `e.ObjectNew` or the object in a map function corrupts the cache for every controller in the manager. `DeepCopy()` before any mutation.
- **Never write from a predicate or handler.** Enqueue, then do the write in `Reconcile`.
- **`Reconcile` re-reads the CR.** The event only carries a name.

### Recent controller-runtime and client-go changes worth knowing

| Version | Change | Practical rule |
|---|---|---|
| controller-runtime v0.25+ | experimental `EnableReadYourWritesConsistency` in `client.CacheOptions`; wait-duration metric | evaluate per version; does not work correctly when a resource has more than one namespace configured |
| controller-runtime v0.25+ | opt-in client-go REST client metrics and configurable latency buckets | enable them when tuning API pressure; label cardinality is bounded |
| current controller-runtime/client-go | streaming list (`sendInitialEvents=true`) starts a watch with synthetic initial events, falling back to list when unsupported | snapshot semantics are unchanged; no action needed, but do not assume a plain LIST in audit logs |
| client-go v0.36+ | `AtomicFIFO`, `LastStoreSyncResourceVersion`, `ConsistencyStore`, `store_resource_version` metric | available for custom informers; controller-runtime support is separate |
| Kubernetes 1.32+ | CRD `selectableFields` (max 8 fields) stable | lets server-side field selectors work on CRs; separate from local `IndexField` |
| Kubernetes 1.37+ | `StorageVersionMigration` GA, enabled by default | use instead of hand-rolled CR rewrite jobs (see [operations.md](operations.md)) |

## Checklist

- Cache scope (`Namespaces`, `Label`, `Field`, `Transform`) is set for every high-cardinality type, at the manager, and every controller in the process agrees with it.
- A predicate is not being used as if it reduced cache memory; the cache is the boundary, the predicate is only an event filter.
- `Get`/`List` results outside a filtered cache are understood to be absent by design.
- Every `MatchingFields` query has a matching `IndexField`; the fake client test registers it.
- Custom `Transform`s keep every field predicates/indexes/identity read, and no code path `Update`s a transformed object back to the API server.
- No mutation of objects received from predicates or handlers; `Get`/`List` copies are not aliased into long-lived structs across writes.
- `APIReader` / `DisableFor` appear only on named paths, each with a reason; no cache-miss-to-API fallback.
- Reconcile tolerates stale reads and never depends on read-after-write; read-your-writes is opted into only with the version's caveats checked.
- Every cached `Get`/`List` type has `list` and `watch` RBAC (and `get` where direct reads or read-modify-write need it).
- No cache-backed `Get`/`List` runs before `mgr.Start()` (it returns `ErrCacheNotStarted`); `GetClient()` itself is safe to call.
- For strict/dynamic GVK sets, `ReaderFailOnMissingInformer` is enabled and unstructured caching is a deliberate choice.
- Staleness mitigation (if used) is tested against the pinned controller-runtime/client-go version, not against a blog post.


## Sources

| Tag | Source |
|---|---|
| `[CRT]` | controller-runtime cache and client options — https://pkg.go.dev/sigs.k8s.io/controller-runtime/pkg/cache |
| `[CRTREL]` | controller-runtime releases — https://github.com/kubernetes-sigs/controller-runtime/releases |
| `[CACHE]` | "How the controller-runtime Cache Actually Works" — https://kubernetes.io/blog/2026/07/29/controller-runtime-cache-explained/ |
| `[STALE]` | "Staleness Mitigation and Observability for Controllers" — https://kubernetes.io/blog/2026/04/28/kubernetes-v1-36-staleness-mitigation-for-controllers/ |
| `[K8SAPI]` | Server-side apply and field ownership — https://kubernetes.io/docs/reference/using-api/server-side-apply/ ; Field selectors and CRD `selectableFields` — https://kubernetes.io/docs/concepts/overview/working-with-objects/field-selectors/ |
| `[PROF]` | Go diagnostics (pprof, trace) — https://go.dev/docs/diagnostics |
| `[SHARD]` | Controller sharding reference design (ControllerRing, shard leases, label-scoped cache, drain handoff) — https://github.com/timebertt/kubernetes-controller-sharding |
| `[SHARDWATCH]` | KEP-5866 Server-Side Sharded List and Watch (alpha 1.36, beta 1.38) — https://www.kubernetes.dev/resources/keps/5866/ |
| `[WATCHDISP]` | KEP-6034 issue (CRD watch dispatch O(n), closed not-planned) — https://github.com/kubernetes/enhancements/issues/6034 |
| `[CARD]` | Tekton issue #9393: unbounded metric cardinality at scale (1.2M series) — https://github.com/tektoncd/pipeline/issues/9393 |
| `[RTRACK]` | KubeVela, "ResourceTracker Pattern: How Self-Healing Works Without Watching Every Resource" (2026) — https://kubevela.io/blog/2026/04/26/kubevela-resourcetracker-deep-dive/ |
| `[AUTHSTORM]` | Infisical, "Our Kubernetes Operator Didn't Scale, So We Rebuilt It" (2026) — https://infisical.com/blog/kubernetes-operator-rebuild |
| `[TEKPERF]` | Tekton issue #9572: per-task list hoisted out of loop — https://github.com/tektoncd/pipeline/issues/9572 |
| `[PAGSIZE]` | client-go pager defaults (`defaultPageSize = 500`) and Reflector paging behavior — https://github.com/kubernetes/client-go/blob/master/tools/pager/pager.go |
| `[WARMRT]` | controller-runtime warm replicas design (`EnableWarmup`, beta, default false) — https://github.com/kubernetes-sigs/controller-runtime/blob/main/designs/warmreplicas.md |
| `[XPCACHE]` | Crossplane, "Cutting Provider Memory by 80%: crossplane-runtime v2.4 and Client Caching" (2026) — https://blog.crossplane.io/cutting-provider-memory-by-80-crossplane-runtime-v2-4-and-client-caching/ |
| `[APF]` | Kubernetes API Priority and Fairness — https://kubernetes.io/docs/concepts/cluster-administration/flow-control/ |
| `[K8S138]` | Kubernetes v1.38 release notes (streaming list for informers stable) — https://kubernetes.io/blog/2026/12/16/kubernetes-v1-38-release/ |
| `[RBAC]` | RBAC good practices (list/watch and resourceNames limits) — https://kubernetes.io/docs/concepts/security/rbac-good-practices/ |
