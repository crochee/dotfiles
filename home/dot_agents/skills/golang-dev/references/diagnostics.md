# Go Diagnostics: Performance and Observability

**Load this reference when:** profiling or optimizing a hot path (pprof, traces, allocations, GC, contention, benchmarks/PGO), adding logs/traces/metrics, defining an SLO or alert, exposing pprof safely, or proving alerts and shutdown behave.

## Measure first, and measure the right thing

| Question | Tool |
|---|---|
| Where is CPU going? | `go test -cpuprofile` or `net/http/pprof/profile?seconds=30`, then `go tool pprof -top` |
| What is allocating? | heap profile with `-sample_index=alloc_space` (bytes allocated over time — GC churn) vs `-inuse_space` (retained); `-list=Func` names the hot line |
| Why is a goroutine blocked? | `-debug=2` goroutine profile; `block` and `mutex` profiles (`runtime.SetBlockProfileRate(1)`, `runtime.SetMutexProfileFraction(1)`, or `-blockprofile`/`-mutexprofile`) |
| Why is latency spiky? | `go tool trace` — scheduler, GC, syscalls, and per-goroutine timeline |
| Did it regress? | `benchstat old.txt new.txt` over `-count=10` |

A single benchmark run is not a measurement: it is a sample with a thermal and scheduling story attached. Ten runs and `benchstat`'s p-value are the minimum for a claim. On a busy host wall time can swing 2–3× between runs of the same binary; interleave baselines and read instruction/cycle counters instead (`perf stat -e cycles,instructions` on Linux, `/usr/bin/time -l` on macOS). Counters stay stable and expose cache-line and inlining effects that wall time hides.

**GC CPU high, heap size normal** means garbage production, not retention: open the heap profile with `-sample_index=alloc_space` and `-list=Func`. **Heap high, GC normal** is retention: `-inuse_space`. Allocation profiling samples roughly one allocation per 512 KiB, so a live capture is cheap.

## The garbage collector and two knobs

Go's GC is concurrent and low-pause; the cost you control is **how often it runs** and **how much it lets the heap grow**.

- **`GOGC`** (default 100) sets the heap target at 2× the live heap after the last collection. Raising it trades memory for fewer cycles; lowering it does the opposite.
- **`GOMEMLIMIT`** (soft limit, 1.19+) is the right knob for a container: set it below the cgroup limit (a 1 GiB container gets `GOMEMLIMIT=900MiB`). It only bounds Go-runtime-managed memory and leaves 5–10% headroom for cgo/mmap; it does not prevent OOM when the live heap exceeds the limit (it trades OOM for GC slowdown). Avoid `GOGC=off` with a memory limit on shared hosts.
- **Green Tea GC** (default in 1.26) improves marking and scanning of small objects, with a reported 10–40% reduction in GC overhead for allocation-heavy programs; it changes the constant, not the advice.
- **Watch `runtime/metrics`** — `/gc/heap/allocs:bytes`, `/sched/pauses/total/gc:seconds` (the old `/gc/pauses:seconds` is deprecated), `/sched/goroutines:goroutines`. High allocation *rate* with a small live heap is a churn problem, not a memory problem. `[DOC]`

```go
debug.SetMemoryLimit(900 << 20) // or the GOMEMLIMIT env var; one source of truth per deployment
```

## Allocations: the first thing to remove

- **Escape analysis decides stack vs heap.** `go build -gcflags=-m` says `moved to heap`; a returned pointer, a stored interface, or a closure capture moves a value off the stack.
- **Preallocate what you know:** `make([]T, 0, n)` and `make(map[K]V, n)`. A slice that doubles from 1 to 1 000 000 copies ~2× its final size; a map that grows rehashes.
- **`[]struct` over `[]*struct`** for a batch you build and consume once: one allocation instead of N, and better locality.
- **`strconv` over `fmt`** in hot paths: `fmt.Sprintf` parses a format string and boxes arguments.
- **`strings.Builder` for concatenation in a loop**, with `Grow` when the size is known; `+` in a loop is quadratic.
- **`[]byte` at the wire, `string` at the API.** Conversions copy; `unsafe.String`/`unsafe.Slice` avoid the copy but tie the string's lifetime to the buffer — only behind a soundness argument.
- **`sync.Pool` only after a profile** shows allocation pressure on a hot path. A pooled item may be dropped at any GC, so it never holds state that must survive.
- **Batching beats micro-optimizing:** one query for 100 rows, one `Write` for 100 messages, one lock acquisition for a batch of counter updates.

