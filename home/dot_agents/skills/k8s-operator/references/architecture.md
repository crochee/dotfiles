**Load this reference when:** structuring an operator repository, splitting one manager into several controllers, deciding whether something is a library or an operator, wiring webhooks and conversion, or designing multi-tenancy and sharding.

## What level of operator is this

The operator capability model is a useful scoping tool before any code: **basic install**, **seamless upgrades**, **full lifecycle** (backup, restore, scaling), **deep insights** (metrics, alerts, status), **autopilot** (auto-scaling, auto-healing, tuning). Each level is a contract with users, and each costs tests. Most internal operators should reach level 3 and stop; announce level 4–5 only if you will staff the on-call.

## Layout that survives growth

```text
repo/
├── api/
│   └── v1alpha1/            # types, defaults, CEL markers, conversion functions
├── cmd/
│   └── manager/main.go      # flags, scheme, manager, runnables
├── internal/
│   ├── controller/          # one file per controller; Reconcile + SetupWithManager
│   ├── webhook/             # validating, mutating, conversion handlers
│   └── platform/            # helpers: resources, labels, conditions, hashing
├── pkg/                     # only what external modules may import (rare)
├── config/                  # kustomize: crd, rbac, manager, webhook, samples
├── test/
│   ├── e2e/                 # kind-driven
│   └── chaos/               # operator-chaos experiments
└── hack/                    # kind config, scripts, boilerplate
```

- **`api/` is versioned and generated-from.** Types live in `api/<version>/`; conversion and DeepCopy code is generated next to them, never hand-edited.
- **`internal/` is the default home.** `pkg/` exists only for code another repository imports; an operator's controllers are not a library.
- **One file per controller** (`thing_controller.go`), with `Reconcile` and `SetupWithManager` adjacent; a 3 000-line controller file is a sign the CRD is doing too much.
- **`config/` is the install contract.** Anything a user applies must be reproducible from it; a manifest edited by hand in the cluster is drift you will not find later.

## One manager, many controllers

A manager owns the caches, clients, leader-election lease, webhook server, and health endpoints. Adding a controller is cheap and shares all of it; adding a second manager is a second cache and a second lease.

| Situation | Structure |
|---|---|
| Several CRDs managed together | one manager, one controller per CRD, shared cache |
| Independent products in one repo | separate binaries, separate managers, separate RBAC |
| A helper that only creates resources for others | a library (`pkg/`) with functions, not a controller |
| Cross-CRD orchestration | one controller watches the "owner" CRD and `Owns`/`Watches` the others; do not have two controllers write the same child |

**Share an object by field, never by lifecycle.** Two controllers may write disjoint fields of the same object through SSA with distinct field managers — that is what SSA is for. What breaks is two controllers setting the same fields, or both setting the controller owner reference: the API server records one owner, the other keeps re-applying, and the fight shows up as an update loop in the audit log. Decide per object: one lifecycle owner, any number of field-level collaborators.

## `main.go`: the wiring that matters

```go
mgr, err := ctrl.NewManager(cfg, ctrl.Options{
	Scheme:                 scheme,
	LeaderElection:         !cfg.DisableLeaderElection,
	LeaderElectionID:       "thing-operator.Example.com",
	HealthProbeBindAddress: ":8081",
	PprofBindAddress:       ":8082", // loopback/admin only; never exposed by ingress
	Cache: cache.Options{
		ByObject: map[client.Object]cache.ByObject{
			&corev1.Secret{}:   {Namespaces: nil}, // narrow this: see the memory section
			&appsv1.Deployment{}: {Transform: cache.TransformStripManagedFields()},
		},
	},
})
```

- **`PprofBindAddress`** is a separate server: never mount pprof on the webhook or metrics port that the ingress exposes.
- **Health probes:** liveness checks the process only — `/healthz` in controller-runtime, `/livez` in a
  service; either name is configuration, the rule is the same — and readiness (`/readyz`) waits for the
  caches to sync. A probe that calls the API server restarts every replica during an outage.
- **`LeaderElectionID` must be unique per operator** and stable across releases; two operators sharing a lease name elect each other and one silently stops reconciling.
- **`SetupWithManager` per controller**, each registering its own watches, indexes and predicates.

## Webhooks and conversion: the topology decisions

