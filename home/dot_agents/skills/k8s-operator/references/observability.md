**Load this reference when:** defining status conditions, choosing events versus logs, adding metrics or alerts, setting a reconcile SLO, or triaging an operator that is stuck, flapping, or silently doing nothing.

## Conditions are the API

`status.conditions` is what users and `kubectl wait` read; it is part of the contract, not a debug aid. `metav1.Condition` is the shape, and its fields have semantics the ecosystem depends on. `[K8SAPI]`

```go
meta.SetStatusCondition(&cr.Status.Conditions, metav1.Condition{
	Type:               "Ready",
	Status:             metav1.ConditionFalse,
	Reason:             "DependencyMissing",
	Message:            "database secret demo/db is missing",
	ObservedGeneration: cr.Generation,
})
```

| Field | Rule |
|---|---|
| `Type` | a small, stable set (`Ready`, `Progressing`, `Degraded`, `Synced`); never one type per cause |
| `Status` | `True`/`False`/`Unknown`; `Unknown` means "cannot tell yet", not "probably fine" |
| `Reason` | CamelCase, stable, machine-matchable; **tests assert this, never the message** |
| `Message` | human sentence with the object names needed to act; must not contain secrets |
| `ObservedGeneration` | set to `metadata.generation` **only after** the work for that generation is done — this is how a user knows status is current |
| `LastTransitionTime` | only changes when `Status` changes; do not touch it on every reconcile |

- **One writer per condition type.** If another controller owns a condition, read it and leave it alone; two writers of `Ready` produce flapping that looks like a bug in the workload.
- **`Ready=False` is a terminal answer for a bad spec.** Do not return an error for something retrying cannot fix; set the condition and return success, or the object enters an endless backoff.
- **Do not put timestamps that change every pass into status.** They turn every reconcile into a write and every write into an event.
- **Mirror state, do not narrate it.** `Ready` should be `False` with `reason=DatabaseNotReady` while that is true, with or without a message.

## Events versus logs

Events are for **users** (`kubectl describe`), logs are for **operators**, metrics are for **dashboards and alerts**. Using one for another is how a cluster drowns in `Normal` events.

- Emit on a **transition**: `Ready` went false→true, a child was created after being missing, cleanup was requested. Not on every pass.
- `Warning` for something a user must act on; `Normal` for lifecycle milestones only.
- The API server aggregates repeats (same reason/message/object) into count and last timestamp — that aggregation is why `Eventf` on every pass is still harmful: it looks quiet in `describe` but costs watch traffic and etcd writes.
- **Never put secrets, tokens, or full API responses in an event or a condition message.**

```go
r.Recorder.Eventf(cr, corev1.EventTypeWarning, "CleanupBlocked",
	"waiting for finalizer on %s/%s", child.Namespace, child.Name)
```

## Logs

controller-runtime uses `logr`. Bind the object once and add structure, not prose:

```go
log := r.Log.WithValues("thing", req.NamespacedName, "generation", cr.Generation)
log.Info("reconcile started")
log.V(1).Info("computed children", "desired", len(desired), "owned", len(owned))
log.Error(err, "apply failed", "kind", "Deployment", "name", name)
```

- **Info is for start/finish and decisions; V(1) is for detail; Error is for a human needing to look.** A log line per child per pass is a denial-of-service on the log pipeline.
- **Do not log the CR spec wholesale** — it can be large, and it can contain credentials if the API is misdesigned.
- **Log the object identity on every line** (`log.WithValues`), or the line is unusable in a multi-CR cluster.

## Metrics

controller-runtime already exposes per-controller and workqueue metrics. Add only what they cannot answer.

| Built-in | Answers |
|---|---|
| `controller_runtime_reconcile_total{controller,result}` | rate of reconciles and how they ended |
| `controller_runtime_reconcile_errors_total{controller}` | error rate, including requeues after failure |
| `controller_runtime_reconcile_time_seconds{controller}` | reconcile duration distribution |
| `workqueue_depth`, `workqueue_latency_seconds`, `workqueue_adds_total` | queue pressure — the leading indicator |
| `rest_client_requests_total{code,method,host}` | API server pressure from this controller |
| `leader_election_master_status` | whether this replica is the leader |

Custom metrics worth adding: managed-resource counts by kind, drift repairs performed, webhook decisions by reason, and the age of the oldest not-ready CR.

- **Cardinality discipline:** never label with a CR name, namespace, UID, or an unbounded error string. Label by kind, controller, condition type, and error *class*.
- **Counters reset on restart**; dashboards and alerts use `rate()`, never the raw counter.
- **Histograms over averages**: the p99 of reconcile time is the number users feel.

