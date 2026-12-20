**Load this reference when:** the repository is Rust with kube-rs — the `CustomResource` derive, `Controller`, `Action`, `Api`/`ApiExt`, status patches, the finalizer helper, conditions, stores, or leader election.

# Rust: kube-rs

kube-rs is a library, not a manager: there is no scaffold, no `main.go` to edit, and no leader election built in. You compose the runtime yourself, which means the invariants from the reconcile reference are your responsibility rather than a framework default.

## Crates

|Crate |Role |
|---|---|
|`kube` (features `runtime`, `derive`, `client`) |client, watcher, `Controller`, `Api`, finalizer helper |
|`k8s-openapi` (one `v1_3x` feature) |generated types; the feature must match the cluster's minor or newer |
|`schemars` |`JsonSchema` derive that produces the CRD's structural schema |
|`serde`, `tokio`, `thiserror`, `tracing` |the rest |

Two version constraints bite: exactly one `k8s-openapi` feature may be enabled, and `kube`'s minor decides the runtime API shape (`Controller::new` takes `watcher::Config` in kube 5.x; pre-0.90 used `ListParams`). Read `Cargo.lock`, not the docs site.

**Version baseline (Dec 2026):** kube-rs 5.3.x with `k8s-openapi` 0.29 (`v1_37` feature); kube 5.0 moved to tower-http 0.7, serde-saphyr 2, syn 3, base64 0.23, pem 4 and added `Api::dynamic`/`Api::constrain` helpers. A Kubernetes 1.38 `k8s-openapi` feature will arrive in a later release — check before pinning. The watcher's `InitialListStrategy::StreamingList` exists but is not yet the default in 5.x.

## The custom resource

```rust
#[derive(CustomResource, KubeSchema, Serialize, Deserialize, Clone, Debug)]
#[kube(
    group = "example.com",
    version = "v1alpha1",
    kind = "Thing",
    plural = "things",
    shortname = "th",
    namespaced,
    status = "ThingStatus",
    validation = "self.spec.min <= self.spec.max",
    printcolumn = r#"{"name":"Ready","type":"boolean","jsonPath":".status.conditions[?(@.type=='Ready')].status"}"#
)]
#[serde(rename_all = "camelCase")]
pub struct ThingSpec {
    pub replicas: i32,
    pub min: i32,
    pub max: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image: Option<String>,
}
```

- `Option<T>` plus `#[serde(default)]` is what makes a field optional in the generated schema. A bare `String` is required, and a required field added to a served version breaks every stored object.
- **CEL comes from `KubeSchema` + validation rules, not `validation = "cel"`.** Derive `KubeSchema` (not only `schemars::JsonSchema`) and use `#[kube(validation = "self.spec.min <= self.spec.max")]` (root-scoped; `or Rule::new(...).message(...)`) and `#[x_kube(validation = "...")]` on the type or field where `self` is that current schema node (`self.min <= self.max` on the spec); these become `x-kubernetes-validations`. Client-side evaluation is opt-in with `#[kube(cel)]` and the `kube/cel` feature. Anything the derive cannot express goes into the CRD YAML or admission policy; verify the exact attribute form against the locked kube version.
- `#[kube(schema = "disabled")]` omits the structural schema — a non-structural CRD the API server will reject unless you replace it. Do not use it to silence a `JsonSchema` derive failure; fix the type.
- `#[kube(scale = r#"{"specReplicasPath":".spec.replicas","statusReplicasPath":".status.replicas"}"#)]` adds the `/scale` subresource.
- The CRD itself comes from `Thing::crd()` (`kube::CustomResourceExt`); a small `crdgen` binary that serialises it to YAML is the usual way to keep `config/crd/bases` in step with the code.
- Types nested in the spec still need `JsonSchema`/`KubeSchema`; `HashMap<String, String>` is fine, `serde_json::Value` is not structural.

Status is a separate struct, stored under `status`, never mixed into the spec.

## Controller and Action

```rust
use kube::runtime::{
    controller::{Action, Config, Controller},
    watcher,
};

async fn reconcile(thing: Arc<Thing>, ctx: Arc<Context>) -> Result<Action, Error> {
    // converge...
    Ok(Action::requeue(Duration::from_secs(300)))
}

fn error_policy(thing: Arc<Thing>, err: &Error, ctx: Arc<Context>) -> Action {
    if err.is_permanent() {
        // set Ready=False with a stable reason first
        return Action::await_change();
    }
    Action::requeue(ctx.next_backoff(thing.uid())) // bounded per-object exponential delay
}

Controller::new(api_things, watcher::Config::default())
    .owns(api_deployments, watcher::Config::default())
    .watches(api_secrets, watcher::Config::default(), |secret| {
        // return ObjectRef<Thing>s this Secret affects
    })
    .with_config(Config::default().concurrency(4))
    .run(reconcile, error_policy, Context::new(client.clone()))
    .for_each(|res| async move { /* log the outcome */ })
    .await;
```