### Compiler allocation help (1.25–1.27)

- **Small slice backing stores already go to the stack.** Constant-size `make` was always stack-allocated when it does not escape; 1.25 added a small speculative stack buffer (currently 32 bytes) for dynamic `make`; 1.26 added the same at `append` sites and copies an escaping stack-backed slice to the heap once at return (`runtime.move2heap`). A small slice can therefore report 0 allocations — do not hand-roll `if n <= 10` branches. A good capacity guess still helps large or retained slices. Confirm with `-gcflags=-m`; disable only to bisect (`-gcflags=all=-d=variablemakehash=n`).
- **Size-specialized malloc (1.27):** a compile-time-known allocation of ≤80 bytes calls a generated `runtime.mallocgcSmall…SC<n>` for its size class and pointer layout (measured 17–50% faster for tiny objects, ≈1% for a whole allocation-heavy service, binary +≈60 KB). Slices and boxed interfaces still go through `mallocgc`'s lookup. The fast path is off under `-race`/sanitizers and during GC marking. `GOEXPERIMENT=nosizespecializedmalloc` is a bisect opt-out (expected removed in 1.28), not a deployment setting. pprof now prints `mallocgcSmallScanNoHeaderSC3`-style symbols, so match `runtime.mallocgc` as a prefix in dashboards.
- **Stop copying and splitting on hot paths:** Go 1.26 `io.ReadAll` is about 2× faster with roughly half the allocations; 1.27 adds `strings.CutLast`/`bytes.CutLast`. `strings.Split` materializes every field; prefer `strings.IndexByte`/`Cut` and a sub-slice (sub-slicing is free). `+=` in a loop allocates a new string every iteration; use `strings.Builder` with `Grow`. `slices.SortFunc` measured 1.5–1.7× faster than `sort.Slice` on 16-byte structs (which swaps via reflection); sorting bare keys with `slices.Sort` is cheaper still.

### Generics: GC shapes and dictionaries

Go compiles a generic function once per **GC shape** (all pointer types share `go.shape.*uint8`) with a dictionary holding type-specific method addresses. A method call on a type parameter is an indirect call per invocation — measured 3.5× the cycles of a hand-written loop for struct values and 4.8× for pointers, even when the generic function inlined.

- **In hot generic code pass the comparison, key, or hash as a `func` argument** (`slices.SortFunc`/`slices.MaxFunc` design), not a method in the constraint: when the small generic inlines, the func literal inlines with it and the loop matches hand-written speed.
- **Keep the generic body inside the inline budget (80).** If it does not inline, the func call stays indirect and the gain disappears. `go build -gcflags=-m=2` prints cost and `can inline`; `go tool nm` shows `go.shape` symbols; a method frame (for example `Less`) under a `go.shape` function in pprof is the tell.
- Basic types (`cmp.Ordered`, `uint64`) get their own shape and are free; pointer type arguments all share one shape.

## Struct and container layout

- **Order fields by alignment** in a struct allocated millions of times: `bool`, `int32`, `int64`, pointer — mixing widths inserts padding. `betteralign` (`github.com/dkorunic/betteralign`; drop-in fork of the removed `fieldalignment` pass) reports the win; apply it only to hot structs, since reordering hurts readability.
- **Small maps are not free, but measure before replacing them:** Go 1.24 introduced Swiss Tables and changed map constants; benchmark a slice of pairs or a switch for tiny fixed key sets instead of assuming.
- **`map[string]struct{}` for a set**; `map[string]bool` carries a byte per key for no reason.
- **Avoid `any` in hot paths:** boxing an `int` or a struct allocates and defeats inlining. Generics use GC-shape stenciling plus dictionaries (not full monomorphization); often they avoid boxing, but measure. `[DOC]`

## Contention and concurrency

