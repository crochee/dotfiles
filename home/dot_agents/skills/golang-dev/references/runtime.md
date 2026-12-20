# Go Runtime: Concurrency and Unsafe Boundaries

**Load this reference when:** starting goroutines, choosing `errgroup`/`WaitGroup`/channels, passing `context.Context`, diagnosing races/leaks/deadlocks, `sync`/atomic/timers, `singleflight`, shutdown ordering, or touching `unsafe`, `reflect`, cgo, `//go:linkname`, and C bindings.

## Choosing the primitive

| Need | Use | Why not the others |
|---|---|---|
| Fan-out where the first failure must cancel the rest | `errgroup.WithContext` | `WaitGroup` has no error channel, so it cannot abort the others |
| Fan-out that cannot fail, needs only a barrier | `sync.WaitGroup` | `errgroup` adds context and error plumbing nobody uses |
| Streaming values between stages, or bounding a producer | plain channels | a wait group carries no values and gives no back-pressure |
| One counter or one flag | `sync/atomic` | a mutex around one `int64` blocks every reader |
| Shared mutable state read by many | `sync.RWMutex` | an atomic cannot guard a map |

`errgroup` lives in `golang.org/x/sync`; declare it in `go.mod`. `[GOOG]` `[UBER]` `[MOD]`

## Context rules

A `ctx` is never nil, the first parameter, named `ctx`, and never in a struct field. Pass
`context.Background()` at a request's entry point, `context.TODO()` while refactoring. `[CRC]` `[GOOG]`

`context.WithoutCancel(ctx)` (Go 1.21) keeps the values but drops the cancellation, for work that must outlive the request. `context.AfterFunc(ctx, f)` (Go 1.21) runs `f` when the context is cancelled. `[REL]`

## Derive and cancel

Derive with `context.WithTimeout` or `WithCancel` and cancel with `defer`, so every return path
releases the child's resources. Anything outliving its caller selects on `ctx.Done()`. `[CRC]`
```go
ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
defer cancel()

select {
case <-ctx.Done():
	return ctx.Err()
default:
	return work(ctx)
}
```

## Fan-out with errgroup

`errgroup.WithContext` cancels the derived context on the first non-nil error. Set
`g.SetLimit(n)` when the input exceeds what the downstream tolerates. `[UBER]` `[GOOG]`
```go
package mirror

import (
	"context"
	"fmt"

	"golang.org/x/sync/errgroup"
)

// FetchAll runs fetch concurrently; the first failure cancels the rest.
func FetchAll(ctx context.Context, urls []string,
	fetch func(context.Context, string) (string, error)) ([]string, error) {
	g, ctx := errgroup.WithContext(ctx)
	bodies := make([]string, len(urls))

	for i, url := range urls {
		g.Go(func() error {
			body, err := fetch(ctx, url)
			if err != nil {
				return fmt.Errorf("mirror %s: %w", url, err)
			}
			bodies[i] = body
			return nil
		})
	}

	if err := g.Wait(); err != nil {
		return nil, err
	}
	return bodies, nil
}
```

The closure captures `i` and `url` per iteration only when the module's `go` directive is 1.22
or newer; on 1.21 or lower every goroutine observes the last value of `url`. `[BLOG]`

## Fan-out that cannot fail

Use `sync.WaitGroup`. On Go 1.25 or newer call `wg.Go` — it counts the goroutine and releases it, so there is no `Add`/`Done` pair to get wrong. `[REL]`
```go
var wg sync.WaitGroup
for _, task := range tasks {
	wg.Go(task) // Go 1.25+: the Add/Done pair is gone
}
wg.Wait()
```

On Go 1.24 and older `wg.Go` does not exist: call `wg.Add(1)` before the `go` statement, never inside it, and `defer wg.Done()` inside. `go vet`'s `waitgroup` analyzer (added in Go 1.25) reports a misplaced `Add`; on Go 1.25+ `go fix`'s `waitgroupgo` modernizer (renamed from `waitgroup` in Go 1.27) rewrites `Add`/`go`/`Done` into `wg.Go`. `[GOOG]` `[REL]`
```go
var wg sync.WaitGroup
for _, task := range tasks {
	wg.Add(1) // before the go statement, never inside it
	go func() {
		defer wg.Done()
		task()
	}()
}
wg.Wait()
```

