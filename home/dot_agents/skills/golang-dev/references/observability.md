**Load this reference when:** adding logging, traces or metrics, defining an SLO or an alert, exposing pprof, deciding what `/livez` and `/readyz` mean, or proving that an alert fires before it matters.

## Logs: structured, one handler, no globals

`slog` (1.21+) is the standard. Inject `*slog.Logger`; a package never reaches for `slog.Default()`. `[EFF]` `[UBER]`

```go
// Recorder writes audit events under an injected logger.
type Recorder struct{ log *slog.Logger }

func (r *Recorder) Record(ctx context.Context, action string) {
	r.log.InfoContext(ctx, "audit event",
		slog.String("action", action),
		slog.String("tenant_id", tenantFrom(ctx)),
	)
}
```

- **Attributes, not formatted messages.** `slog.String("user_id", id)` is filterable; `fmt.Sprintf("user %s", id)` is a blob.
- **`LogAttrs` on a hot path:** `log.LogAttrs(ctx, slog.LevelInfo, "msg", slog.String("k", v))` skips the `...any` boxing that `Info` performs — the same line, one allocation fewer per call.
- **JSON handler in production, text handler for a human.** Pick once in `main`; a library never chooses a handler.
- **Level from a `slog.LevelVar`**, so it changes at runtime without a restart; default `Info`, `Debug` only for a bounded investigation.
- **Every log line that matters carries the request id and trace id** (see below), or it cannot be joined to anything.
- **Log at the boundary that owns the decision.** Logging the same error at four levels produces four alerts for one incident.

What must never reach a log line: tokens, passwords, full authorization headers, cookies, card data, raw bodies of auth endpoints, and PII that is not required for the incident. Redaction is a test, not a convention — assert that `Debug()` and the log output of a secret wrapper contain the placeholder.

```go
type APIKey string

func (k APIKey) String() string   { return "APIKey(redacted)" }
func (k APIKey) LogValue() slog.Value { return slog.StringValue("redacted") }
func (k APIKey) GoString() string { return "APIKey(redacted)" }
```

`LogValue` is the `slog.LogValuer` hook: without it, `slog.Any("key", k)` prints the value.

## Traces: one span per boundary, propagation or nothing

- **A server span per inbound request**, created from `r.Context()`, with `http.route` (the template, not the URL), `http.method`, `http.status_code`.
- **A client span per outbound call**, with `peer.service` and the operation; the span is what makes a slow handler attributable to the DB or the downstream.
- **Propagation is the contract:** extract the incoming `traceparent`, inject the outgoing one. A missing injection turns one trace into three unrelated ones.
- **Goroutines do not inherit the parent's span.** Pass the context; if a goroutine must outlive the request, start a span from `context.WithoutCancel(ctx)` so it is explicitly detached.
- **Instrument the boundaries, not every function.** A span per helper multiplies cost and buries the signal; the tracer's sampler drops what it does not need.

## Metrics: RED plus saturation

| Signal | Metric | Notes |
|---|---|---|
| Rate | `http_requests_total{route,method,status}` | `route` is the template, never the raw path |
| Errors | same series, `status=~"5.."` | A separate `errors_total{kind}` for classified failures |
| Duration | `http_request_duration_seconds` histogram | Buckets around the SLO (e.g. 50 ms, 100 ms, 250 ms, 1 s) |
| Saturation | pool in-use/max, goroutines, queue depth, GC pause | The leading indicator; latency is the lagging one |
| Business | `orders_created_total`, `payments_failed_total` | What the dashboard's first row should be |

- **Cardinality is an outage.** Never label with user id, request id, raw URL, email, or an unbounded error message. Route templates and error classes only.
- **Histograms, not averages.** An average hides the p99 that users experience.
- **Counter reset is normal**; alerts use `rate()` over a window, and dashboards show the rate, not the counter.

## SLOs, alerts and the acceptance test

An SLO is a measured promise: `99.9%` of requests under `300 ms` over 30 days, with an error budget of ~43 minutes.

- **Define the SLI before the alert:** which requests count, which are excluded (health checks, 4xx caused by clients), and where it is measured (the edge, not the handler).
- **Alert on burn rate, multi-window:** a fast window (1h at 14.4× budget burn) pages; a slow window (6h at 6×) files a ticket. Single-threshold alerts either page on noise or miss a slow bleed. `[SRE]`
- **Every page carries a runbook link**, the dashboard, and the first diagnostic command. An alert without an action is a notification.
- **`/livez` means the process is alive** — no dependency checks; a liveness probe that checks Postgres restarts a healthy pod during a database incident. **`/readyz` means it can take traffic** — a cheap check of its own state plus, at most, one bounded dependency ping.

**The acceptance test most teams skip.** Before the first production deploy, inject each failure in staging and assert the whole chain responds:

| Inject | Assert |
|---|---|
| Force an error path (`failpoint` build tag or a `FAULT_` env var) | The error metric increments once, the log line carries the trace id, the trace shows the failing span |
| Add 2 s latency to a dependency (a proxy or a `RoundTripper` in staging) | p99 crosses the threshold, the timeout path fires, no goroutine pile-up |
| Kill a dependency | `/readyz` flips, the alert reaches `firing` in the expected window, the runbook's command reproduces the state |
| Trigger a panic in a handler | The recovery middleware logs the stack, answers 500, counts it, and the process keeps serving |

Automate it where the API allows: query the alerting API in CI and assert the alert is `firing`; fetch the trace from the collector and assert the span tree.

**Synthetic probes** are the only signal that survives a broken load balancer, DNS, or TLS chain: an external check performs a real authenticated read (and a scratch write) against the public endpoint on a schedule.

## pprof in production

The profiles expose goroutine stacks, heap addresses, and function names; they are for operators, not for the public.

- **Never mount `net/http/pprof` on the service mux.** Use a second `http.Server` on `127.0.0.1:6060` (or a separate admin port) that is not exposed by the ingress.
- **Gate the endpoint** behind an auth check or a build tag when it must be reachable from the cluster.
- **Profiles to reach for:** `profile` (CPU), `heap?gc=1` (in-use), `allocs` (lifetime), `block` and `mutex` (contention, need `runtime.SetBlockProfileRate`), `goroutine?debug=2` (stacks), and Go 1.27's `goroutineleak`.
- **Continuous profiling** (Pyroscope/Parca, or a vendor agent) attributes a live regression to a function without reproducing it; sample at ~100 Hz and keep labels bounded.

## Shutdown and flush

OTel batch exporters buffer spans and metrics in memory. On `SIGTERM`, after the server drains, call the tracer and meter providers' `Shutdown(ctx)`, or the last window — the one covering the incident — is lost. Bound the flush with the same deadline as the drain so shutdown cannot hang.

## Sources

| Tag | Source |
|---|---|
| `[DOC]` | Standard library docs (`log/slog`, `net/http/pprof`) — https://pkg.go.dev/ |
| `[EFF]` | Effective Go — https://go.dev/doc/effective_go |
| `[PROF]` | Go Diagnostics — https://go.dev/doc/diagnostics |
| `[SRE]` | Google SRE Workbook: alerting on SLOs — https://sre.google/workbook/alerting-on-slos/ |
| `[UBER]` | Uber Go Style Guide (logging section) — https://github.com/uber-go/guide/blob/master/style.md |