- **A mutex around one counter is a bottleneck:** `atomic.Int64` is a single instruction on x86-64. Use atomics for one word; a mutex for a group of fields that must change together.
- **Sharding** a hot map (`[N]struct{ mu sync.Mutex; m map[K]V }`) trades memory for parallelism; measure before adding it.
- **False sharing** — goroutines writing adjacent counters that share a cache line — shows up as a CPU profile dominated by an atomic add or plain store while instruction count stays flat and cycles grow with the goroutine count. The line is 64 bytes on x86 but **128 bytes on Apple Silicon and some arm64** (`sysctl hw.cachelinesize`, `getconf LEVEL1_DCACHE_LINESIZE`); hard-coded 64-byte padding still puts two slots on a line there (measured 1.3–1.5× the cycles of 128-byte slots; packed 16-byte slots were 3.7× slower on a realistic workload). Pad with the platform's constant (`golang.org/x/sys/cpu.CacheLinePad`) or a fixed 128-byte slot; better, accumulate in locals and publish once when the loop ends. Padding never fixes **true** sharing (producer and consumer re-reading each other's index on every item): cache the peer index and re-read only when the ring looks full or empty.
- **`GOMAXPROCS` is set from the cgroup CPU limit since 1.25**; setting it to the node's CPU count in a 2-CPU container creates a scheduler queue with no capacity behind it.
- **A worker pool with a bounded queue** beats `go f()` per item: unbounded goroutines turn a latency spike into an OOM.

## HTTP and I/O

- **Reuse the client.** A `http.Client` per request creates a `Transport` per request, so connections are never reused and TLS handshakes pile up. One client per downstream, with tuned limits.
- **`Transport.MaxIdleConnsPerHost`** defaults to 2 — far below what a busy client needs. Set it to the concurrency you allow, and `IdleConnTimeout` to match the server's.
- **`bufio` around small writes:** an unbuffered `io.Writer` in a loop is a syscall per write.
- **`io.Copy` over a manual loop**; it uses `ReadFrom`/`WriteTo` fast paths.
- **Set deadlines on every network operation** — a context with a timeout on the request, and a client-level timeout as the backstop.
- **Compression defaults changed in 1.27:** `compress/flate` (and gzip/zlib/zip/png) levels 1–6 now use the fast encoder — measured 3–12× faster with output up to ~13% larger; level 9 keeps the small output. Pick `gzip.BestCompression` only when bytes beat CPU, and never golden-file compressed bytes or hash them into cache keys.

## Compiler and profile-guided optimization

- **Inlining is the biggest lever you do not control directly.** A function over the inline budget (cost 80) is not inlined; moving a rare branch into a helper keeps the hot path inlineable. `-gcflags=-m=2` shows the decision and cost; `go tool objdump` shows the loop.
- **PGO is a build flag, not a rewrite.** Collect a production CPU profile of the shipped binary for at least 30 s under real load (`/debug/pprof/profile?seconds=30`); merge instances with `go tool pprof -proto a.pprof b.pprof > merged.pprof`; commit it as `default.pgo` in the main package (or pass `-pgo=profile.pprof`). `go version -m ./bin/app` confirms which `-pgo` shipped.
- **A short profile does nothing.** On a log router, a 2.4 s profile cut 8.8–10% of instructions and 4.5–7.4% of cycles, while a 0.4 s profile gave 0.2%: too few call sites crossed the hot threshold. Nearly all the gain came from hot-call-site inlining (the budget rises to ~2000 for hot sites); devirtualization pays only when the hot interface target is large enough to inline behind the type check. Merged profiles and profiles from a different traffic mix gave the same gain, and re-profiling the PGO build was stable; refresh `default.pgo` per release.
- **Inspect the compiler's work, not just wall time.** Diff `-gcflags=-m` output with and without the profile; `-gcflags=-d=pgodebug=1` prints the hot threshold and which functions got the raised budget. Measure with counters plus `benchstat`, since a 5–10% gain hides under shared-host wall-time noise.
- **`-ldflags=-s -w`** strips the symbol table and DWARF from a release binary; keep a separate build with symbols for profiling and core dumps.
- **SIMD** is experimental (`GOEXPERIMENT=simd`): `simd/archsimd` (amd64 in 1.26; arm64/wasm in 1.27) and portable `simd` (1.27). The API is unstable; do not build a production strategy on it yet.
- **CGO is a performance decision too:** a cgo call was made ~30% cheaper in 1.26 but still crosses the scheduler; keep it out of hot loops.

## What a benchmark must contain