## Channels

The sender closes the channel, exactly once, when it has nothing more to send; a receiver never
closes a channel it did not create. Size a buffer for the burst you will hold in memory. Every
blocking send and receive selects on `ctx.Done()`. `[CRC]` `[UBER]`
```go
func Produce(ctx context.Context, source []int, out chan<- int) {
	defer close(out) // the sender closes, once
	for _, v := range source {
		select {
		case out <- v:
		case <-ctx.Done():
			return
		}
	}
}
```

## Shared state

Read-mostly state uses `sync.RWMutex`, otherwise `sync.Mutex`; a counter or flag uses
`sync/atomic`. Never hold a lock across a blocking call — a network round trip, a channel send,
a `ctx` wait: copy what you need out, unlock, then work. `[CRC]` `[GOOG]` `[LINT]`
```go
func (c *Cache) Get(key string) (string, bool) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	v, ok := c.items[key]
	return v, ok
}
```

Use `sync.Pool` only when a profile shows allocation pressure. A pooled item may be removed at
any time without notice, so a pool never holds state that is still needed. `[CRC]` `[UBER]`

## Goroutine ownership

Every goroutine has a named owner and a stop condition — cancellation on `ctx.Done()`, or a
closed channel. One that outlives its request keeps that request's resources alive. `[CRC]`
`[UBER]`

## Leak detection

Run `go test -race ./...` on every change; add `goleak.VerifyTestMain(m)`. `[UBER]` `[LINT]`
```go
package worker_test

import "go.uber.org/goleak"

func TestMain(m *testing.M) {
	goleak.VerifyTestMain(m)
}
```

`goleak` proves a leak inside one test binary. Go 1.27's `goroutineleak` pprof profile reports the goroutines a running service leaked: goroutines blocked on a primitive that no runnable goroutine can unblock. Use both — the test asserts, the profile finds what escaped. `[REL]` `[UBER]`

## Timers

Go 1.23 made `time.Timer` channels unbuffered and Go 1.27 removed the `asynctimerchan` GODEBUG, so timer channels are always unbuffered now. A timer nobody references is collected, so the old leak worry is gone, but `time.After` inside a loop still allocates one timer per iteration — keep a `*time.Timer` and `Reset` it when the interval is fixed. A deadline that must reach the caller belongs in `context.WithTimeout`, not in a timer channel. `[REL]`

## Goroutines and the CPU limit

Since Go 1.25 the runtime reads the cgroup CPU limit of its container and updates `GOMAXPROCS` when that limit changes, so a container does not need `GOMAXPROCS` set by hand — and setting it to the node's CPU count defeats the limit. Kubernetes `limits.cpu` becomes the cgroup quota; `requests.cpu` does not. `[REL]`

## Message passing or shared state

| Situation | Choose |
|---|---|
| Ownership of a value transfers from one stage to the next | channel — the hand-off is the synchronisation |
| Several goroutines read and update the same state | mutex — a channel would rebuild a shared variable badly |
| One producer, many consumers | one channel per consumer, or a fan-out goroutine per consumer |
| A result is needed once, by one caller | a function call, not a channel |

Communicate when ownership moves; share with a lock when state persists. A channel
where a function call would do adds a goroutine, a buffer decision, and a shutdown path.
`[UBER]`

## Bounded concurrency

Unbounded `go f()` in a loop turns a latency spike into an OOM: the queue is the scheduler, and the scheduler has no back-pressure.

- **`errgroup.SetLimit(n)`** caps the goroutines for a fan-out; `Go` blocks once the limit is reached, and `TryGo` (x/sync v0.7+) returns `false` instead — the right call when the caller can shed the work rather than queue it.
- **`golang.org/x/sync/semaphore`** when the resource is weighted (a query costs 3 units, an upload 10) rather than one goroutine per unit.
- **A fixed worker pool with a bounded queue** when the work arrives continuously: `n` workers reading from a channel of size `q`; when the queue is full, the producer blocks or sheds, and that decision is explicit.
- Pick `n` from the downstream's capacity (DB pool size, CPU count, remote rate limit), not from the input size.

