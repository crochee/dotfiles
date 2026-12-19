**Load this reference when:** defining status conditions, choosing events versus logs, adding metrics/traces or alerts, moving to native histograms or OpenTelemetry, setting a reconcile SLO, or triaging an operator that is stuck, flapping, or silently doing nothing. Audit logging and compliance evidence are in [compliance.md](compliance.md).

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
- The client-go event recorder aggregates repeats (same reason/message/object) into count and last timestamp — not the API server — and `Eventf` on every pass is still harmful: client-go coalesces identical events, but repeated updates cost watch traffic and etcd writes.
- **Never put secrets, tokens, or full API responses in an event or a condition message.**
- **Events are not an audit trail.** Kubernetes Events are aggregated, TTL-expired, and mutable by anyone with event write access; compliance evidence comes from kube-apiserver audit logs shipped off-cluster (see [compliance.md](compliance.md)). `[AUDIT]`

```go
r.Recorder.Eventf(cr, corev1.EventTypeWarning, "CleanupBlocked",
	"waiting for finalizer on %s/%s", child.Namespace, child.Name)
```

## Logs

controller-runtime uses `logr`. Bind the request from context and add structure, not prose:

```go
log := logf.FromContext(ctx) // carries controller/request identity from Reconcile
log.V(1).Info("computed children", "desired", len(desired), "owned", len(owned))
log.Error(err, "apply failed", "kind", "Deployment", "name", name)
```

- **Use `logf.FromContext(ctx)`** in reconcile; a logger stored on the struct or fetched from a global loses the request's logger fields (controller, object key, reconcile ID). `log := logf.FromContext(ctx)` is what makes one reconcile greppable end to end.
- **Structured JSON logs to stdout/stderr**; the node log agent adds pod/namespace/node metadata. Do not ship to files inside the container.
- **Info is for decisions/state transitions; V(1) is for detail; Error is for a human needing to look.** Do not log a line per child per pass — that is a denial-of-service on the log pipeline.
- **Do not log the CR spec wholesale** — it can be large, and it can contain credentials if the API is misdesigned. Redact known sensitive fields by allowlist; never log Secret `data`, tokens, kubeconfigs, or signed URLs.
- **Correlate logs with traces** when tracing is on: put `trace_id`/`span_id` in log fields (the OTel log bridge or a logr wrapper does this); otherwise a slow reconcile is only a timestamp search.

## Metrics

controller-runtime already exposes per-controller and workqueue metrics. Add only what they cannot answer.

| Built-in | Answers |
|---|---|
| `controller_runtime_reconcile_total{controller,result}` | rate of reconciles and how they ended |
| `controller_runtime_reconcile_errors_total{controller}` | error rate, including requeues after failure |
| `controller_runtime_reconcile_time_seconds{controller}` | reconcile duration distribution |
| `workqueue_depth`, `workqueue_queue_duration_seconds`, `workqueue_adds_total` | queue pressure — the leading indicator |
| `rest_client_requests_total{code,method,host}` | API server pressure from this controller (registered by default in controller-runtime v0.25+) |
| `leader_election_master_status` | whether this replica is the leader |
| `store_resource_version{group,version,resource}` | latest RV seen per informer — only if a client-go `InformerMetricsProvider` is registered; controller-runtime v0.25 does not wire one by default (expose your own gauge or register a provider) |
| `controller_runtime_client_consistency_wait_duration_seconds{operation,result}` | emitted when `Cache.EnableReadYourWritesConsistency` is `true` (`*bool`, default false; experimental in v0.25+, unsupported with multi-namespace cache) — latency added waiting for the cache to catch up |

Custom metrics worth adding: managed-resource counts by kind, drift repairs performed, webhook decisions by reason, and the age of the oldest not-ready CR.