`Controller::new` watches the primary type; `.owns()` adds a watch on children whose `ownerReferences` point at the CR (and, unlike controller-runtime, does **not** create the reference — you copy `thing.controller_owner_ref(&())` from `ResourceExt` into the child's `owner_references`); `.watches()` maps an unrelated object back to CRs.

**Scope the watch, not just a filter.** kube-rs has no manager-level cache: each `watcher`'s config determines the list/watch stream, and the `Controller` store retains primary-kind objects in full. `.owns()` wraps a metadata-only watch and forwards owner triggers without retaining child objects in the Controller store; explicit `reflector` stores retain whatever they watch in full. Use `watcher::Config::default().labels("app.kubernetes.io/managed-by=thing-operator")` (and `.fields(...)` / a namespace-scoped `Api`) for high-cardinality kinds — selectors reduce stream volume and RBAC exposure even for metadata watches. `Api::get` is a direct API call — do not put it in a hot loop, and do not assume read-after-write through a reflector store. `[KUBERS]`

The snippet needs `futures::StreamExt` (or `TryStreamExt`) in scope for `.for_each`, and the error policy is a plain `fn` returning `Action` — not a future, because the controller must decide the delay synchronously.

| Action | Meaning |
|---|---|
|`await_change()` |finished; wake on the next event — the normal steady state |
| `requeue(d)` |wake again in `d`; there is no `requeue_after` alias in current kube-rs |
| `await_change()` after a spec error |set a permanent condition and stop retrying; there is no `delete()` `Action` |

The error policy is where requeue-on-failure lives. kube-rs applies **no** exponential backoff of its own in the default setup, so a fixed `requeue(30s)` on every error is a permanent 30-second retry storm for a permanently failing object. Either keep a per-object failure counter in the `Context` and double the delay, or distinguish permanent errors and return `await_change()` with a `Ready=False` condition set. `Config::default()` leaves `concurrency` at 0, meaning **unbounded concurrency**; always set `.with_config(Config::default().concurrency(N))` (or a deliberate bound) in production.

## Context and Api

`Context` is a plain struct wrapped in `Arc`, passed to every reconcile. Put the client, the recorder and configuration in it; do not reach for globals, which is what makes the reconcile testable.

`Api<T>` is the typed handle: `Api::all(client)`, `Api::namespaced(client, ns)`, `Api::default_namespaced(client)`. Reads go through the client's internal cache only if you built one; by default `Api::get` is a direct call, so a `Store` (below) is how you avoid API traffic in a loop.

Writes:

```rust
use kube::api::{Patch, PatchParams, PostParams};

// status subresource, last-writer-wins on the fields you send
api.patch_status("name", &PatchParams::default(), &Patch::Merge(&json!({"status": status}))).await?;

// status subresource, optimistic concurrency: 409 Conflict when resourceVersion moved
// replace_status takes the full object (with current metadata/resourceVersion)
if let Err(e) = api.replace_status("name", &PostParams::default(), &full_object).await {
    /* re-fetch and retry */
}
```

A normal `api.patch("name", ..., Merge({"status": ...}))` is ignored by the status subresource when `subresources.status` is enabled; always use `patch_status`/`replace_status`. `patch_status` with `PatchParams::apply("field-manager")` (server-side apply) avoids the conflict loop when you own the whole status object; `replace_status` gives real optimistic concurrency and must be retried **after re-fetching the object** — retrying the same `resourceVersion` fails identically.

## Finalizer helper

```rust
use kube::runtime::finalizer::{finalizer, Event};

let api: Api<Thing> = Api::namespaced(ctx.client.clone(), thing.namespace().as_deref().unwrap_or("default"));
finalizer(&api, "example.com/thing-cleanup", thing, |event| async {
    match event {
        Event::Apply(thing) => apply(thing, &ctx).await,
        Event::Cleanup(thing) => cleanup(thing, &ctx).await,
    }
})
.await
```

The helper implements the ordering the finalizer reference describes: it patches the finalizer in before calling `Apply`, and removes it only after `Cleanup` returns `Ok`. That is why `Apply` must be safe when the finalizer was just added, and why `Cleanup` must return `Err` whenever work remains — an early `Ok` on the cleanup path removes the finalizer and leaks the resource. `Cleanup` runs only when `deletionTimestamp` is set; `Apply` never runs on a terminating object.

## Conditions

kube-rs has **no built-in status-condition helper type** (`kube::runtime::conditions` is only the re-exported `wait::conditions` wait predicates, and `kube::core::conditions` does not exist). Store `Vec<k8s_openapi::apimachinery::pkg::apis::meta::v1::Condition>` under `status.conditions`, and maintain `last_transition_time` yourself (or use a maintained third-party helper) so it changes only when `status` changes.

- Store `Vec<Condition>` under `status.conditions`, not a bespoke enum.
- Only update `last_transition_time` when `status` changes; a timestamp rewritten on every pass creates churn.
- Set `observed_generation` from `thing.metadata.generation` after the work for that generation is done.
- Compute `Ready` as the conjunction and write it last.
- `k8s_openapi`'s `Condition` serialises correctly but has no transition-time maintenance; implement the transition helper once and test it.

## Store and watcher

```rust
use kube::runtime::{reflector, watcher};

let (store, writer) = reflector::store::<Thing>();
let stream = reflector(writer, watcher(api.clone(), watcher::Config::default()));
tokio::spawn(async move { while stream.next().await.is_some() {} });

if let Some(thing) = store.get(&ObjectRef::new("sample").within("default")) { /* Arc<Thing> */ }
```

The reflector store is the equivalent of an informer cache: `state()` for everything, `get(&ObjectRef)` for one object. It is stale exactly like the Go cache — a read immediately after a write can return the previous object — and it hands out `Arc<T>`, so mutating through it is a shared-state bug. The `Controller` keeps its own store for the primary kind; `.owns()` uses a metadata watch for children and only forwards owner triggers, so children are not retained in the Controller store (their watches still list/watch all matching objects and need RBAC). A second `store` is only for other consumers (an aggregated API, a scheduler, an HTTP server exposing the CRs). The snippet needs `futures::StreamExt` for `.next()` and the locked version's `ObjectRef` path.

## Leader election

kube-rs provides none, so pick one deliberately:

- **One replica**, with `replicas: 1` in the Deployment and a note in the deliverable. Honest, and correct for small clusters.
- **Lease-based lock**: a `coordination.k8s.io/v1` `Lease` with `holder_identity` (pod name), `lease_duration_seconds`, `renew_time`. Acquire or renew, run the `Controller` future only while holding it, and drop the future when a renewal fails so the standby stops writing. The `kube-leader-election` crate implements the loop; keep `LeaseDuration > RenewDeadline > RetryPeriod` (Go defaults 15s/10s/2s), renew well inside the deadline, use one lease name per operator, and ensure each replica has a distinct holder identity.

Note what dropping the future does and does not do: it stops new events, and an in-flight reconcile is cancelled at its next `.await`, which may be mid-write. A lease has a drain window for that reason — stop accepting, let the in-flight reconcile finish, then release.

## Testing

There is no fake client and no envtest binding, so the split is different from Go:

- **Pure functions** for desired state, naming, and condition computation: `#[test]`, no cluster.
- **`#[tokio::test]` with a mock `Api`** where the type permits, or a thin trait around the operations the reconcile needs (create/patch/delete child) that a test implementation records.
- **A kind cluster** for everything real: `kubectl apply` the generated CRD, `cargo run --bin controller`, apply a sample, `kubectl wait --for=condition=Ready`. Mark these `#[ignore]` and gate them on an env var.
- Assertions on the cluster use `kube::runtime::wait::await_condition` with a predicate (e.g. `|obj: Option<&Thing>| obj.is_some_and(|t| t.status_ready())`) inside `tokio::time::timeout`; there is no built-in `is_cr_ready` helper.

`cargo clippy --all-targets -- -D warnings` before a review: most kube-rs mistakes (holding a `TempDir` guard across an await, unbounded channels, `unwrap` on API errors) are lints rather than runtime surprises.

## Pitfalls

- `k8s-openapi` feature older than the cluster minor: unknown fields are silently ignored, not rejected; a later full-object write can erase them. Match the cluster minor (or newer) and prefer patch/SSA when preserving unknown fields matters.
- CEL written by hand in the YAML while the derive regenerates the CRD: `crdgen` overwrites it. Express it with `x_kube` or keep the CRD out of generation.
- `owns()` without `owner_ref`: no child events, no cascade.
- Error policy returning `requeue` unconditionally: a hot loop for a permanently invalid spec.
- `replace_status` retried without re-fetching: a guaranteed second conflict.
- Cloning the client per reconcile is cheap (it is an `Arc` inside); cloning the `Api` per call is also fine — recreating the `Client` per reconcile is not.
- Mutating an `Arc<Thing>` obtained from a store.
- Watching a high-cardinality kind with default `watcher::Config` (all namespaces, no selector) — the store holds every object; scope the watcher or read directly.
- Assuming read-after-write through the store: a store read after a write can return the previous object, exactly like the Go cache.
- `generation` predicate dropping metadata-only updates: setting `deletionTimestamp`, adding/removing a finalizer, annotation edits, and status recovery do not bump `generation`; allow those transitions explicitly (including the deletion transition) or omit the predicate.

## Sources

| Tag | Source |
|---|---|
| `[KUBERS]` | kube-rs documentation — https://docs.rs/kube/latest/kube/ |