## Lost cancellation and causes

- **`defer cancel()` after every `WithCancel`/`WithTimeout`/`WithDeadline`.** A leaked context keeps its timer and its parent's child list alive; `go vet`'s `lostcancel` analyzer catches the obvious forms.
- **`context.WithCancelCause` + `context.Cause(ctx)`** carry *why* a context ended, so a caller can distinguish a client disconnect from a deadline from a shutdown.
- **Return `ctx.Err()` only after checking `ctx.Done()`**; `context.Canceled` and `context.DeadlineExceeded` are the two values callers branch on.
- **Never derive from `context.Background()` inside a request** — that detaches the work from every deadline above it.

## Deduplicating work with `singleflight`

`singleflight.Group` collapses concurrent calls for the same key into one execution and shares the result. It is the fix for a cache stampede, not a general cache.

```go
var group singleflight.Group

func (c *Cache) Get(ctx context.Context, key string) (string, error) {
	if v, ok := c.lookup(key); ok {
		return v, nil
	}
	v, err, _ := group.Do(key, func() (any, error) {
		return c.load(ctx, key) // one loader runs; the rest wait on it
	})
	return v.(string), err
}
```

- **`Do` blocks every caller**; `DoChan` plus a `select` on `ctx.Done()` keeps a cancelled caller from waiting on someone else's load.
- **A shared error is shared by every caller**; only use it when the failure is deterministic for that key.
- The group is per-process, so it deduplicates one instance's stampede, not the fleet's; the cache's TTL jitter still matters.

## Shutdown ordering

The order is the contract; reversing two steps produces lost work or 500s on a clean deploy.

1. Stop accepting new work (listener closed, consumer stopped fetching).
2. Drain in-flight work with a bounded deadline.
3. Stop background workers (tickers, relays, pool fillers).
4. Flush telemetry (spans, metrics).
5. Close the pool and other resources.

## Atomics and the memory model

- **Use the typed wrappers** (`atomic.Int64`, `atomic.Bool`, `atomic.Pointer[T]`) — they cannot be copied by value and they make the intent obvious.
- **An atomic protects one word; a mutex protects an invariant across fields.** Two atomics updated together are not atomic together.
- **`atomic.Pointer[T]` for a read-mostly immutable snapshot:** build a new value, swap the pointer; readers never lock and never see a torn struct.
- **Memory ordering is sequential consistency for Go's `sync/atomic`**; `sync/atomic` types add no fences the language requires you to spell out. Do not port C++ memory-order reasoning into Go — there is no `Relaxed` to reach for.
- **`-race` does not prove correctness**, only the absence of detectable races on executed paths; a design that relies on a race not happening is still wrong.


## Unsafe, cgo, and reflection

### Policy: one wrapper, one invariant

`unsafe` is not a performance flag; it is a contract the compiler cannot check. Everything that needs it lives in a small package whose exported API is safe, and the rest of the repository imports that package instead of `unsafe`.

- **Every `unsafe.Pointer` conversion names the invariant it relies on** in a comment at the conversion, not at the top of the file.
- **`go test -race` enables `checkptr`**, which catches pointer arithmetic that leaves its allocation; run it on the package. `-gcflags=all=-d=checkptr=2` makes the check stricter.
- **`//go:linkname` is banned.** It reaches into the runtime's private symbols with no compatibility guarantee and breaks across releases; there is no supported use in application code.
- **`unsafe` is the last resort after** a slice copy, a `sync.Pool`, an arena-like batch, or a generic function. Measure first; the copy is usually cheaper than the bug.

### Pointer rules that actually matter

```go
// alias returns a string sharing b's memory. b must not be mutated or freed
// while the result is alive — the caller guarantees it by scope.
func alias(b []byte) string {
	return unsafe.String(unsafe.SliceData(b), len(b))
}
```

