**Load this reference when:** choosing a test layer for an operator, scaffolding envtest or kind, writing reconcile table tests, building upgrade or RBAC verification, or proving that drift repair works. For the full cross-topic review matrix, see [review.md](review.md).

## Contents

- [The pyramid is inverted](#the-pyramid-is-inverted)
- [The decision table: risk to layer](#the-decision-table-risk-to-layer)
- [Unit tests and the fake client](#unit-tests-and-the-fake-client)
- [envtest: the default integration layer](#envtest-the-default-integration-layer)
- [Reconcile test shapes](#reconcile-test-shapes)
- [kind: the E2E floor](#kind-the-e2e-floor)
- [Chaos: proving drift repair](#chaos-proving-drift-repair)
- [Fuzzing: CRD parsing and webhooks](#fuzzing-crd-parsing-and-webhooks)
- [Scale and reconcile performance](#scale-and-reconcile-performance)
- [Upgrade testing](#upgrade-testing)
- [RBAC verification](#rbac-verification)
- [Finalizer storms](#finalizer-storms)
- [Mutation: the decision layer](#mutation-the-decision-layer)
- [CI tiers: what runs when](#ci-tiers-what-runs-when)
- [Command reference](#command-reference)

## The pyramid is inverted

A generic Go project puts most tests in fast unit tests. An operator cannot: its correctness depends on **API server semantics** — defaulting, pruning, CEL, immutability, `generation`, `resourceVersion` conflicts, admission, finalizer blocking — none of which a fake client implements. So the weight moves:

> **fake client for decisions, envtest for contracts, kind for reality, chaos for the core promise.**

The unit layer stays small on purpose. Every assertion that depends on what the API server does belongs one layer up, where the API server actually runs. A test on the wrong layer is worse than no test: it is green while the cluster rejects every write.

## The decision table: risk to layer

| Risk | Owning layer | Tool | Why this layer |
|---|---|---|---|
| Branching, name derivation, diff computation, error mapping | Unit | `testing` + fake client | Pure decisions; no API semantics involved |
| Idempotency (second pass writes zero) | Unit **and** envtest | write-counting interceptor; envtest `resourceVersion` diff | The unit version is fast; the envtest version catches "it only looked idempotent" |
| Defaults, pruning, CEL, immutability, required fields | envtest | real apiserver | The fake client does none of it |
| Status subresource, `generation` bumps | envtest | real apiserver | Same |
| Finalizer blocking, `deletionTimestamp` | envtest | real apiserver | The API server enforces it; GC does not run |
| Conversion between served versions | envtest | apiserver + webhook host | Round-trip must go through the real conversion path |
| Cache/index/watch wiring | envtest | manager against envtest | Index registration and mapping functions fail only when wired |
| Cache scope and read path | envtest (manager with `cache.Options`) | real manager + cache | Filtered objects return `NotFound`; `MatchingFields` needs the registered index; reads after `mgr.Start` are cached, before it fail with `ErrCacheNotStarted` |
| Owner-reference cascade deletion | kind | real GC | envtest has no garbage collector |
| Workload actually starts (image, probes, scheduling) | kind | real kubelet | Nothing below kind runs a pod |
| RBAC the ServiceAccount actually has | kind | `SubjectAccessReview` / `kubectl auth can-i` | envtest does not authorize by default |
| Upgrade from the previous release | kind | previous manifest + new image | Storage versions and rollout only exist in a real cluster |
| Drift repair after tampering | chaos | `operator-chaos` | Only this asks "does it converge back" |
| Webhook request parsing, CRD decoding | fuzz | `go test -fuzz` | Adversarial input, cheap to run |
| Scale behaviour (thousands of CRs) | perf | kind + a load generator | Queue latency and cache memory need a real cluster |
| Steady-state churn, restart/auth storm, cardinality | perf | idle soak with converged CRs; controller restart with N CRs; counting fake authenticator; metric scrape series count | Timestamp/write loops, startup stampede, login fan-out, and stale label series only appear over time and at scale ([performance.md](performance.md), [observability.md](observability.md)) |
| Sharding, rebalance, watch reconnect, leader failover | perf / chaos | shards + sharder (or server-side shard selector), forced watch drop/410, replica kill | Handoff cannot be proven by reconcile unit tests; API-server watcher CPU and per-shard cache must be measured together ([performance.md](performance.md)) |
| Node drain / leader handoff / upgrade skew | kind (pre-release) | `kubectl drain`, leader pod kill, minor upgrade | PDBs, graceful shutdown, lease release and mixed-version compatibility ([operations.md](operations.md)) |
| Restore into a clean cluster | pre-release DR drill / nightly | backup tool + clean kind or real cluster | Data and user path recovery, RTO/RPO, restore ordering and operator behaviour after restore ([fleet-dr.md](fleet-dr.md)) |
| Supply-chain admission policy | CI policy tests + kind | Kyverno CLI/`ImageValidatingPolicy`, policy-controller, cosign | Unsigned, wrong signer/issuer, wrong builder and below-SLSA-level images must be denied; the pinned release digest accepted; envtest/fake cannot verify signatures |
| Audit policy | pre-release / kind with audit log config | API server audit policy + sink | Secret reads/writes carry no `data`; human vs operator SA writes attributable; CRD/RBAC/webhook changes at `Request`; sink loss alerts ([compliance.md](compliance.md)) |
| Rust workflow | CI + kind | `cargo test`, `cargo clippy --all-targets -- -D warnings`, crdgen diff, kind | The Go checklist does not run in a Rust repository; verify the locked kube-rs/k8s-openapi versions |
| A branch no test would notice | mutation | `mutator` over the decision layer, fake-client tests per mutant | Coverage of the reconcile body says nothing about whether an assertion would fail |

## Unit tests and the fake client

The fake client implements `client.Client` in memory. Use it for "does the function decide correctly", never for "is the API valid".

```go
c := fake.NewClientBuilder().
	WithScheme(scheme).
	WithObjects(cr, existingChild).
	WithStatusSubresource(&v1alpha1.Thing{}). // status writes then go through /status
	WithIndex(&v1alpha1.Thing{}, ".spec.configRef", indexFn).
	Build()

r := &ThingReconciler{Client: c, Scheme: scheme, Recorder: record.NewFakeRecorder(64)}
```

- **`WithStatusSubresource` is mandatory** for any CRD that has one; without it the fake accepts status writes the cluster would drop.
- **Do not test RBAC against the fake or envtest.** They do not authorize; a get-only role that breaks the informer is only caught in kind or by `kubectl auth can-i`/`SubjectAccessReview` (see [RBAC verification](#rbac-verification)).
- **`WithIndex` mirrors the manager's field indexers**; a list without it fails with "no index with name" — at runtime, only in the test. A fake-client test cannot prove that the manager registered the same index or that `cache.Options` selectors are in effect — use envtest with the real manager for cache wiring.
- **The fake client has no cache staleness or informers.** Read-after-write looks immediate there; do not assert consistency properties against it. Test idempotency by calling `Reconcile` twice, and test stale-read tolerance by seeding the pre-write state on a second call.
- **`interceptor.Funcs`** injects `Conflict`, `Forbidden`, timeouts and write counting — the only practical way to test the retry loop and the "zero writes on the second pass" property.
- **What it does not do:** defaulting, pruning, CEL, conversion, `generation` bumps, admission webhooks, garbage collection, RBAC. Anything asserting those is a false test — move it to envtest.

## envtest: the default integration layer

`envtest` starts a real `kube-apiserver` and `etcd` (no kubelet, no controller-manager) and installs your CRDs from disk. Startup is roughly seconds, not minutes, and no Docker is needed — which is why it is the default layer, not an optional one.

```console
go install sigs.k8s.io/controller-runtime/tools/setup-envtest@latest
setup-envtest use 1.38.x -p path          # pin the current supported minor; prints the assets dir
export KUBEBUILDER_ASSETS="$(setup-envtest use 1.38.x -p path)"
go test ./... -count=1
```

```go
testEnv := &envtest.Environment{
	CRDDirectoryPaths:     []string{filepath.Join("..", "..", "config", "crd", "bases")},
	ErrorIfCRDPathMissing: true,
}
cfg, err := testEnv.Start()
```

- **`ErrorIfCRDPathMissing`** turns a broken manifest path into a failure instead of a silently empty API.
- **CRD install time is per suite, not per test**: start the environment once in `TestMain`, create a namespace per test, and clean up with `t.Cleanup`.
- **Webhooks need hosting.** `WebhookInstallOptions` writes certs and rewrites the CRD's `caBundle` and `conversion.webhook.clientConfig`; without it, reading a second served version fails immediately.
- **No RBAC evidence.** envtest does not apply your `config/rbac` manifests, and its client certificate authenticates as an admin, so permissions are bypassed rather than exercised. "It passed in envtest" says nothing about whether the ServiceAccount can do the job — that is a kind-cluster test (see [RBAC verification](#rbac-verification)).
- **Pick one test dialect per repository.** Standard `testing` with a small poll helper, or Ginkgo/Gomega (kubebuilder's default). Both drive envtest; the shapes below use standard `testing`, and `Eventually` is Gomega — with plain `testing`, write the same loop with a deadline and an interval.
- **No garbage collection.** Deleting the CR does not delete an owned child. A finalizer test must delete the child itself and assert the ordering; cascade deletion is a kind test.

What envtest proves that the fake cannot: the object you build is *accepted*, defaults are applied and persisted, CEL rejects what it should, a required field breaks old objects, a status write goes to the subresource, `generation` moves only on spec changes, and a finalizer blocks deletion.

## Reconcile test shapes

Shape the test around the contract, not the code:

| Property | Assertion |
|---|---|
| Converges | call once from empty, compare the full child set |
| Idempotent | call twice from settled state, assert zero writes on the second call (interceptor count) |
| Requeue policy | compare `ctrl.Result` exactly — a missing `RequeueAfter` is invisible in the object graph |
| Deletion path | set `deletionTimestamp` with the finalizer present; assert cleanup requested, finalizer removed only after done |
| Permanent failure | assert `Ready=False` with a stable `reason` and a `nil` error |
| Transient failure | assert the returned error is the wrapped dependency error, not a string |
| Condition text | assert `reason` and `status`, never prose |

```go
for _, tc := range []struct {
	name    string
	objects []client.Object
	req     ctrl.Request
	want    []client.Object
	wantRes ctrl.Result
	wantErr bool
}{ /* ... */ } { /* ... */ }
```

Use `Eventually` only where something asynchronous exists (envtest with a running manager, kind). In a unit test `Reconcile` is synchronous; an `Eventually` there hides an ordering bug behind a timeout. Poll with both a timeout and an interval — never `time.Sleep`.

## kind: the E2E floor

kind gives a real cluster: real garbage collector, real scheduler, real kubelet, real image pull.

```console
kind create cluster --name e2e --image kindest/node:v1.38.0
docker build -t example/thing-operator:dev .
kind load docker-image example/thing-operator:dev --name e2e
kubectl apply -f config/crd/bases/example.com_things.yaml
kubectl apply -k config/default
kubectl -n thing-system rollout status deploy/thing-controller --timeout=120s
kubectl apply -f config/samples/example_v1alpha1_thing.yaml
kubectl wait --for=condition=Ready thing/sample --timeout=120s
```

- **`kind load docker-image` matters.** A locally built image is not in the registry the cluster pulls from; a `latest` tag with `imagePullPolicy: Always` silently runs an old one.
- **Keep a cluster alive for the dev loop** (`make kind-setup` once, `make kind-test` repeatedly) instead of creating one per run; recreate nightly from scratch so a dirty cluster cannot mask a first-install bug.
- **Path-trigger the CI job.** A kind run costs minutes; trigger it on changes to `api/`, `internal/`/`controllers/`, `config/`, `Dockerfile`, `go.mod`, and the e2e tests themselves, and run the full suite nightly.
- **Assert through the API, not the logs**: the child Deployment exists with the right image, a pod reaches `Ready`, deleting the CR removes the child (GC), and the CR's conditions end in the expected state.

## Chaos: proving drift repair

Killing a pod proves the Deployment controller works, not your operator. The operator's core promise is *convergence after tampering*, and only fault injection aimed at the managed graph tests it.

`operator-chaos` (OpenDataHub) injects operator-specific faults across **four** modes — **CLI** (experiments against a live cluster), **SDK** (faults inside `client.Client` calls), **controller** (injected into the manager's client), **fuzz** (Go's native fuzz engine over fault combinations, no cluster) — with ~20 failure types, including: `[OCHAOS]`

| Failure type | What it tampers with | What it proves |
|---|---|---|
| `CRDMutation` | a field on a CR instance (drift), not the CRD schema | the controller reconciles the CR back or reports it |
| `ConfigDrift` | a key in a managed ConfigMap/Secret | configuration drift is detected and repaired |
| `FinalizerBlock` | adds a stuck finalizer | deletion handling and cleanup progress |
| `OwnerRefOrphan` | removes `ownerReferences` from a child | re-adoption or explicit orphan policy |
| `RBACRevoke` | removes permissions the controller relies on | the failure is surfaced, not silently retried forever |
| `WebhookDisrupt` / `WebhookLatency` | breaks or slows admission | degraded operation and recovery |
| `LeaderElectionDisrupt` | breaks the lease | failover without split-brain writes |
| `ResourceDeletion` / `SecretDeletion` | deletes a managed child or its credentials | rebuild path and condition reporting |
| `ClientFault` | errors, throttling, latency in API calls | backoff, rate limiting, partial-failure handling |
| `QuotaExhaustion` | creates a restrictive ResourceQuota | quota rejection yields a stable condition/event and bounded retry, not a hot loop |
| `PDBBlock` | creates a PDB with `maxUnavailable: 0` | drain/eviction blocking is surfaced and the operator does not create zero-disruption PDBs |
| `NamespaceDeletion` | deletes a namespace | deletion storm/finalizer cleanup completes without deadlock |

A chaos experiment asserts the *whole graph*, not one object: after the fault clears, every managed child is restored, the CR returns to its previous condition, no duplicate children exist, and the reconcile rate settles back to baseline. Run the fuzz mode in CI (no cluster) and the CLI experiments nightly or before a release.

**What it cannot tell you:** whether the desired state is the right one. Chaos proves repair, not design; the API review and the user-facing tests still decide that.

## Fuzzing: CRD parsing and webhooks

Two targets, both cheap and high-yield:

- **CR decoding and defaulting logic** — malformed JSON/YAML, unknown fields, deeply nested maps, huge lists, unicode edge cases.
- **Webhook request handling** — `AdmissionReview` payloads with missing `request`, bad `uid`, unexpected `kind`, oversized patches.

```go
func FuzzDecodeSpec(f *testing.F) {
	f.Add([]byte(`{"replicas":3}`))
	f.Fuzz(func(t *testing.T, data []byte) {
		var spec v1alpha1.ThingSpec
		if err := json.Unmarshal(data, &spec); err != nil {
			return // rejection is one valid outcome, tested separately
		}
		_ = spec.Validate() // must not panic
	})
}
```

Corpus files under `testdata/fuzz/FuzzX/` replay under a plain `go test`, so a crash found once becomes a permanent regression case. Keep `-fuzztime` short in CI and longer nightly.

## Scale and reconcile performance

Operator performance is API interactions and queue behaviour, not a micro-benchmark of one function. Measure:

- **Reconcile duration** per CR, and **API calls per reconcile** (interceptor counter) — both grow with the size of the desired graph.
- **Queue latency** (`workqueue_depth`, `workqueue_queue_duration_seconds`, `workqueue_adds_total` metrics) as CR count rises.
- **Cache memory** with and without a label-selector cache and a `Transform` that strips `managedFields`.
- **Convergence time** after a bulk change (all CRs updated at once): the retry/backoff policy decides whether this is smooth or a thundering herd.

A scale test of hundreds of CRs in kind is cheap and finds the quadratic loop; thousands need a dedicated cluster. Published reports of large-scale clusters show reconcile throughput degrading non-linearly once watch caches and queue depth dominate — treat any such number as a hypothesis to measure on your own operator, not a specification.

## Upgrade testing

The test people skip: **the new controller must adopt objects created by the old one.**

```console
# 1. install the previous release, create a CR, let it converge
kubectl apply -f dist/v1/crd.yaml
kubectl apply -f config/samples/thing.yaml
kubectl wait --for=condition=Ready thing/sample --timeout=120s
# 2. upgrade: CRD, then image
kubectl apply -f dist/v2/crd.yaml
kubectl set image deploy/thing-controller manager=example/thing-operator:next -n thing-system
kubectl rollout status deploy/thing-controller -n thing-system
# 3. prove survival
kubectl get crd things.example.com -o jsonpath='{.status.storedVersions}{"\n"}'
kubectl get thing sample -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
```

- **`storedVersions` is an obligation.** If it still lists the old version, objects remain persisted there; dropping the version from `spec.versions` strands them. Run a rewrite pass or `StorageVersionMigration` (GA in Kubernetes 1.37), then confirm.
- **Upgrade twice**: previous → new, and new → previous (the rollback must be possible, or written down as impossible and why).
- **Leader election is part of the upgrade**: two old replicas plus two new ones during rollout must not both write the same children.

## RBAC verification

envtest does not enforce authorization, so a green envtest says nothing about permissions. Verify in kind (or with `kubectl auth can-i` against the real cluster):

```console
kubectl auth can-i --list --as=system:serviceaccount:thing-system:thing-controller
kubectl create -f - <<'EOF'
apiVersion: authorization.k8s.io/v1
kind: SubjectAccessReview
spec:
  user: system:serviceaccount:thing-system:thing-controller
  resourceAttributes: {verb: delete, group: apps, resource: deployments, namespace: default}
EOF
```

Assert both directions: everything the controller needs is allowed **and** the things it should not do are denied. A controller that can delete `PersistentVolumes` because a marker was copied from a sample is the most common finding.

## Finalizer storms

Deleting a namespace or a whole app at once removes many CRs in parallel; the controller sees a burst of `deletionTimestamp` events, and cross-resource dependencies (a CR that waits for a child of another CR) can deadlock.

Test it in kind:

```console
kubectl delete ns demo --wait=false
kubectl get ns demo -o jsonpath='{.status.conditions}{"\n"}'   # must reach Terminating-cleared, not hang
kubectl get things -A --no-headers | wc -l                      # must reach 0
```

- **Ordered cleanup must not require a specific order.** If object A's finalizer waits for B's deletion while B waits for A's parent, both stay. Break the cycle with a declared dependency order or by making cleanup independent.
- **Bound each cleanup attempt, not the deletion as a whole.** A per-call timeout stops a stuck external system from pinning a worker and lets the pass report `Ready=False, reason=CleanupBlocked`; an overall deletion deadline is a promise the API server cannot enforce (see [reconcile.md](reconcile.md#never-block-on-a-human)).

## Mutation: the decision layer

The reconcile body's branches — name derivation, diff, requeue policy, error classification — are ordinary Go and mutate like any other. `mutator` (installed beside `crapper` and `dryer`) rewrites operators and literals in place and runs the suite once per mutant in a symlink overlay, leaving the working tree untouched:

```bash
mutator --scan internal/controller/    # sites per function, no test runs
mutator --changed                      # only files git reports as added or modified
mutator internal/controller/ --lines 88,89
mutator --changed --test-command "go test -count=1 ./internal/controller/"
```

- **The mutant command is the fake-client tier.** The default is `go test -count=1 ./<package of the mutated file>` at the nearest `go.mod`, so only that package's tests can kill its mutants; envtest per mutant is seconds to minutes per site and kind is out of the question. Keep envtest for API contracts, and use mutation to prove the unit tier has teeth.
- **Exit codes:** `2` the baseline suite failed and nothing was recorded, `3` at least one mutant survived, `0` every executed mutant died *or nothing ran*.
- **A kill is a failed test command, not an assertion:** a mutant that stops compiling, or that hangs past the timeout (10× the baseline, minimum 2 s), is recorded `killed`.
- **Uncovered sites never run** and stay out of the score; a run whose coverage command exercised nothing reports every site uncovered and still exits `0`.
- **What it mutates:** arithmetic, comparison, equality and logical operators (`*` → `/` one-way; `/` is never touched), `!` removal, `true`/`false`, `0`/`1`. It never deletes a statement, so a missing requeue branch survives it.
- **Survivors are the work:** write the fake-client test that fails on that mutant and re-run `--lines`, or record it as equivalent. `.metrics/mutate` keeps killed outcomes for unchanged functions, so a rerun costs only survivors plus rewritten functions.

## CI tiers: what runs when

| Tier | Runs | Budget | Rule |
|---|---|---|---|
| **Every PR** | `go vet`, `golangci-lint`, unit + fake client, **envtest**, CRD regeneration diff, `govulncheck`, short fuzz (30 s/target), cosign/SBOM/policy unit tests | < 10 min | No Docker, no real cluster |
| **Path-triggered / merge** | **kind E2E** (only when `api/`, controllers, `config/`, `Dockerfile`, `go.mod` change), `operator-chaos` fuzz mode (no cluster), conversion round-trip | < 30 min | Path filters in the workflow, not a wish |
| **Nightly / pre-release** | full kind E2E, `operator-chaos` CLI experiments on a real cluster, scale run, upgrade-from-previous, RBAC assertions, finalizer storm, node-drain/leader-kill drill, restore-into-clean-cluster drill | overnight | Every result is an artifact the release cites |

`-race` on the controller tests is worth the cost: reconcile goroutines share the cache, and the race detector is the only thing that sees a mutation escaping a `DeepCopy`.

## Command reference

| Command | Purpose |
|---|---|
| `make manifests generate` | regenerate CRDs and DeepCopy; a diff means the tree was stale |
| `KUBEBUILDER_ASSETS=... go test ./... -count=1` | envtest suite |
| `setup-envtest use -p path` | print the assets dir for the pinned Kubernetes version |
| `go test -run TestReconcile -v ./internal/controller/` | one suite, verbose |
| `go test -race ./internal/...` | cache and goroutine races |
| `go test -fuzz=FuzzDecodeSpec -fuzztime=30s ./api/...` | one fuzz target |
| `kind create cluster --config hack/kind.yaml` | reproducible local cluster |
| `kind load docker-image <img> --name e2e` | make a local image reachable |
| `kubectl wait --for=condition=Ready <cr> --timeout=120s` | the only acceptable "wait for it" |
| `kubectl get crd <plural>.<group> -o jsonpath='{.status.storedVersions}'` | storage-version migration check |
| `operator-chaos run chaos.yaml` | one drift experiment (add `--profile`, `--set`, `--timeout` as needed) |
| `kubectl auth can-i --list --as=system:serviceaccount:<ns>:<sa>` | actual permissions |
| `mutator --scan internal/controller/` | list mutation sites in the decision layer, no test runs |
| `mutator --changed --test-command "go test -count=1 ./internal/controller/"` | mutate the diff, fake-client tests per mutant |

## Sources

| Tag | Source |
|---|---|
| `[OCHAOS]` | operator-chaos documentation — https://opendatahub-io.github.io/operator-chaos/ |