```go
func BenchmarkDecode(b *testing.B) {
	payload := loadFixture(b) // once, outside the loop
	b.ReportAllocs()
	b.SetBytes(int64(len(payload))) // MB/s in the comparison
	for b.Loop() {
		out, err := Decode(payload)
		if err != nil {
			b.Fatal(err)
		}
		sink.Store(out) // keep the result alive
	}
}
```

- **`b.Loop()`** (1.24+) resets the timer automatically and keeps loop locals alive; `b.N` loops lose to the compiler's dead-code elimination. Put setup before `for b.Loop()`; use `b.StopTimer`/`b.ResetTimer` only for work mixed inside the loop. Go 1.26 removed the inlining barrier `B.Loop` previously imposed on the loop body, so converted benchmarks are safer to trust.
- **`b.ReportAllocs()`** every time; an allocation count that doubles is a regression even when the time does not move.
- **Sub-benchmarks per size**, and `-cpu=1,4` for anything with a lock.
- **Micro-benchmarks are not load tests:** they cannot see queueing, connection pools, or p99 across goroutines. A throughput claim needs a deployed target (see [testing.md](testing.md#benchmarks-and-performance-tests)).

## Verification

- `benchstat old.txt new.txt` quoted in the change; a single-run delta is not evidence.
- The profile excerpt (`pprof -top -cum`, or the trace section) that motivated the change, before and after.
- `go test -race` still green: an optimization that introduces a race is not an optimization.
- Allocation delta from `-benchmem` for the changed benchmark.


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
- **Fan out to several sinks with `slog.NewMultiHandler` (1.26)** instead of wrapping handlers by hand; `Enabled` reports true if any child is enabled.
- **Level from a `slog.LevelVar`**, so it changes at runtime without a restart; default `Info`, `Debug` only for a bounded investigation.
- **Every log line that matters carries the request id and trace id** (see below), or it cannot be joined to anything. Generate request IDs server-side or validate/truncate client-supplied IDs; never trust `X-Request-ID` for audit identity. `[SEC]`
- **Log at the boundary that owns the decision.** Logging the same error at four levels produces four alerts for one incident.

What must never reach a log line: tokens, passwords, full authorization headers, cookies, card data, raw bodies of auth endpoints, and PII that is not required for the incident. Redaction is a test, not a convention — assert that `Debug()` and the log output of a secret wrapper contain the placeholder.

```go
type APIKey string

func (k APIKey) String() string   { return "APIKey(redacted)" }
func (k APIKey) LogValue() slog.Value { return slog.StringValue("redacted") }
func (k APIKey) GoString() string { return "APIKey(redacted)" }
func (k APIKey) MarshalJSON() ([]byte, error) { return []byte(`"redacted"`), nil }
func (k APIKey) MarshalText() ([]byte, error) { return []byte("redacted"), nil }
```

`LogValue` is the `slog.LogValuer` hook: without it, `slog.Any("key", k)` prints the value. Implement `MarshalJSON`/`MarshalText` too (gosec `G117`), and test redaction with both `slog.NewJSONHandler` and `slog.NewTextHandler`. Also redact URL query strings/userinfo, `*url.Error`, authorization headers, cookies, trace/span attributes, baggage, and client-supplied request IDs.

## Traces: one span per boundary, propagation or nothing

- **A server span per inbound request**, created from `r.Context()`, with stable semconv attributes: `http.request.method`, `http.response.status_code`, `http.route` (the template, not the URL), `url.scheme`, `error.type`. `otelhttp` now reads `http.Request.Pattern` for `http.route`. `[OTEL]`
- **A client span per outbound call**, with server/service identity (`server.service.name` on client spans, `client.service.name` on server spans; `peer.service` is deprecated) and the operation; the span makes a slow handler attributable to the DB or downstream.
- **Propagation is the contract:** extract the incoming W3C `traceparent`, inject the outgoing one; set `otel.SetTextMapPropagator(propagation.TraceContext{}, propagation.Baggage{})`, install `otel.SetErrorHandler`, set a resource `service.name`, and correlate logs via `otelslog` or `trace.SpanContextFromContext`. A missing injection turns one trace into three unrelated ones.
- **Goroutines do not inherit the parent's span.** Pass the context; if a goroutine must outlive the request, start a span from `context.WithoutCancel(ctx)` so it is explicitly detached.
- **Instrument the boundaries, not every function.** A span per helper multiplies cost and buries the signal; the tracer's sampler drops what it does not need.

## Metrics: RED plus saturation

| Signal | Metric | Notes |
|---|---|---|
| Duration | OTel `http.server.request.duration` (Histogram, seconds) with `http.request.method`, `url.scheme`, `http.response.status_code`, `http.route`, `error.type`; Prometheus translation `http_server_request_duration_seconds` | Advisory buckets `0.005…10` around the SLO; derive request rate and error count from the histogram's count filtered by status |
| Active requests | OTel `http.server.active_requests` (opt-in) | Concurrency signal |
| Saturation | pool in-use/max, goroutines, queue depth, GC pause; use `go.opentelemetry.io/contrib/instrumentation/runtime` | The leading indicator; latency is the lagging one |
| Business | `orders_created_total`, `payments_failed_total` | What the dashboard's first row should be |

There is no standard `http_requests_total` OTel metric; if the backend is Prometheus, emit the canonical OTel metric names or translate them deliberately. `[OTEL]`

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

- **Never mount `net/http/pprof` on the service mux.** Use a second `http.Server` on `127.0.0.1:6060` (or a separate admin port) that is not exposed by the ingress; give it timeouts and cap CPU profile `seconds`.
- **Gate the endpoint** behind an auth check or a build tag when it must be reachable from the cluster. In Go 1.27+ tracebacks for modules with `go >= 1.27` include pprof goroutine labels unless `GODEBUG=tracebacklabels=0`; keep labels non-sensitive.
- **Profiles to reach for:** `profile` (CPU), `heap?gc=1` (in-use), `allocs` (lifetime), `block` and `mutex` (contention, need `runtime.SetBlockProfileRate(1)`/`runtime.SetMutexProfileFraction(1)`), `goroutine?debug=2` (stacks), and the GA `goroutineleak` profile (`/debug/pprof/goroutineleak`).
- **OTel wiring:** use `otelhttp.NewHandler`/`otelhttp.NewTransport` for HTTP boundaries, start runtime instrumentation via `runtime.Start()` (Go runtime metrics), and shut down tracer/meter/logger providers with bounded contexts after draining the server.
- **Continuous profiling** (Pyroscope/Parca, or a vendor agent) attributes a live regression to a function without reproducing it; sample at ~100 Hz and keep labels bounded.

## Shutdown and flush

OTel batch exporters buffer spans and metrics in memory. On `SIGTERM`, after the server drains, call the tracer and meter providers' `Shutdown(ctx)`, or the last window — the one covering the incident — is lost. Bound the flush with the same deadline as the drain so shutdown cannot hang.


## Sources

| Tag | Source |
|---|---|
| `[DOC]` | Standard library docs (`runtime`, `runtime/metrics`, `net/http`) — https://pkg.go.dev/ ; Standard library docs (`log/slog`, `net/http/pprof`) — https://pkg.go.dev/ |
| `[PROF]` | Go Diagnostics — https://go.dev/doc/diagnostics |
| `[GC]` | A Guide to the Go Garbage Collector — https://go.dev/doc/gc-guide |
| `[PGO]` | Profile-guided optimization — https://go.dev/doc/pgo |
| `[REL]` | Go release notes — https://go.dev/doc/devel/release |
| `[EFF]` | Effective Go — https://go.dev/doc/effective_go |
| `[SRE]` | Google SRE Workbook: alerting on SLOs — https://sre.google/workbook/alerting-on-slos/ |
| `[OTEL]` | OpenTelemetry semantic conventions (HTTP spans/metrics) and Go instrumentation — https://opentelemetry.io/docs/specs/semconv/http/ |
| `[SEC]` | Go Security Best Practices — https://go.dev/doc/security/best-practices |
| `[UBER]` | Uber Go Style Guide (logging section) — https://github.com/uber-go/guide/blob/master/style.md |
| `[BLOG]` | The Go Blog: Allocating on the Stack, Size-Specialized Memory Allocation, PGO docs — https://go.dev/blog/ |
| `[BENCH]` | Independent Go 1.26/1.27 measurements — Lamplit Labs performance series https://blogs.lamplitlabs.com/ ; ImportStatic Go notes https://importstatic.com/go/ ; Lemire JSON v2 benchmark https://lemire.me/blog/2026/08/29/the-new-go-json-api-twice-as-fast-or-1-5x-slower/ |