| Webhook | Needed when | Cost |
|---|---|---|
| Defaulting (mutating) | a value must be filled before storage and CRD `default:` cannot express it | a mutating webhook on every write |
| Validating | an invariant needs another object, an external check, or a message a CEL rule cannot produce | a webhook on every write, plus availability risk |
| Conversion | more than one served version with different shapes | reads of non-hub versions fail while it is down |

- **Prefer CRD-native mechanisms in this order:** schema → `default:` → CEL `x-kubernetes-validations` → `ValidatingAdmissionPolicy` → your own validating webhook. Each step down adds an availability dependency and a TLS certificate to rotate.
- **`failurePolicy`** is a deliberate choice: `Fail` protects the invariant and takes the API down with the webhook; `Ignore` keeps writes flowing and lets invalid objects in. Write the reason next to it.
- **`timeoutSeconds`** must be shorter than the API server's request timeout (default 10 s); a slow webhook blocks every write to its resources, including the controller's own status updates.
- **Narrow the invocation, not the code:** `objectSelector`/`namespaceSelector` and `matchConditions` (where the API server supports them) skip the webhook for objects it cannot possibly care about. Every skipped call is one less availability dependency on the write path.
- **Fast failover on a clean shutdown:** set `LeaderElectionReleaseOnCancel` so the outgoing leader releases its `Lease` instead of holding it until `leaseDurationSeconds` expires — otherwise a rolling update has a dead window of tens of seconds.
- **`sideEffects: None`, `admissionReviewVersions: ["v1"]`, `matchPolicy: Equivalent`** are the boring correct values; deviate only with a reason.
- **Certificate rotation** is the operational hazard: cert-manager issuing into the webhook's Secret plus a `caBundle` injected by a mutating webhook (or `cert-controller`), and the process must reload without a restart loop.

## Multi-tenancy

| Model | Isolation | Watch scope |
|---|---|---|
| Shared operator, namespaced CRs | RBAC + admission; the controller can read every tenant's CRs | cluster-wide cache |
| Namespace-per-tenant, one operator per tenant | strong (separate SA and RBAC) | `--watch-namespace` or cache `Namespaces` |
| Cluster-scoped CR owning namespaced children | the CR is a privilege boundary | owner refs must not cross namespaces (they cannot, by design) |

- **A CR is an escalation primitive:** if it can name a `ServiceAccount`, a `Secret`, or a `ClusterRoleBinding`, a tenant who can create that CR can borrow the operator's identity. Validate the referenced objects (namespace allowlist, name prefixes, labels) in a webhook, and never let a CR pick a privileged SA.
- **Watch only what you reconcile.** A cluster-wide cache of every Pod in a large cluster is gigabytes of memory for objects the operator never reads.
- **Cross-namespace references** need an explicit grant model (the `ReferenceGrant` pattern): the referenced namespace publishes which references it accepts.

## Sharding and scale-out

One manager has one work queue and one leader. Past a few thousand CRs, or when tenants must not share a failure domain:

- **Partition by a stable key** (CR namespace hash or a label) and run N deployments, each watching its slice with a cache `Label:` selector — cheaper than filtering in predicates, because the objects never enter the cache.
- **Leader election per shard**, with a distinct `LeaderElectionID`; never one lease for all shards, and never no lease with `replicas > 1`.
- **Re-sharding moves ownership** of a CR between controllers; the design must tolerate the new owner adopting resources the old owner created — the same requirement as an upgrade.

## Library, operator, or neither

| Need | Build |
|---|---|
| Fill in a missing platform capability for your own app | a library or a Helm chart, not an operator |
| Users declare intent that must converge and self-heal | operator |
| One-shot provisioning of cloud resources | a job/controller with a finalizer, but no reconcile loop per object |
| Configuration that users must hand-edit | not an operator — an operator that fights the user is a worse config file |

The test: if the desired state can be reached by a single apply and never drifts, an operator is the most expensive way to express it.

## Sources

| Tag | Source |
|---|---|
| `[K8SAPI]` | Kubernetes API extension docs — https://kubernetes.io/docs/concepts/extend-kubernetes/ |
| `[CRT]` | controller-runtime manager, cache and webhook docs — https://pkg.go.dev/sigs.k8s.io/controller-runtime |
| `[KUBEBUILDER]` | Kubebuilder book (layout, webhooks, multi-version) — https://book.kubebuilder.io/ |
| `[OLM]` | Operator capability levels and OLM — https://olm.operatorframework.io/ |
| `[RBAC]` | RBAC good practices — https://kubernetes.io/docs/concepts/security/rbac-good-practices/ |
