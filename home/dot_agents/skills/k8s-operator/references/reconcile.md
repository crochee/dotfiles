# Reconcile, Go Implementation, and Finalizers

**Load this reference when:** writing, reviewing or debugging the reconcile loop — idempotency, cache reads, requeue policy, conflict retries, write storms, rate limiting, leader election, testability, Go/controller-runtime scaffolding (`main.go`, clients, watches, events, status), or finalizer ordering and cleanup.



A reconcile function takes a name and converges the world toward what the object says it wants. It is called again on any event, in any order, possibly twice in a row, possibly on an object that was deleted between the event and the call. Every rule here follows from those facts.

## The shape of one pass

```text
Get CR (ignore NotFound → success)
  → deletionTimestamp set? → cleanup (idempotent, confirm gone) → remove finalizer → return
  → ensure finalizer present (before creating anything external) → return/patch if added
  → compute desired state from the fresh CR + existing children
  → write only the diffs (create-if-absent / patch / SSA; delete orphans)
  → compute conditions + observedGeneration once, write status only if changed
  → return done, RequeueAfter, or a transient error
```

Long-running work (a cloud resource provisioning, a rollout, an external job) is **started, not awaited**. Record the operation ID/phase in `status`, return `RequeueAfter` or rely on a watch of the external object, and let a later pass observe completion. A reconcile that waits for readiness pins a worker and delays every other CR in the queue. A timeout helps bound a stuck dependency, but it does not make waiting inside reconcile the right design.

## Level-triggered

The request is a hint, not a delta. Three consequences, in order of how often they are violated:

1. **Re-read the object inside the reconcile.** The event carries a name, not current state; an object captured by a handler or predicate is a snapshot the informer store may already have moved past. If the CR is gone, return success — a delete is a valid end state.
2. **Compute the whole desired state each time**, from the CR plus what exists, not from "what changed since last time". Any diff you cache is wrong the moment the cache expires.
3. **Converge, do not replay.** If the CR says three replicas and the child has two, set three — regardless of who asked for two or why.

## Short-circuiting without losing convergence

