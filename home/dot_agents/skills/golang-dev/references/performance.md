**Load this reference when:** a pprof profile or a latency complaint points at Go code — allocations, GC, lock contention, map or slice growth, interface boxing, HTTP client reuse, or a benchmark that must not regress.

## Measure first, and measure the right thing

| Question | Tool |
|---|---|
| Where is CPU going? | `go test -cpuprofile` or `net/http/pprof/profile?seconds=30`, then `go tool pprof -top` |
| What is allocating? | `-alloc_space` (lifetime) vs `-inuse_space` (now) on the heap profile |
| Why is a goroutine blocked? | `-debug=2` goroutine profile; `block` and `mutex` profiles (set `SetBlockProfileRate`) |
| Why is latency spiky? | `go tool trace` — scheduler, GC, syscalls, and per-goroutine timeline |
| Did it regress? | `benchstat old.txt new.txt` over `-count=10` |

A single benchmark run is not a measurement: it is a sample with a thermal and scheduling story attached. Ten runs and `benchstat`'s p-value are the minimum for a claim.

## The garbage collector and two knobs

Go's GC is concurrent and low-pause; the cost you control is **how often it runs** and **how much it lets the heap grow**.

- **`GOGC`** (default 100) sets the heap target at 2× the live heap after the last collection. Raising it trades memory for fewer cycles; lowering it does the opposite.
- **`GOMEMLIMIT`** (soft limit, 1.19+) is the right knob for a container: set it below the cgroup limit (a 1 GiB container gets `GOMEMLIMIT=900MiB`). The runtime then works harder as it approaches the limit instead of being OOM-killed. The headroom is what keeps the process inside the cgroup during a burst.
- **Green Tea GC** (default in 1.26) improves marking and scanning of small objects, with a reported 10–40% reduction in GC overhead for allocation-heavy programs; it changes the constant, not the advice.
- **Watch `runtime/metrics`** — `/gc/heap/allocs:bytes`, `/gc/pauses:seconds`, `/sched/goroutines:goroutines`. High allocation *rate* with a small live heap is a churn problem, not a memory problem.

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

## Struct and container layout

- **Order fields by alignment** in a struct allocated millions of times: `bool`, `int32`, `int64`, pointer — mixing widths inserts padding. `fieldalignment` (in `golang.org/x/tools`) reports the win; apply it only to hot structs, since the reordering hurts readability.
- **Small maps are not free:** a map read is a hash plus a probe; for ≤8 fixed keys, a slice of pairs or a switch is faster and allocates nothing.
- **`map[string]struct{}` for a set**; `map[string]bool` carries a byte per key for no reason.
- **Avoid `any` in hot paths:** boxing an `int` or a struct allocates and defeats inlining. Generics monomorphize at compile time and usually avoid it; a `fmt`-style API pays the boxing by design.

## Contention and concurrency

- **A mutex around one counter is a bottleneck:** `atomic.Int64` is a single instruction on x86-64. Use atomics for one word; a mutex for a group of fields that must change together.
- **Sharding** a hot map (`[N]struct{ mu sync.Mutex; m map[K]V }`) trades memory for parallelism; measure before adding it.
- **False sharing** — two goroutines writing adjacent counters in one cache line — shows up as a CPU profile full of `lock xadd` with no progress. Pad with `_ [64]byte` between hot fields.
- **`GOMAXPROCS` is set from the cgroup CPU limit since 1.25**; setting it to the node's CPU count in a 2-CPU container creates a scheduler queue with no capacity behind it.
- **A worker pool with a bounded queue** beats `go f()` per item: unbounded goroutines turn a latency spike into an OOM.

## HTTP and I/O

- **Reuse the client.** A `http.Client` per request creates a `Transport` per request, so connections are never reused and TLS handshakes pile up. One client per downstream, with tuned limits.
- **`Transport.MaxIdleConnsPerHost`** defaults to 2 — far below what a busy client needs. Set it to the concurrency you allow, and `IdleConnTimeout` to match the server's.
- **`bufio` around small writes:** an unbuffered `io.Writer` in a loop is a syscall per write.
- **`io.Copy` over a manual loop**; it uses `ReadFrom`/`WriteTo` fast paths.
- **Set deadlines on every network operation** — a context with a timeout on the request, and a client-level timeout as the backstop.

## Compiler and profile-guided optimization

- **Inlining is the biggest lever you do not control directly.** A function over the inline budget (complexity 80) is not inlined; moving a rare branch into a helper keeps the hot path inlineable. `-gcflags=-m=2` shows the decision.
- **PGO:** collect a representative CPU profile, then `go build -pgo=profile.pprof` (or commit `default.pgo` in the main package, which the toolchain picks up automatically). Reported gains are typically 2–14% for CPU-bound services; it is a build flag, not a rewrite.
- **`-ldflags=-s -w`** strips the symbol table and DWARF from a release binary; keep a separate build with symbols for profiling and core dumps.
- **SIMD** is experimental (`GOEXPERIMENT=simd`, 1.26/1.27) and architecture-specific; do not build a production strategy on it yet.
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

- **`b.Loop()`** (1.24+) resets the timer and keeps results alive; `b.N` loops lose to the compiler's dead-code elimination.
- **Setup outside the loop**, `b.ResetTimer()` only when the setup is unavoidable and mixed.
- **`b.ReportAllocs()`** every time; an allocation count that doubles is a regression even when the time does not move.
- **Sub-benchmarks per size**, and `-cpu=1,4` for anything with a lock.
- **Micro-benchmarks are not load tests:** they cannot see queueing, connection pools, or p99 across goroutines. A throughput claim needs a deployed target (see [testing.md](testing.md#benchmarks-and-performance-tests)).

## Verification

- `benchstat old.txt new.txt` quoted in the change; a single-run delta is not evidence.
- The profile excerpt (`pprof -top -cum`, or the trace section) that motivated the change, before and after.
- `go test -race` still green: an optimization that introduces a race is not an optimization.
- Allocation delta from `-benchmem` for the changed benchmark.

## Sources

| Tag | Source |
|---|---|
| `[DOC]` | Standard library docs (`runtime`, `runtime/metrics`, `net/http`) — https://pkg.go.dev/ |
| `[PROF]` | Go Diagnostics — https://go.dev/doc/diagnostics |
| `[GC]` | A Guide to the Go Garbage Collector — https://go.dev/doc/gc-guide |
| `[PGO]` | Profile-guided optimization — https://go.dev/doc/pgo |
| `[REL]` | Go release notes — https://go.dev/doc/devel/release |
