**Load this reference when:** a change touches `unsafe`, `//go:linkname`, `reflect`-driven mutation, cgo, or a C library through `-sys`-style bindings — the places where Go's runtime checks stop protecting you.

## Policy: one wrapper, one invariant

`unsafe` is not a performance flag; it is a contract the compiler cannot check. Everything that needs it lives in a small package whose exported API is safe, and the rest of the repository imports that package instead of `unsafe`.

- **Every `unsafe.Pointer` conversion names the invariant it relies on** in a comment at the conversion, not at the top of the file.
- **`go test -race` enables `checkptr`**, which catches pointer arithmetic that leaves its allocation; run it on the package. `-gcflags=all=-d=checkptr=2` makes the check stricter.
- **`//go:linkname` is banned.** It reaches into the runtime's private symbols with no compatibility guarantee and breaks across releases; there is no supported use in application code.
- **`unsafe` is the last resort after** a slice copy, a `sync.Pool`, an arena-like batch, or a generic function. Measure first; the copy is usually cheaper than the bug.

## Pointer rules that actually matter

```go
// alias returns a string sharing b's memory. b must not be mutated or freed
// while the result is alive — the caller guarantees it by scope.
func alias(b []byte) string {
	return unsafe.String(unsafe.SliceData(b), len(b))
}
```

- **`unsafe.String`/`unsafe.StringData`** (1.20) and **`unsafe.Slice`/`unsafe.SliceData`** (1.17/1.20) replace every `reflect.SliceHeader`/`StringHeader` trick; those header types are deprecated for exactly this reason.
- **Never keep a `uintptr` in a variable.** `uintptr` is not a reference: the GC may move or free the object. Convert to `unsafe.Pointer` in the same expression (`unsafe.Add(p, n)`), never across a statement.
- **Lifetime is the whole risk.** A `string` aliasing a `[]byte` breaks the moment the buffer is reused (a `bytes.Buffer.Reset`, a pooled slice, a network read loop). Copy at the boundary unless the alias lives within one function.
- **`runtime.KeepAlive(x)`** extends an object's lifetime to that call when the compiler would otherwise consider it dead before a finalizer or a syscall that still uses its memory.
- **Alignment and size** are the caller's job: `unsafe.Slice((*T)(p), n)` over a buffer that is not aligned for `T` is undefined behaviour on some architectures, not just slower.

## Reflection

- **`reflect.TypeFor[T]()`** (1.22) replaces `reflect.TypeOf((*T)(nil)).Elem()`.
- **Do not mutate through reflect in production paths.** `Value.Set`, `FieldByName`, and `Interface()` allocate, are not inlinable, and fail at runtime where a type assertion would fail at compile time.
- **A type assertion is reflection's cheap cousin:** `v, ok := x.(T)` costs one interface check; a `reflect` walk costs orders of magnitude more.
- **`encoding/json` and struct tags are reflection;** on a hot path, a generated encoder (`easyjson`, `jsoniter`, or `json/v2` with its faster decode) is the performance answer, not a hand-rolled `reflect` loop.

## cgo: the cost and the rules

cgo is justified when a library has no pure-Go equivalent and no service boundary: `libpq` behind `pgx` is not needed (pgx is pure Go), `sqlite` via `mattn/go-sqlite3` often is, a vendor SDK usually is.

- **A call crosses the scheduler** and costs far more than a Go call; it was made ~30% cheaper in 1.26 and is still not free. Keep cgo out of per-request hot loops, and batch across the boundary.
- **Go's pointer rules apply:** C code may not retain a Go pointer after the call returns. Pass pointers only for the call's duration; for long-lived C state, hand over a `runtime/cgo.Handle` (1.17+) or allocate in C.
- **`C.CString` allocates in C memory that Go's GC does not track** — `defer C.free(unsafe.Pointer(s))` on every path. A missing free is a leak the heap profile will not show.
- **Return codes and `errno`** are the C error channel; `C.GoString(C.strerror(...))` before the next call clobbers it.
- **`CGO_ENABLED=0` is impossible with cgo code.** A project that needs it also needs a static-link story (external linking, a musl toolchain), or a documented exception in the compatibility matrix.
- **`-race` works with cgo**, but only for the Go side; a race inside the C library is invisible. Vendor code with its own TSAN build if that matters.
- **Signals and threads:** a C library that installs signal handlers or expects a thread-local `errno` interacts badly with the Go scheduler; pin with `runtime.LockOSThread` only when the library documents the requirement.

## Plugins and other runtime escapes

- **`plugin` is unsupported on Windows, needs an exact toolchain match, and cannot be unloaded.** A plugin architecture is usually an interface plus a process boundary; reach for `plugin` only when both sides ship in one image.
- **`runtime.SetFinalizer` is replaced by `runtime.AddCleanup`** (1.24): cleanup is tied to an object's lifetime without resurrecting it or delaying collection a cycle.
- **A `SIGSEGV` inside cgo prints a Go traceback that ends at the call** — the frame you need is in C; build with symbols and use the platform debugger.

## Verifying unsafe code

| Check | Command | Catches |
|---|---|---|
| Race + pointer arithmetic | `go test -race ./pkg` | Races, out-of-bounds pointer arithmetic (checkptr) |
| Stricter pointer checks | `go test -gcflags=all=-d=checkptr=2 ./pkg` | Conversions that leave their allocation |
| C heap leaks | ASan build of the C dependency, or Valgrind on a C-only test binary | Leaks and invalid frees the Go heap profile cannot see |
| Stricter cgo pointer checks | `GODEBUG=cgocheck=2` | A Go pointer retained by C beyond the call |
| Leaks across the boundary | `goleak`, `goroutineleak` profile | Goroutines blocked in a C call |
| Undefined behaviour in C | ASan/TSan build of the C dependency | Races and overflows the Go toolchain cannot see |

A change that adds `unsafe` without a test that fails on the old code is a change with no evidence; the invariant in the comment is the specification, and the test is the proof.

## Sources

| Tag | Source |
|---|---|
| `[CGO]` | cgo documentation (`cmd/cgo`) — https://pkg.go.dev/cmd/cgo |
| `[DOC]` | Standard library docs (`unsafe`, `reflect`, `runtime/cgo`) — https://pkg.go.dev/ |
| `[REL]` | Go release notes — https://go.dev/doc/devel/release |