- **Deletion/finalizer handling comes before any short-circuit.** `deletionTimestamp` and finalizers are never skipped; a "completed" flag that bypasses cleanup strands objects permanently.
- **`observedGeneration == generation` is freshness, not proof of health.** It says the controller saw the spec, not that children still match or external state is correct. A short-circuit must also verify the cheap cached facts it depends on (child UID/generation, conditions, expected inventory) and must not suppress watches or required external checks.
- **A persisted `reconcile-completed` marker is a cache with the same staleness rules as any cache.** Invalidate it on spec changes, child events, UID replacement, and a maximum verification age; never write it unless it can actually prevent work. Keeping a durable marker updated is itself a write and an event — the classic churn bug.
- **No-op passes write nothing.** No `lastReconciledAt`, heartbeat annotation, or condition timestamp that changes every pass; only transition timestamps. `GenerationChangedPredicate` filters own status events but not child drift, and setting `deletionTimestamp`, adding/removing a finalizer, or editing annotations does not bump generation; admit those metadata transitions explicitly or omit the predicate.
- **List children once and diff.** Per-child `Get`/`Update` loops multiply API calls by child count; one indexed list plus SSA patches for diffs is the bounded form. See [performance.md](performance.md#reconcile-churn-short-circuit-safely).

## Idempotency

The test is mechanical: run reconcile twice from a settled state and assert zero writes on the second run.

|Operation |Idempotent form |Not |
|---|---|---|
|Create a child |get, then create only on `NotFound`; or create and treat `AlreadyExists` as success; or name it deterministically and server-side apply |`Create` and hope |
|Update a child |patch the difference, or SSA with a stable field owner |`Update` with a freshly built object (drops fields other owners set) |
|Append to a list |keyed merge list, or compare before appending |append unconditionally |
|Delete |treat `NotFound` as success |error on `NotFound` |
|Add a finalizer |check membership, then patch |append to the slice |

Idempotency is also what makes the loop safe to retry: an error return re-enqueues, and the second attempt must not double-create.

## The read path

The full model (cache internals, staleness, read-your-writes, cache scope, indexes, `APIReader`) is in [performance.md](performance.md). Reconcile-level rules:

|Need |Read from |Cost |
|---|---|---|
|Branch on the CR's spec |cache |no API call, may be stale |
|Branch on a child the controller just wrote |do not assume read-after-write; make the loop idempotent, or direct read for a genuine linearizable decision |one API call if direct |
|List across the cluster |cache with an index |memory, no API call |
|Decision that must be linearizable (e.g. "does the lease exist") |direct read with conditional write |one API call per reconcile |
|Read before `mgr.Start()` |`APIReader` |one API call |

- **Reads are cached, writes go direct; feedback is asynchronous.** Never write from an event handler or predicate. Re-read the CR; event objects are snapshots.
- **Ownership and freshness:** `Get`/`List` deep-copy by default; predicates/handlers get shared informer pointers (deep-copy before mutation). Cached reads are stale by design; a live read does not make check-then-act atomic — use optimistic concurrency or SSA. A filtered cache hides out-of-scope objects; a resync is not a relist. `[CACHE]` `[STALE]`

## Requeue policy

|Return |Means |Use for |
|---|---|---|
|`Result{}`, `nil` / `Action::await_change()` |done; wait for the next event |the steady state — this is the normal path |
|`RequeueAfter: d` / `Action::requeue(d)` |re-check after `d` |deterministic polling of an external system, a certificate that expires; not a substitute for error backoff |
|`Requeue: true` |**deprecated** in controller-runtime; retry immediately, rate limited |do not use; use an error or `RequeueAfter` |
|error / `Err` |transient failure; exponential backoff |API 5xx, timeouts, conflicts, a dependency that will appear |
|`reconcile.TerminalError(err)` |logged/metered once, no requeue |unrecoverable internal error already reported via a condition, if you need it recorded without retry |
|`nil` + a condition set |permanent failure; stop retrying |a spec that cannot be satisfied, or a configuration error (`Forbidden`) — retrying will not change it |

Backoff is item-scoped and exponential by default (milliseconds doubling to a maximum), so a transient failure avoids a hot loop. In controller-runtime v0.25 the priority queue is on by default and its default limiter is item-only (no global bucket); compose an explicit token bucket if you need a fleet-wide cap (see [performance.md](performance.md#concurrency-and-rate-limiting)). `Result.Priority` is respected only by a priority queue. Use error returns for retries (they carry the backoff); use `RequeueAfter` only for a known next-check time. A `RequeueAfter` timer is deduplicated with real events in the work queue: if the object changes before the timer fires, reconcile runs immediately instead of waiting. Do not spend a status field on an "already scheduled" flag — the work queue already deduplicates keys, and a persisted flag can go stale when the queue restarts.

Requeue durations want jitter and a ceiling. A fixed `RequeueAfter: 10s` on a thousand objects synchronises a thousand wake-ups; a jittered value between two bounds spreads them, and a ceiling keeps a slow external system from being polled forever.

**Adaptive polling is optional, not the default.** Making periodic `RequeueAfter` longer when API latency or queue depth rises is a feedback loop; if you use it, require hysteresis, min/max bounds, per-object jitter, and reset on spec changes, and never let it delay error retries or time-critical convergence. APF and client-side rate limits are the first-line backpressure; event-driven watches are better than polling ([performance.md](performance.md#concurrency-and-rate-limiting)).

**Permanent failures are not errors.** Returning an error for a misconfigured spec burns the backoff, floods events and logs, and tells the user nothing. Set a `Ready=False` (or `Degraded=True`) condition with a stable `reason` and return success. `Forbidden`/`Unauthorized` from missing RBAC is configuration, not a transient retry: surface it as a condition plus one Warning event. If the condition can clear out-of-band (RBAC later granted), a long jittered `RequeueAfter` re-checks it; do not spin at error-backoff speed.

## Conflict retry

Status and finalizer writes are the contested paths: the user edits the spec, another controller writes status, and both are full-object writes against one `resourceVersion`. The losing write returns `Conflict`.

- **Patch instead of update where possible.** A merge patch or a server-side apply carries only the fields you own and conflicts rarely. A JSON patch against the exact field is even narrower.
- **When you must update, retry the read-modify-write.** `RetryOnConflict`-style loops (Go: `retry.RetryOnConflict`, re-`Get` inside the closure; Rust: retry `replace_status` after re-fetching) must re-read inside the loop. Retrying the same object with a stale `resourceVersion` fails identically forever.
- **Status has its own write path.** `Status().Update` / `Status().Patch` / `patch_status` only works when the CRD enables `subresources.status`. Without it, `/status` is not served and those calls fail; writing status through the main object bumps `generation`, so `GenerationChangedPredicate` fires on status changes.
- **One status write per reconcile.** Compute conditions in memory, compare with what is stored, and write once at the end. Two writes per reconcile double the conflict window and the event volume.

## Server-side apply and field ownership

SSA sends only the fields you declare, and the API server records which manager owns each one. That is what lets two controllers cooperate on one object instead of overwriting each other.

```go
// Generated applyconfiguration, or:
// cfg := client.ApplyConfigurationFromUnstructured(unstructuredObj)
apply := appsv1ac.Deployment(name, ns).WithSpec(desiredSpec)
if err := r.Apply(ctx, apply, client.FieldOwner("thing-operator")); err != nil {
	return ctrl.Result{}, fmt.Errorf("apply deployment %s/%s: %w", ns, name, err)
}
```

- **Declare the whole field set you own in one apply.** An apply that omits a field you set last time *removes* it; SSA is declarative for your manager, not incremental.
- **A stable `FieldOwner` is part of the API.** Renaming it makes every field look newly owned, and the next apply conflicts with the old manager's leftovers.
- **Do not `ForceOwnership` to resolve a conflict you have not read.** `kubectl get <obj> --show-managed-fields -o yaml` names the other manager; forcing takes the field and hides the design bug.
- **You need `Create` and `Patch` verbs**, not `Update`, for an SSA-only controller — the RBAC marker must include `patch`.
- **Typed apply needs apply-configuration types** (`applyconfiguration-gen`); unstructured apply (`client.ApplyConfigurationFromUnstructured` on an `unstructured.Unstructured` with the right GVK) works when you do not want the generated dependency. The old `Patch(..., client.Apply)` path is deprecated and marshals a typed Go struct, where zero values can be mistaken for fields to own.

## Avoiding status write storms

A status write fires a watch event for every replica and every consumer. The cost is not the write; it is the fan-out.

- Diff before writing. If conditions, observed fields and `observedGeneration` are unchanged, write nothing. Comparing the serialised status is cheap and catches "same content, new resourceVersion".
- Do not bump `observedGeneration` until the work for that generation is done, and do not write it separately from the conditions it belongs with.
- Do not put timestamps that change every reconcile into status (`lastReconcileTime` and friends). They make every reconcile a write and every write an event.
- Batch child updates: patch the ones that changed, leave the rest. There is no cross-object status batch API; do not buffer status writes for several CRs in one process (stale status, conflicts, shutdown loss). One changed-only status patch per CR is the batch.

## Rate limiting and concurrency

Two limits to think about, though controller-runtime v0.25 does not enable both by default:

- **Per item** — exponential backoff on failure. Tune the base so a fast-failing dependency does not produce a thousand attempts per minute. With `UsePriorityQueue` (default true), this is the default limiter.
- **Global** — a token bucket over all items, plus `MaxConcurrentReconciles` / `controller::Config::concurrency`. The classic `DefaultControllerRateLimiter` adds 10 QPS/100 burst when `UsePriorityQueue=false`; with the default priority queue, pass a composite/typed bucket limiter explicitly.

Concurrency raises throughput and API pressure together. Set it from the measured reconcile duration and the object count, not from a template: four workers that each list one namespace are cheap; thirty-two workers each doing a direct read are an outage. The work queue does **not** hand the same key to two workers at once, so concurrency is across different CRs — it cannot cause one CR to reconcile in parallel with itself. There is no universal ceiling (10 is a guess); measure queue latency and API errors.

## Leader election

Without leader election (or with independent leases), every replica reconciles the same objects; with one shared Lease, only the leader does. Status flaps and two writers race on the same children when leadership is not enforced.

- Elect with a `Lease` in `coordination.k8s.io/v1`: `holderIdentity` (the pod name), `leaseDurationSeconds`, `renewTime`. Defaults in controller-runtime are `LeaseDuration=15s`, `RenewDeadline=10s`, `RetryPeriod=2s`; keep `LeaseDuration > RenewDeadline > RetryPeriod`.
- Go: `LeaderElection: true` and a stable lowercase DNS `LeaderElectionID`; the manager gates the runnables that declare they need leadership (controllers do, webhooks and health endpoints do not — a standby replica must still answer `/readyz` and serve admission). Different replicas sharing one lease name is **normal HA**; leader election enforces one holder. On lease loss, stop work immediately (`OnStoppedLeading` exits in controller-runtime). `LeaderElectionReleaseOnCancel: true` speeds voluntary handoff only if the process exits promptly.
- Rust: kube-rs has no manager, so gate the `Controller` yourself — a Lease lock around the `run` future — or pin the deployment to one replica and say so.
- **Real split-brain causes**: two independent lease names/namespaces/lock types for the same work, a leader that keeps writing after losing its lease, clock skew/partition edge cases, or custom holder-identity collisions — not two replicas sharing one correct lease configuration.
- Leader election does not protect against a `kubectl delete pod` during cleanup. That is why step 3 of the workflow puts the finalizer in place before anything external exists.

## Making a reconcile unit-testable

Testability is a design property, not a test-framework choice.

- Take the client, the clock and the recorder as fields or parameters. A reconcile that reaches for a package-level client cannot be run against a fake.
- No sleeps, no goroutines spawned and forgotten, no reads of the wall clock for duration decisions. Return a requeue duration instead; the test asserts on it. Any goroutine spawned outside the reconcile call takes a context derived from the reconcile/manager, carries a deadline/cancel, and is waited on or cancelled during shutdown.
- The controller writes only `status` plus metadata it owns and documents (`finalizers`, controller labels/annotations); never write user-owned `spec`, labels, or annotations.
- Side effects that leave the cluster (HTTP, cloud SDK) go behind an interface so the test can assert the call and inject its failure.
- **Bound the reconcile with a context deadline.** controller-runtime v0.25 has `controller.Options.ReconciliationTimeout` (wraps each Reconcile context and increments the timeout metric; default 0 disables it); on older versions derive `context.WithTimeout(ctx, budget)` at the top. A hung external call pins a worker and starves the queue.
- Return errors instead of panicking. controller-runtime recovers a panic in its worker and re-queues the item, so the process usually survives — but the status update for that pass is lost, the log is a stack trace rather than a reason, and the retry is unbounded. Treat a panic as a bug, not a strategy.
- Keep the function shaped as read → decide → write → set status → return, so a table test can set up objects, call once, and compare.

The concrete test shapes are in the testing reference; the property to assert there is always the same: two calls, one set of writes.

## Checklist

- The object is re-read inside reconcile, and a missing object is a success.
- The reconcile does not assume read-after-write from the cache; a second pass from the eventual state still converges.
- A second reconcile from a settled state writes nothing.
- Long-running operations are started and observed across passes; no pass waits on readiness or a slow external call (a context deadline bounds the pass, it is not a substitute for async design).
- Requeue policy: `RequeueAfter` only for known next-check times; error returns for retries with backoff; permanent failures become conditions.
- Short-circuit is checked after deletion/finalizer handling and is based on cached evidence; no pass writes an unchanged status or timestamp.
- No shared cached object (predicate/handler/`UnsafeDisableDeepCopy`) is mutated in place.
- Predicates are attached per source where needed; a global `WithEventFilter(GenerationChangedPredicate{})` is not suppressing required child-status events.
- Leader election is actually enforced (one shared lease; leader exits on lease loss) and `ReconciliationTimeout`/context budget is set.
- The cache the controller reads is scoped at the manager for high-cardinality kinds, not by predicates; any `APIReader`/`DisableFor` path has a written reason.
- Every return path is `await_change`-equivalent, a requeue duration, or an error reserved for transient failures.
- Status is written at most once, and only when it differs.
- Conflict handling re-reads inside the retry loop.
- Concurrency and rate limits have a stated basis.
- Leader election is on, or the replica count is one and the reason is written down.


## Go implementation (kubebuilder and controller-runtime)



`controller-runtime` is the library; kubebuilder is the scaffold that wires it. Everything in this reference is the library's API surface, so it applies to any Go project that imports it, with or without the scaffold.

### Scaffold layout

```text
PROJECT                          scaffold metadata, read by `kubebuilder edit`
Makefile                         install / run / manifests / generate / test / deploy
cmd/main.go                      manager construction and wiring
api/v1alpha1/thing_types.go      types, deepcopy, markers
api/v1alpha1/zz_generated.*.go   generated — never edit
internal/controller/thing_controller.go
internal/controller/suite_test.go        envtest harness
config/crd/bases/                generated CRDs
config/rbac/role.yaml            generated from markers
config/manager/, config/default/, config/samples/
```

`go/v3` scaffolds use `api/` (or `apis/` in multi-group layouts), `controllers/`, and `main.go` at the root; `internal/controller/` is the v4 layout. The library API is identical; only the paths move.

`PROJECT` is not decoration — `kubebuilder create api` and `edit` rewrite it as they add resources. A hand-written `PROJECT` that disagrees with the tree makes the next scaffold command produce files in the wrong place.

```yaml
domain: example.com
layout:
- go.kubebuilder.io/v4
projectName: thing-operator
repo: example.com/thing-operator
resources:
- api:
    crdVersion: v1
    namespaced: true
  controller: true
  group: infra
  kind: Thing
  version: v1alpha1
version: "3"
```

### main.go

```go
var (
    scheme   = runtime.NewScheme()
    setupLog = ctrl.Log.WithName("setup")
)

func init() {
    utilruntime.Must(clientgoscheme.AddToScheme(scheme))
    utilruntime.Must(v1alpha1.AddToScheme(scheme))       // the CR's own types
}

func main() {
    var metricsAddr, probeAddr string
    var enableLeaderElection bool
    flag.StringVar(&metricsAddr, "metrics-bind-address", "0", "metrics endpoint")
    flag.StringVar(&probeAddr, "health-probe-bind-address", ":8081", "probe endpoint")
    flag.BoolVar(&enableLeaderElection, "leader-elect", false, "enable leader election")
    opts := zap.Options{Development: false}
    opts.BindFlags(flag.CommandLine)
    flag.Parse()

    ctrl.SetLogger(zap.New(zap.UseFlagOptions(&opts)))

    mgr, err := ctrl.NewManager(ctrl.GetConfigOrDie(), ctrl.Options{
        Scheme:                 scheme,
        Metrics:                metricsserver.Options{BindAddress: metricsAddr},
        HealthProbeBindAddress: probeAddr,
        LeaderElection:         enableLeaderElection,
        LeaderElectionID:       "thing-operator.example.com",
        Cache: cache.Options{
            DefaultTransform: cache.TransformStripManagedFields(),
            ByObject: map[client.Object]cache.ByObject{
                &corev1.Secret{}: {
                    Label: labels.SelectorFromSet(labels.Set{"app.kubernetes.io/managed-by": "thing-operator"}),
                },
            },
        },
    })
    if err != nil { setupLog.Error(err, "unable to start manager"); os.Exit(1) }

    if err := (&controller.ThingReconciler{
        Client:   mgr.GetClient(),
        Scheme:   mgr.GetScheme(),
        Recorder: mgr.GetEventRecorderFor("thing-controller"),
    }).SetupWithManager(mgr); err != nil { setupLog.Error(err, "controller"); os.Exit(1) }

    _ = mgr.AddHealthzCheck("healthz", healthz.Ping) // process liveness only
    _ = mgr.AddReadyzCheck("cache-synced", func(req *http.Request) error {
        ctx, cancel := context.WithTimeout(req.Context(), 5*time.Second)
        defer cancel()
        if !mgr.GetCache().WaitForCacheSync(ctx) {
            return fmt.Errorf("informer caches not synced")
        }
        return nil
    })
    if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil { os.Exit(1) }
}
```

Leader election gates only the runnables that opt in: controllers stop on a standby replica, webhooks and probe endpoints keep serving. A standby whose `/readyz` fails is removed from Service endpoints, not restarted (only liveness restarts); a standby without warmup has not started controller sources yet and must still be able to acquire leadership. controller-runtime does **not** add a cache-sync check automatically; the Kubebuilder scaffold's `readyz = healthz.Ping` reports Ready before caches sync. Wire a readiness check as above (and keep liveness process-only).

### Controller shape

```go
type ThingReconciler struct {
    client.Client
    Scheme   *runtime.Scheme
    Recorder record.EventRecorder
}

func (r *ThingReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
    log := logf.FromContext(ctx)

    var thing v1alpha1.Thing
    if err := r.Get(ctx, req.NamespacedName, &thing); err != nil {
        return ctrl.Result{}, client.IgnoreNotFound(err)   // a deleted CR is a success
    }
    // ... converge, then set status once
    return ctrl.Result{}, nil
}

func (r *ThingReconciler) SetupWithManager(mgr ctrl.Manager) error {
    return ctrl.NewControllerManagedBy(mgr).
        For(&v1alpha1.Thing{}).
        Owns(&appsv1.Deployment{}). // all child status updates must reach Reconcile
        WithOptions(controller.Options{MaxConcurrentReconciles: 4}).
        Complete(r)
}
```

`logf.FromContext(ctx)` carries the request's logger; a `logr.Logger` stored on the struct loses the reconcile identity that makes logs searchable.

If the controller genuinely only cares about spec changes, scope the filter to the CR source (`For(&v1alpha1.Thing{}, builder.WithPredicates(...))`) and make it finalizer/annotation-aware — never `WithEventFilter` across the whole builder. See [Predicates](#predicates).

### Client semantics

The full model is in [performance.md](performance.md) (cache scope, staleness, read-your-writes, metadata watches). Go API selection:

|Accessor |Reads |Writes |
|---|---|---|
|`mgr.GetClient()` |cache, except unstructured objects and types excluded by `Cache.Options` / `DisableFor` |direct to the API server |
|`mgr.GetAPIReader()` |direct, every call |n/a — reader only |
|`client.New(cfg, opts)` |direct unless a cache is configured |direct |

- `client.Options{Cache: &client.CacheOptions{DisableFor: []client.Object{&corev1.Secret{}}}}` makes client `Get`/`List` go direct for that type; it does not remove an informer required by `For`/`Owns`/`Watches` or an index.
- `metav1.PartialObjectMetadata` / `PartialObjectMetadataList` watches and caches only `ObjectMeta`.
- `UnsafeDisableDeepCopy` is safe only if nothing mutates the returned object; predicates and handlers always get shared pointers (`DeepCopy` before mutation).

### Writing

|Need |Call |
|---|---|
|Create if absent |`Get` → `Create` on `apierrors.IsNotFound`; or `CreateOrUpdate` |
|Own a field set, tolerate others |server-side apply: `r.Apply(ctx, applyConfig, client.FieldOwner("thing-operator"))` using generated `runtime.ApplyConfiguration` or `client.ApplyConfigurationFromUnstructured`; resolve conflicts via `--show-managed-fields` before using `ForceOwnership` |
|Change a few fields |`base := obj.DeepCopy()`, mutate, `Patch(ctx, obj, client.MergeFrom(base))` |
|Conditional on `resourceVersion` |`client.MergeFromWithOptions(base, client.MergeFromWithOptimisticLock{})` |
|Status |`r.Status().Update(ctx, &thing)` or `r.Status().Patch(...)` |
|Owner reference |`controllerutil.SetControllerReference(&thing, child, r.Scheme)` |

`controllerutil.CreateOrUpdate(ctx, r.Client, obj, mutateFn)` returns `OperationResult` (`OperationResultCreated`, `OperationResultUpdated`, `OperationResultNone` — value `"unchanged"`, plus status variants); compare against `OperationResultNone` to skip a status write. It does a cached `Get` then a full `Update`, so a stale read can produce `AlreadyExists`/conflict; prefer `CreateOrPatch` or SSA. `Owns` does **not** create the owner reference: call `SetControllerReference`, or events and GC never connect.

### Watches and indexers

```go
ctrl.NewControllerManagedBy(mgr).
    For(&v1alpha1.Thing{}).
    Owns(&appsv1.Deployment{}).
    Watches(&corev1.Secret{}, handler.EnqueueRequestsFromMapFunc(r.mapSecretToThings)).
    Complete(r)
```

- `For` is the primary type: one update event per change, mapped to that name.
- `Owns` enqueues the owner for each child event and requires the controller owner reference.
- `Watches` for shared objects, with a map function that returns every CR the object affects. A map function that returns all CRs turns one Secret edit into N reconciles — index the reverse lookup instead. The map function receives the shared cached object: do not mutate it, and keep it pure.
- `EnqueueRequestsFromMapFunc` returning an empty slice is a no-op, which is how you filter.
- Predicates and map functions see event snapshots, not the current store: the store may already be ahead of the event (or the object may be gone). `Reconcile` re-reads by name.

For reverse lookups, register the index at setup (`mgr.GetFieldIndexer().IndexField(ctx, &v1alpha1.Thing{}, ".spec.configRef", func(o client.Object) []string { return []string{o.(*v1alpha1.Thing).Spec.ConfigRef} })`) and query with `r.List(ctx, &list, client.MatchingFields{".spec.configRef": name})`. Index semantics, equality-only matching and the fake-client `WithIndex` requirement are in [performance.md](performance.md#indexes-make-lookup-cheap-before-it-is-a-list).

### Predicates

|Predicate |Passes updates when |
|---|---|
|`GenerationChangedPredicate` |`metadata.generation` changed (drops status/metadata-only updates; see caveats) |
|`ResourceVersionChangedPredicate` |`resourceVersion` changed (drops no-op resyncs) |
|`LabelChangedPredicate` / `AnnotationChangedPredicate` |labels/annotations changed (drops unchanged updates) |
|`predicate.And` / `predicate.Or` |composition |

Predicates filter events, they do not skip work: a reconcile triggered by something else still converges everything. Keep the filtered-away writes out of the reconcile in the first place — the predicate only stops the re-entry. **Predicates do not affect what the cache stores** ([performance.md](performance.md)).

Scope a predicate to the source it applies to, with `builder.WithPredicates` on `For`/`Owns`/`Watches`:

```go
ctrl.NewControllerManagedBy(mgr).
    For(&v1alpha1.Thing{}, builder.WithPredicates(r.thingPredicate())).
    Owns(&appsv1.Deployment{}). // receives all child updates
    Complete(r)
```

- **Do not slap `WithEventFilter(predicate.GenerationChangedPredicate{})` on the whole builder** when the controller `Owns` children whose status changes must trigger the parent: the filter applies to every watch, so Deployment status updates (generation unchanged) are dropped and the CR stops noticing readiness.
- **`GenerationChangedPredicate` is not mandatory, and it has a metadata trap.** Setting `metadata.deletionTimestamp`, adding/removing a finalizer, editing annotations, status recovery, and child status updates **do not bump `generation`** (CRD update strategy compares non-metadata content only). A bare predicate therefore suppresses the terminating update and can strand a finalizing object. Compose it with an explicit deletion transition (`old.DeletionTimestamp == nil && new.DeletionTimestamp != nil`) and finalizer transition, or omit the predicate.

```go
// finalizer-safe, source-scoped filter: spec change or deletion transition
pred := predicate.Funcs{
    UpdateFunc: func(e event.UpdateEvent) bool {
        return e.ObjectOld.GetGeneration() != e.ObjectNew.GetGeneration() ||
            !equality.Semantic.DeepEqual(e.ObjectOld.GetFinalizers(), e.ObjectNew.GetFinalizers()) ||
            (e.ObjectNew.GetDeletionTimestamp() != nil && e.ObjectOld.GetDeletionTimestamp() == nil)
    },
}
ctrl.NewControllerManagedBy(mgr).
    For(&v1alpha1.Thing{}, builder.WithPredicates(pred)).
    Owns(&appsv1.Deployment{}). // unfiltered
    Complete(r)
```

- If a predicate is used, compose the fields the controller reads: `predicate.Or(predicate.GenerationChangedPredicate{}, predicate.AnnotationChangedPredicate{})` when annotations carry behaviour.
- The generation predicate's value is contract-level: make the status write diff-guarded and free of timestamps first; the predicate is an optimization on top.

### Events

```go
r.Recorder.Eventf(&thing, corev1.EventTypeWarning, "InvalidSpec",
    "replicas must be greater than zero, got %d", thing.Spec.Replicas)
```

- Emit on **state transitions**, not every reconcile. Events are aggregated and rate-limited, and a warning repeated each loop buries the one that mattered.
- The message is user-facing and goes into `kubectl describe`. Put the value and the constraint in it.
- Never put secret material in an event; events are readable by anyone who can read the namespace.
- A warning event is not a substitute for a condition. The event is a moment; the condition is the state.

### Status and conditions

```go
before := thing.DeepCopy()
changed := meta.SetStatusCondition(&thing.Status.Conditions, metav1.Condition{
    Type:               "Ready",
    Status:             metav1.ConditionTrue,
    Reason:             "Reconciled",
    Message:            "Deployment is available",
    ObservedGeneration: thing.Generation,
})
// Also compare any other status fields you set; write only on a real diff.
if changed || !equality.Semantic.DeepEqual(before.Status, thing.Status) {
    if err := r.Status().Patch(ctx, &thing, client.MergeFrom(before)); err != nil {
        return ctrl.Result{}, err
    }
}
```

`meta.SetStatusCondition` returns whether anything changed and updates `lastTransitionTime` only on a status transition. One changed-only `Status().Patch` at the end of the reconcile; `Status().Update` with identical content still creates an API write and watch event. Use a `before` snapshot with `MergeFrom` for the whole status diff.

### Testing scaffold

`internal/controller/suite_test.go` runs envtest with `CRDDirectoryPaths` pointing at `config/crd/bases`; `make test` regenerates manifests first, so a marker or type error fails the suite rather than production. The details, and what envtest cannot prove, are in the testing reference.

### operator-sdk differences

An operator-sdk project is a kubebuilder project plus OLM packaging. The reconcile code is unchanged; read everything above, then adjust for:

|Area |operator-sdk |
|---|---|
|Init |`operator-sdk init --domain example.com --repo example.com/op --plugins go/v4`, then `operator-sdk create api --group infra --version v1alpha1 --kind Thing --resource --controller` |
|Layout |`go/v4` matches kubebuilder v4 (`api/`, `internal/controller/`); `go/v3` uses `api/` (or `apis/` multi-group), `controllers/`, root `main.go` |
|Extra directories |`bundle/` (OLM manifests), `config/manifests/`, `config/scorecard/`, `bundle.Dockerfile` |
|Makefile targets |`make bundle`, `make bundle-build`, plus the kubebuilder targets |
|Release |`operator-sdk generate bundle --version 0.1.0`, `operator-sdk run bundle`, `operator-sdk scorecard`, `docker build -f bundle.Dockerfile` |
|`PROJECT` |adds a `plugins` entry for the operator-framework manifest plugin |

Reviewing one, check the `bundle/manifests` copy of the CRD against `config/crd/bases` — a bundle generated before the last `make manifests` ships an old schema, and OLM installs from the bundle.

### Go pitfalls

- Markers edited but `make manifests` not run, or `controller-gen` version drift between Makefile and CI: RBAC/CRD changes exist only in the source tree or produce unexplained diffs.
- A child type missing from `scheme` panics at startup with "no kind is registered", usually after adding a `Watches` for a new type.


## Finalizers



A finalizer is a string in `metadata.finalizers` that defers deletion until someone removes it. It gives the controller a window in which the object still exists and can still be read — that window is the whole mechanism, and every rule here protects it.

### The ordering that makes it correct

Deletion is asynchronous and can start at any moment, so the finalizer must exist before anything the controller would need to clean up.

1. Read the CR.
2. **If `deletionTimestamp` is unset and the finalizer is missing, add it and return** (or continue, if the add succeeded — but return on failure). Do not create children in the same pass as the add unless the add succeeded and you have confirmed it.
3. If `deletionTimestamp` is unset: converge the children as usual.
4. If `deletionTimestamp` is set: request deletion of each external resource, check whether it is gone, and **only when all of them are gone** patch the finalizer out.
5. Return success. The API server removes the object once the list is empty.

Two failure modes make the ordering non-negotiable:

- **Create-then-add** loses orphans. If the process dies between creating a load balancer and adding the finalizer, the CR can be deleted with nothing pointing at the balancer.
- **Remove-then-delete** loses the record. If the finalizer is gone before the external resource is, the CR disappears and nothing will ever retry the deletion. The resource is still billed.

The add is a patch on the CR, not an `Update` of a stale copy: a full-object update on the add path rewrites spec fields the user just changed. See the reconcile reference for the conflict-retry shape.

### Re-entrant cleanup

Cleanup runs again after every failed attempt, on a new process, possibly after a partial success. Write it as a set of idempotent steps:

- **`NotFound` is success.** Deleting something already deleted is done.
- **Issued is not gone.** A `Delete` call returning success means the request was accepted. A cloud load balancer, a PVC, a namespace, or an object with its own finalizer may live for minutes afterwards. Re-read it and check for a terminal state; if the API has none, check a status field it exposes.
- **Second pass, same code path.** Do not add a separate "cleanup" branch reached only from an error. One path, run until it reports done, with the requeue doing the repeating.
- **Record progress in status only if a human needs it** — a `Terminating` condition with a reason. Progress bookkeeping inside the finalizer's own data is state you cannot trust after a restart.
- **Remove the finalizer with a targeted JSON Patch `Test`+`Remove` (or re-read and patch the list with `resourceVersion`), retrying only `409 Conflict` after re-reading.** On `404`/`422` re-read and treat an already-absent finalizer as success; surface `400`/`403` as a permanent condition, not a hot retry. Do not rely on a second removal returning `Conflict`: patch semantics differ; add is idempotent only after checking membership.

### External resources

|Situation |Mechanism |
|---|---|
|Namespaced child, same cluster |owner reference with `controller: true`; garbage collection deletes it, no finalizer needed |
|Cluster-scoped child, same cluster |allowed when the owner is cluster-scoped too; a namespaced CR cannot own a cluster-scoped child |
|Resource outside the cluster (cloud, DNS, database, webhook registration) |finalizer on the CR; nothing else will ever delete it |
|Resource in the cluster that itself has a deletion barrier (load balancer service, PVC) |both: owner reference for the cascade, and the CR's finalizer only if the controller must wait for a terminal state before finishing |
|A child the controller does not own but created (e.g. in another namespace) |record its identity in an inventory/reference and coordinate cleanup with its owner; owner references do not cross namespaces, and putting your finalizer on a foreign object can strand it |

**Do not put your finalizer on other people's objects.** Adding one to a Deployment means a broken controller strands the Deployment. Own the object or do not block its deletion.

**Owner references beat finalizers** whenever the child is in the same cluster and garbage collection can express the relationship. They cost nothing, survive controller downtime, and cannot be forgotten. The finalizer is for what the cluster cannot delete.

### Never block on a human

A finalizer that waits for an approval, an email, or "the operator to notice" parks the CR forever when the human never acts. Kubernetes has no timeout for finalizers, and a CR stuck in `Terminating` blocks namespace deletion.

Instead:

- Approval belongs in a separate CR (a policy, a signed template) whose absence is a normal reconcile result, not a deletion barrier.
- If the object must be retained for audit, annotate it and let a policy controller decide — do not make retention a finalizer.
- Any "cleanup with a deadline" is a design smell: the deadline cannot be enforced by the API server, so the promise is unenforceable.

The one legitimate wait is on a system that will answer on its own, within a bounded time, and whose answer the reconcile can observe. Poll it with `RequeueAfter`, not with a sleep, and cap the retries with a condition that says cleanup is failing.

### Uninstalling without stranding objects

If the controller is removed while CRs exist, the finalizers remain and every CR is undeletable. That is a documented consequence, not an accident, so:

- Ship the removal command in the operator's README: patch the finalizer out of each CR after confirming the external resources are gone by hand.
- Do not ship an operator version that drops support for a finalizer while CRs carrying it remain.
- In an upgrade path that renames the finalizer string, handle both strings during one release. An old finalizer that no version knows about is a permanent lock.
- In a backup/restore, finalizers travel with the restored object. Restoring a CR whose external resource is already gone must clean up idempotently, or the restore must deliberately strip the finalizer for an orphaned object. Never leave a restored CR blocking deletion on an unreachable dependency; see [fleet-dr.md](fleet-dr.md).

### Diagnosis

```console
kubectl get <cr> <name> -o jsonpath='{.metadata.deletionTimestamp}{"\n"}{.metadata.finalizers}{"\n"}'
kubectl get <cr> <name> -o jsonpath='{.status.conditions}'
```

A set `deletionTimestamp` with a non-empty list and no recent events means the controller is not running, cannot reach the external system, or returned early on an error path. Check the controller's own logs before touching the finalizer; removing it by hand is a deliberate decision to leak the external resource, not a fix.

### Checklist

- The finalizer is added before the first external resource is created.
- The add and the removal are both patches against the object's current resource version, with conflict retry.
- Cleanup treats `NotFound` as success and confirms a terminal state before removing the finalizer.
- Every child inside the cluster uses an owner reference instead of the finalizer.
- No finalizer waits on a human or on a deadline it cannot enforce.
- The uninstall path is documented, and a renamed finalizer string is handled for one release.

## Sources

| Tag | Source |
|---|---|
| `[CACHE]` | "How the controller-runtime Cache Actually Works" — https://kubernetes.io/blog/2026/07/29/controller-runtime-cache-explained/ |
| `[STALE]` | "Staleness Mitigation and Observability for Controllers" (v1.36) — https://kubernetes.io/blog/2026/04/28/kubernetes-v1-36-staleness-mitigation-for-controllers/ |
| `[CRTREL]` | controller-runtime releases (v0.25 ReadYourWritesConsistency, cache/client options) — https://github.com/kubernetes-sigs/controller-runtime/releases |