## Exposing the metrics

Metrics that nobody scrapes are a debug endpoint, not observability.

- **Bind on a known address** (`--metrics-bind-address`, default `:8080` in the scaffold) and expose it through a `Service` plus a `ServiceMonitor` when Prometheus Operator is present; otherwise a scrape annotation on the pod.
- **Protect the endpoint** when the network is not already trusted: controller-runtime's `filters.WithAuthenticationAndAuthorization` on a secure metrics server is the current scaffold's answer, a `kube-rbac-proxy` sidecar is the older one, and mTLS is the fallback. The default metrics expose controller names and `rest_client_requests_total{host}` — not secrets, but enough to map your platform.
- **`--metrics-bind-address=0`** disables the endpoint; prefer that to exposing it accidentally on the pod network.
- **Ship the `ServiceMonitor` with the operator** (in `config/` or the Helm chart), not in a separate runbook step; an operator that installs without dashboards is an operator nobody watches.

## SLOs and alerts for a controller

What "healthy" means for an operator, in measurable terms:

| SLI | Target shape | Alert |
|---|---|---|
| Reconcile success ratio | > 99% over 1h | burn-rate alert on errors |
| Convergence time (create → `Ready`) | p99 under your documented bound | p99 > bound for 15 min |
| Queue latency | p99 under a few seconds at steady state | depth or latency growing for 15 min |
| No progress | a CR with `Ready=False` and unchanged `observedGeneration` for longer than the documented bound | one alert, rate-limited, with the CR list |
| Webhook | p99 admission latency, error rate | latency > `timeoutSeconds`/2, or 5xx |
| Leader election | churn count | more than N changes per hour (flapping) |
| Certificate | webhook serving cert expiry | 14 days before expiry |

**Alerts carry a runbook link and the first command.** "Reconcile errors are high" is not actionable; "reconcile errors > 5% for 10 min: run `kubectl get things -A -o json | jq …`, see runbook#reconcile-errors" is.

## Triage playbook

When a CR is stuck, walk these in order; each step rules out a class rather than guessing.

1. **Is the controller running and leading?** `kubectl -n <ns> get lease <id> -o yaml` (`holderIdentity`, `renewTime`), pod logs for "became leader", `leader_election_master_status`.
2. **Is the object even being reconciled?** `workqueue_adds_total` and `reconcile_total` for that controller; a CR with no reconcile is a watch/index/predicate problem, not a reconcile bug.
3. **What does status say?** `kubectl get thing x -o jsonpath='{.status.conditions}'`; check `observedGeneration` against `metadata.generation` — a stale value means work for this generation never finished.
4. **What do events say?** `kubectl describe thing x`; repeated `Warning` with the same reason is the API server's own aggregation of your loop.
5. **Is anything rejecting writes?** admission webhook errors appear in the controller's log as `Forbidden`/`denied`; a `failurePolicy: Fail` webhook that is down blocks the controller too.
6. **Is the cache stale?** A read right after a write returning the old object is expected; a read minutes later is a broken watch, visible as `watch` requests stuck or `rest_client_requests_total` spikes.
7. **Is it a conflict loop?** Audit or the API server's `409`s in `rest_client_requests_total{code="409"}`; then read the SSA field ownership (`kubectl get --show-managed-fields -o yaml`).
8. **Is it slow rather than stuck?** `controller_runtime_reconcile_time_seconds` p99 plus a CPU profile from `PprofBindAddress`.

## Profiling

The manager can serve pprof on its own address (`PprofBindAddress`). Keep it on an admin interface or loopback, never behind the public ingress; the profiles expose goroutine stacks, heap contents, and function names.

```console
go tool pprof -top http://127.0.0.1:8082/debug/pprof/profile?seconds=30
go tool pprof -inuse_space http://127.0.0.1:8082/debug/pprof/heap
curl -s http://127.0.0.1:8082/debug/pprof/goroutine?debug=2 | head
```

Reconcile CPU is dominated by two things: JSON serialization of large objects and list operations over the cache. A profile showing `runtime.mapaccess` or `encoding/json` at the top is a cache/label design problem, not a Go micro-optimization.

## Sources

| Tag | Source |
|---|---|
| `[K8SAPI]` | API conventions: conditions, observedGeneration — https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md |
| `[CRT]` | controller-runtime metrics and logging — https://pkg.go.dev/sigs.k8s.io/controller-runtime/pkg/metrics |
| `[SRE]` | Google SRE Workbook: alerting on SLOs — https://sre.google/workbook/alerting-on-slos/ |