- **`unsafe.String`/`unsafe.StringData`** (1.20) and **`unsafe.Slice`/`unsafe.SliceData`** (1.17/1.20) replace every `reflect.SliceHeader`/`StringHeader` trick; those header types are deprecated for exactly this reason.
- **Never keep a `uintptr` in a variable.** `uintptr` is not a reference: the object may be freed/reused and goroutine stacks can move (the heap GC itself is non-moving). Convert `uintptr` to `unsafe.Pointer` only in the same expression, or use `unsafe.Add(p, n)` directly.
- **Lifetime is the whole risk.** A `string` aliasing a `[]byte` breaks the moment the buffer is reused (a `bytes.Buffer.Reset`, a pooled slice, a network read loop). Copy at the boundary unless the alias lives within one function.
- **`runtime.KeepAlive(x)`** extends an object's lifetime to that call when the compiler would otherwise consider it dead before a finalizer or a syscall that still uses its memory.
- **Alignment and size** are the caller's job: `unsafe.Slice((*T)(p), n)` over a buffer that is not aligned for `T` is undefined behaviour on some architectures, not just slower.

### Reflection

- **`reflect.TypeFor[T]()`** (1.22) replaces `reflect.TypeOf((*T)(nil)).Elem()`.
- **Do not mutate through reflect in production paths.** `Value.Set`, `FieldByName`, and `Interface()` allocate, are not inlinable, and fail at runtime where a type assertion would fail at compile time.
- **A type assertion is reflection's cheap cousin:** `v, ok := x.(T)` costs one interface check; a `reflect` walk costs orders of magnitude more.
- **`encoding/json` and struct tags are reflection.** On Go 1.27+ the v1 API (`encoding/json`) is backed by the v2 engine with v1 defaults:
  - **v1 API:** unmarshal is significantly faster (one 79 KB payload measured ~25% faster with ~29% fewer allocations); marshal is broadly at parity in the release notes, but independent typed-struct benchmarks found it ~1.5× slower while `any` marshaling got faster — benchmark a marshal hot path against `GOEXPERIMENT=nojsonv2` before accepting it. Behaviour is preserved but error text may change: assert error types (`*json.SyntaxError`, `*json.UnmarshalTypeError`), not strings. `nojsonv2` is a temporary escape hatch.
  - **v2 API (`encoding/json/v2`, `jsontext`):** stricter defaults — rejects duplicate names and invalid UTF-8, exact-case field names, nil slice/map encode as `[]`/`{}`, `omitempty` no longer drops `false`/`0` (use `omitzero`), `time.Duration` has no default form, HTML escaping is minimal (enable with `jsontext.EscapeForHTML(true)`), maps are unsorted unless `Deterministic(true)` is passed, and `Marshal` prefers a non-nil pointer. Options include `RejectUnknownMembers(true)`, `MatchCaseInsensitiveNames(true)`, and the `case:ignore`/`embed` tags. Unmarshal is 1.5–2.3× faster than the old engine in public benchmarks. Migrate option-by-option with `encoding/json`'s `DefaultOptionsV1()` passed to `jsonv2.Marshal`/`Unmarshal` (flip one behaviour at a time with its `FormatDurationAsNano(true)` etc.), or compare production traffic with `jsonsplit`.
  - On older floors or after profiling, generated encoders (`easyjson`, `jsoniter`) may still help; never hand-roll a `reflect` loop. `[REL]` `[BENCH]`

### cgo: the cost and the rules

cgo is justified when a library has no pure-Go equivalent and no service boundary: `libpq` behind `pgx` is not needed (pgx is pure Go), `sqlite` via `mattn/go-sqlite3` often is, a vendor SDK usually is.