- **Cardinality discipline:** never label with a CR name, namespace, UID, pod name, or an unbounded error string. Label by kind, controller, condition type, resource type, and error *class*. Tekton's controller hit **1.2 million+ active series from one metric** (unique `pod` label retained forever by a `LastValue` view); Prometheus scrapes timed out and **all** Tekton metrics were lost, not just that metric. Treat each label as a multiplicative budget; a single unbounded value kills the whole endpoint. `[CARD]`
- **Bound the label set in code, not only in Prometheus.** A `LastValue`/gauge with unique IDs retains every series forever, including after the object is deleted; gauges are safe only with bounded label values. Keep a metric registry review/test listing every label key and its value domain, set a per-job series budget (`scrape_samples_scraped`), and use Prometheus `metric_relabel_configs`/recording-rule limits only as a backstop — the operator should never depend on the scraper to drop its labels.
- **Per-CR detail belongs in logs/traces, not metric labels.** One span per reconcile (sampled) or a log line at V(1) is the correct place for namespace/name/UID/error text.
- **Counters reset on restart**; dashboards and alerts use `rate()`, never the raw counter.
- **Histograms over averages**: the p99 of reconcile time is the number users feel.
- **REST latency/size/retry metrics are opt-in in controller-runtime v0.25+**: enable `rest_client_request_duration_seconds` (plus size, DNS, rate-limiter and retry metrics) with `metrics.RegisterRESTClientMetrics(...)` or `RegisterRESTClientMetricsWithOptions(metrics.RESTClientMetricsOptions{DurationBuckets: ...}, ...)` before diagnosing API throttling; `rest_client_requests_total` is already exposed by default. `stale_sync_skips_total` is a kube-controller-manager metric, not emitted by controller-runtime controllers. `[STALE]` `[CRTREL]`
- **Prefer native histograms over adding bucket guesses.** Kubernetes v1.37 enables Prometheus native histograms by default for control-plane component metrics (beta, KEP-5808): dynamic exponential buckets (default `BucketFactor: 1.1`, `MaxBucketNumber: 160`), dual exposition of classic buckets, up to ~90% fewer histogram time series, and ~5% worst-case quantile error without static bucket interpolation. `[NHIST]` `[OBS]`
- **For the operator:** emit histogram metrics with native histogram support where your Prometheus client library/version supports it; keep classic exposition during migration (`scrape_native_histograms: true` **and** `always_scrape_classic_histograms: true` in Prometheus 3.x scrape config), migrate dashboards/alerts to `histogram_quantile(0.99, rate(metric[5m]))` (no `_bucket`/`sum by (le)`), test, then disable classic scraping. Do not turn on native histograms in one shot without checking existing `_bucket` alerts. `[NHIST]`

```yaml
scrape_configs:
  - job_name: kubernetes-apiservers
    scrape_native_histograms: true
    always_scrape_classic_histograms: true # keep during migration; false after dashboards move
```

- **Exemplars** (trace IDs attached to histogram observations) are the bridge from a latency spike to a trace; enable only when your Prometheus/backend supports them and do not embed secrets. `[OTEL]`

## Exposing the metrics

Metrics that nobody scrapes are a debug endpoint, not observability.

- **Bind on a known address** (`--metrics-bind-address` defaults to `"0"` — disabled — in the current Kubebuilder scaffold; enable `:8443` secure or a chosen port explicitly) and expose it through a `Service` plus a `ServiceMonitor` when Prometheus Operator is present; otherwise a scrape annotation on the pod.
- **Protect the endpoint** when the network is not already trusted: controller-runtime's `filters.WithAuthenticationAndAuthorization` on a secure metrics server is the current scaffold's answer, a `kube-rbac-proxy` sidecar is the older one, and mTLS is the fallback. The default metrics expose controller names and `rest_client_requests_total{host}` — not secrets, but enough to map your platform.
- **`--metrics-bind-address=0`** disables the endpoint; prefer that to exposing it accidentally on the pod network.
- **Ship the `ServiceMonitor` with the operator** (in `config/` or the Helm chart), not in a separate runbook step; an operator that installs without dashboards is an operator nobody watches.

## Tracing

Kubernetes system components export spans over OTLP (gRPC exporter); system-component tracing has been beta since 1.27. controller-runtime does **not** trace your reconcile for free: instrument it explicitly with the OpenTelemetry Go SDK and propagate `context.Context` everywhere. `[TRACES]` `[OTEL]`

- **One span per reconcile, child spans for slow operations.** Span name should be low-cardinality (e.g. `reconcile Thing`), with attributes such as `k8s.namespace.name`, `k8s.<kind>.name`, `controller`, `generation`, and error status. Object name/namespace in **span attributes** is acceptable with sampling; object name as a **metric label** is not (cardinality).
- **Propagate context** to API calls and external systems (`otelhttp`/client interceptors); a reconcile trace that stops at your function boundary is half a trace. Start the span at reconcile entry and add attributes as you learn the object; never create a span per child for 1,000 children without sampling/aggregation.
- **Sample at the collector, not blindly in-process.** Head sampling keeps overhead bounded; tail sampling in the OpenTelemetry Collector keeps all slow/error traces and a small fraction of normal ones. Redact/limit attributes in the collector or before export (no Secret data, tokens, full CR specs, request bodies).
- **Correlate logs with traces** via trace/span IDs in structured logs; do not log at every failed OTel export (that becomes a feedback loop). OTLP export must be async and bounded — a down collector cannot block reconcile or fill memory.
- **Do not ship traces as audit evidence.** Traces are sampled and mutable pipeline data; audit records are mandatory, append-only, and shipped from kube-apiserver ([compliance.md](compliance.md)).

## SLOs and alerts for a controller

What "healthy" means for an operator, in measurable terms:

| SLI | Target shape | Alert |
|---|---|---|
| Reconcile success ratio | SLO target (e.g. 99.9% over 30d) | **multi-window, multi-burn-rate** alerts on the error budget, not a fixed 5% threshold |
| Convergence time (create → `Ready`) | p99 under your documented bound | p99 > bound for 15 min, or SLO burn on the convergence objective |
| Queue latency | p99 under a few seconds at steady state | depth or latency growing for 15 min |
| API dependency | API request error/latency (client-go metrics or apiserver metrics) | rising 429/5xx or latency; queue growth plus API latency growth means backpressure, not more workers |
| Watch staleness | `store_resource_version` advancing (only if a provider/custom gauge exists); 410/relist rate bounded | no advance for N minutes, or repeated relist storms |
| No progress | a CR with `Ready=False` and unchanged `observedGeneration` for longer than the documented bound | one alert, rate-limited, with the CR list |
| Reconcile churn | steady-state `controller_runtime_reconcile_total` rate per CR and watch-event rate; write/event rate on child kinds | rising with no spec changes; find the timestamp/heartbeat writer or status-write loop, not more workers ([performance.md](performance.md#reconcile-churn-short-circuit-safely)) |
| Webhook | p99 admission latency, error rate, fail-open count | latency > `timeoutSeconds`/2, or 5xx; alert on `apiserver_admission_webhook_fail_open_total` |
| Leader election | churn count | more than N changes per hour (flapping) |
| Certificate | webhook serving cert expiry | 14 days before expiry |
| Backups / DR | last successful backup age, bytes moved, last restore drill | failed, stale, zero-byte, or drill older than policy ([fleet-dr.md](fleet-dr.md)) |
| Policy / supply chain | admission denials by policy/reason; signature verification failures; audit pipeline lag | spike in denials/failures, or no audit events arriving |

- **Error budgets beat fractional thresholds.** For an SLO of `S`, the error budget is `1-S`; alert on fast burn (e.g. 14.4× budget over 1h/5m for 99.9%) and slow burn (e.g. 6× over 6h/30m, 1× over 3d/6h). The exact factors come from the SRE workbook; the point is the alert must predict exhaustion before the month does. `[SRE]`
- **Every alert names a symptom, a threshold, a runbook, and the first command.** "Reconcile errors are high" is not actionable; "reconcile errors > 5% for 10 min: run `kubectl get things -A -o json | jq …`, see runbook#reconcile-errors" is.

## Support bundles and runbooks

Alerts carry a runbook link and a first command; triage steps below are the skeleton of that runbook. Ship a redacting support-bundle command (version/image digest, manifests, CRs in scope, owned resources, events, logs including previous, leader lease, quotas, metrics snapshot) so a stuck object can be handed off without ad-hoc kubectl output. Never include Secret data, tokens, kubeconfigs, or credentials; keep redaction rules tested. The collection design and Day-2 readiness gates are in [operations.md](operations.md).

## Triage playbook

When a CR is stuck, walk these in order; each step rules out a class rather than guessing.

1. **Is the controller running and leading?** `kubectl -n <ns> get lease <id> -o yaml` (`holderIdentity`, `renewTime`), pod logs for "became leader", `leader_election_master_status`.
2. **Is the object even being reconciled?** `workqueue_adds_total` and `reconcile_total` for that controller; a CR with no reconcile is a watch/index/predicate problem, not a reconcile bug.
3. **What does status say?** `kubectl get thing x -o jsonpath='{.status.conditions}'`; check `observedGeneration` against `metadata.generation` — a stale value means work for this generation never finished.
4. **What do events say?** `kubectl describe thing x`; repeated `Warning` with the same reason shows the controller is emitting on every pass (client-go only coalesces identical events into count).
5. **Is anything rejecting writes?** admission webhook errors appear in the controller's log as `Forbidden`/`denied`; a `failurePolicy: Fail` webhook that is down blocks the controller too.
6. **Is the cache stale?** A read right after a write returning the old object is expected; a read minutes later is a broken watch, visible as `watch` requests stuck, `rest_client_requests_total` spikes, or `store_resource_version` lagging the API server. A filtered cache also makes out-of-scope objects look `NotFound` by design.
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
| `[CRTREL]` | controller-runtime releases — https://github.com/kubernetes-sigs/controller-runtime/releases |
| `[STALE]` | "Staleness Mitigation and Observability for Controllers" — https://kubernetes.io/blog/2026/04/28/kubernetes-v1-36-staleness-mitigation-for-controllers/ |
| `[SRE]` | Google SRE Workbook: alerting on SLOs — https://sre.google/workbook/alerting-on-slos/ |
| `[OBS]` | Kubernetes Observability (metrics, logs, traces) — https://kubernetes.io/docs/concepts/cluster-administration/observability/ |
| `[NHIST]` | Kubernetes v1.37: Native Histograms Graduates to Beta — https://kubernetes.io/blog/2026/09/11/kubernetes-v1-37-native-histograms-beta/ |
| `[TRACES]` | Traces for Kubernetes system components — https://kubernetes.io/docs/concepts/cluster-administration/system-traces |
| `[OTEL]` | OpenTelemetry documentation (SDK, collector, semantic conventions) — https://opentelemetry.io/docs/ |
| `[AUDIT]` | Kubernetes Auditing — https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/ |
| `[CARD]` | Tekton issue #9393: unbounded cardinality, 1.2M series, Prometheus scrape timeouts — https://github.com/tektoncd/pipeline/issues/9393 |