- **A call crosses the scheduler** and costs far more than a Go call; it was made ~30% cheaper in 1.26 and is still not free. Keep cgo out of per-request hot loops, and batch across the boundary.
- **Go's pointer rules apply:** C code may not retain a Go pointer after the call returns, and a Go pointer to Go memory containing Go pointers may not be passed to C. For long-lived C state, hand over a `runtime/cgo.Handle` (1.17+) or allocate in C; `runtime.Pinner` (1.21+) can pin a Go object for C to hold across calls, but unpin it when done.
- **`C.CString` allocates in C memory that Go's GC does not track** — `defer C.free(unsafe.Pointer(s))` on every path, and free inside loops promptly (helper or explicit free) rather than deferring every iteration. A missing free is a leak the Go heap profile will not show.
- **Return codes and `errno`** are the C error channel; `C.GoString(C.strerror(...))` before the next call clobbers it.
- **`CGO_ENABLED=0` is impossible with cgo code.** A project that needs it also needs a static-link story (external linking, a musl toolchain), or a documented exception in the compatibility matrix.
- **`-race` works with cgo**, but only for the Go side; a race inside the C library is invisible. Vendor code with its own TSAN build if that matters.
- **Signals and threads:** a C library that installs signal handlers or expects a thread-local `errno` interacts badly with the Go scheduler; pin with `runtime.LockOSThread` only when the library documents the requirement.

### Plugins and other runtime escapes

- **`plugin` is unsupported on Windows, needs an exact toolchain match, and cannot be unloaded.** A plugin architecture is usually an interface plus a process boundary; reach for `plugin` only when both sides ship in one image.
- **Prefer `runtime.AddCleanup`** (1.24) over `runtime.SetFinalizer` for new code: cleanup is tied to an object's lifetime without resurrecting it or delaying collection a cycle. `SetFinalizer` remains supported.
- **A `SIGSEGV` inside cgo prints a Go traceback that ends at the call** — the frame you need is in C; build with symbols and use the platform debugger.

### Verifying unsafe code

| Check | Command | Catches |
|---|---|---|
| Race + pointer arithmetic | `go test -race ./pkg` | Races, out-of-bounds pointer arithmetic (checkptr) |
| Stricter pointer checks | `go test -gcflags=all=-d=checkptr=2 ./pkg` | Conversions that leave their allocation |
| C heap leaks | ASan build of the C dependency, or Valgrind on a C-only test binary | Leaks and invalid frees the Go heap profile cannot see |
| Stricter cgo pointer checks | `GOEXPERIMENT=cgocheck2 go test ./pkg` (build-time experiment, requires rebuild; not a `GODEBUG` setting) | Unpinned Go pointer stored into non-Go memory and other cgo pointer-rule violations |
| Leaks across the boundary | `goleak`, `goroutineleak` profile | Goroutines blocked in a C call |
| Undefined behaviour in C/C interop | `CGO_ENABLED=1 go test -asan ./pkg` (also implies `checkptr`; cannot combine with `-race`); TSan requires the C library's own TSan build | Memory errors, overflows, races the Go toolchain cannot see |

A change that adds `unsafe` without a test that fails on the old code is a change with no evidence; the invariant in the comment is the specification, and the test is the proof.


## Sources

| Tag | Source |
|---|---|
| `[CRC]` | Go Code Review Comments — https://go.dev/wiki/CodeReviewComments |
| `[BLOG]` | The Go Blog — https://go.dev/blog/ |
| `[GOOG]` | Google Go Style Guide — https://github.com/google/styleguide/blob/gh-pages/go/guide.md |
| `[LINT]` | golangci-lint linters — https://golangci-lint.run/docs/linters/ |
| `[MOD]` | Go Modules Reference — https://go.dev/ref/mod |
| `[REL]` | Go release notes — https://go.dev/doc/devel/release |
| `[UBER]` | Uber Go Style Guide — https://github.com/uber-go/guide/blob/master/style.md |
| `[CGO]` | cgo documentation (`cmd/cgo`) — https://pkg.go.dev/cmd/cgo |
| `[DOC]` | Standard library docs (`unsafe`, `reflect`, `runtime/cgo`, `encoding/json`, `encoding/json/v2`) — https://pkg.go.dev/ |
| `[BENCH]` | Independent Go 1.27 JSON benchmarks — Daniel Lemire https://lemire.me/blog/2026/08/29/the-new-go-json-api-twice-as-fast-or-1-5x-slower/ ; ImportStatic https://importstatic.com/go/go-json-v2-migration |
