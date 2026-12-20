# Go Design: APIs, Packages, Modules, and Wiring

**Load this reference when:** designing or reviewing Go package/module boundaries, exported API and error contracts, constructors/zero values, generics, generic methods, doc comments, structured logging in libraries, repository layout, dependency direction, `main` wiring, `init()` discipline, `go.work`, build tags, or standard-library helpers. (Logging, tracing and metrics detail is in [diagnostics.md](diagnostics.md).)

## Names and doc comments

Go's own spellings are the contract: `MixedCaps`, no underscores — `ServeHTTP`, never `serve_http`. `[CRC]`

| Use | Not |
|---|---|
| `userID`, `apiURL`, `httpClient`, `parseJSON` | `userId`, `apiUrl`, `HttpClient`, `parseJson` |
| `tlsConfig`, `sqlDB`, `rpcClient`, `uuidValue` | `tlsconfiguration`, `sqlDb` |

Initialisms stay capitalised: `URL`, `HTTP`, `ID`, `API`, `JSON`, `SQL`, `TLS`, `TCP`, `UDP`, `IP`, `UUID`, `RPC`, `CLI`, `CPU`, `OS`, `UID`, `GID`, `HTML`, `XML`, `YAML`. `[GOOG]`

A package name is short, lowercase, one word: `http`, `tar`, `useragent` — no underscores, no plurals, and none of `utils`, `common`, `models`, `base`. `[GOOG]`

A receiver name is one or two letters, the same for every method of a type; never `this` or `self`, and omit it entirely when the method does not use it. `[GOOG]`

Every exported identifier carries a doc comment that starts with its name, and a package comment starts with `Package <name>`. `any` replaces `interface{}` (Go 1.18). `[CRC]` `[EFF]`

## Errors a caller can branch on

Declare one sentinel per expected failure mode; the caller matches it with `errors.Is`, never
with message text. Return a typed error when the caller needs a field, recovered with
`errors.As`. Wrap with `%w` only where meaning is added, and only once. `[CRC]` `[EFF]`
```go
package catalog

import (
	"errors"
	"fmt"
)

// ErrNotFound is the sentinel callers branch on with errors.Is.
var ErrNotFound = errors.New("catalog: item not found")

// InvalidItemError carries the field that failed; errors.As reads it.
type InvalidItemError struct{ SKU, Field string }

func (e *InvalidItemError) Error() string {
	return fmt.Sprintf("catalog: item %s: invalid %s", e.SKU, e.Field)
}

// Add stores an item; every failure is a typed error a caller can match.
func Add(sku, name string) error {
	switch {
	case sku == "":
		return &InvalidItemError{SKU: sku, Field: "sku"}
	case name == "":
		return &InvalidItemError{SKU: sku, Field: "name"}
	}
	return nil
}

// Reason maps an error from Add onto a decision the caller can make.
func Reason(err error) string {
	var invalid *InvalidItemError
	switch {
	case errors.As(err, &invalid):
		return "fix the " + invalid.Field + " field"
	case errors.Is(err, ErrNotFound):
		return "item is missing"
	}
	return "unexpected failure"
}
```

`errors.As` takes a pointer to the variable holding the error type; anything else is a vet
error.
```go
var errs []error
if name == "" {
	errs = append(errs, fmt.Errorf("name is required"))
}
return errors.Join(errs...)

// one wrap, at the layer that adds meaning
if err := os.ReadFile(path); err != nil {
	return fmt.Errorf("load config %s: %w", path, err)
}
```

Independent failures are reported together with `errors.Join`; one wrap hides nothing. Wrapping
the same error at every level buries the sentinel. `[EFF]`

Go 1.20 allows several `%w` operands in one `fmt.Errorf`, producing one error with multiple
causes. Use it when a single failure genuinely has several causes; use `errors.Join` when the
failures are independent events.

`errors.As` matches the error's dynamic type exactly, so the type the caller matches must be the type that was wrapped. A type whose `Error()` method has a value receiver also makes `*T` an `error`; wrapping a `*T` then fails an `errors.As(err, &target)` whose `target` is a `T`. Implement `Error()` on the pointer receiver and match `*T`. Go 1.27's `printf` analyzer reports `fmt.Errorf("...: %w", p)` where `p` is `*E` and `E` itself implements `error`. `[CRC]` `[REL]`

Go 1.26 adds the generic form, which is type-safe and faster:
```go
if invalid, ok := errors.AsType[*InvalidItemError](err); ok {
	return "fix the " + invalid.Field + " field"
}
```
Use it when the module's `go` directive is 1.26 or newer; `go fix`'s `errorsastype` modernizer rewrites `errors.As` calls into it. `[REL]`

Error strings are lowercase, carry no trailing punctuation and no `failed to` prefix: `read config`, not `Failed to read config!`. Use `errors.New` when there is no formatting, `fmt.Errorf` only when there are verbs. `[CRC]` `[EFF]`

## What an error carries

An error crossing a package boundary carries the operation, the subject, the rejected value,
the limit, and the cause wrapped with `%w` — no secret. `[EFF]` `[UBER]`
```go
if spent+cost > limit {
	return fmt.Errorf("check quota for %s: spent %d + cost %d exceeds limit %d: %w",
		account, spent, cost, limit, ErrExhausted)
}
```

## Panic is not an error path

A library returns errors; `panic` is for a programmer error that cannot be recovered from, and it belongs at initialisation. `recover` lives at the process boundary — an HTTP middleware that logs the panic and answers 500 — never in the middle of a package. `[GOOG]` `[UBER]`

## Interfaces belong to the consumer

Declare an interface in the package that calls it, with only the methods that package calls:
the bigger the interface, the weaker the abstraction. Define one only when two implementations
exist or a consumer needs a fake. Accept an interface, return a concrete type; a constructor
never returns an interface. `[GOOG]` `[CRC]`
```go
// Ledger is this package's own view of a ledger.
type Ledger interface {
	Charge(ctx context.Context, account string, cents int64) error
}

// NewService accepts the interface and returns the concrete type.
func NewService(ledger Ledger) *Service { return &Service{ledger: ledger} }
```

## Pointer or value receiver

Take a pointer receiver when the method mutates the receiver or the type holds a mutex or
another field that must not be copied; take a value receiver for a small immutable value copied
freely. Never mix value and pointer receivers on one type: the type then has two method sets,
and copying a struct with a lock is a bug `go vet` reports as `copylocks`. `[CRC]` `[GOOG]`

| Use a pointer receiver | Use a value receiver |
|---|---|
| the method mutates the receiver | the method only reads it |
| the type holds a mutex or a non-copyable field | small, immutable, copied freely |

## Generics

Give a type parameter at least two real instantiations; one instantiation is an interface in disguise. Constrain it with `comparable` or `cmp.Ordered`. `[EFF]`

```go
func Sorted[T cmp.Ordered](in map[T]struct{}) []T {
	out := make([]T, 0, len(in))
	for v := range in {
		out = append(out, v)
	}
	slices.Sort(out)
	return out
}
```

**Generic methods (1.27)** let a method declare its own type parameters (`func (r *Rand) N[Int ~int | ~int64](n Int) Int`) where the receiver's type is fixed and only the argument varies. An interface method may not declare type parameters, and a generic method cannot implement an interface method — so this is for concrete types, not for polymorphism.

In hot code, pass the comparison, key, or hash as a `func` argument (`slices.SortFunc`/`slices.MaxFunc` pattern) instead of declaring a method on the type parameter: GC-shape dictionaries make a method call on a type parameter indirect per element even when the generic inlines. Keep the generic function small enough to inline (cost ≤80; check `-gcflags=-m=2`). Measured shapes, costs, and the pprof tell are in [diagnostics.md](diagnostics.md#generics-gc-shapes-and-dictionaries).

## Modern Go helpers

| Feature | Since | Use it for |
|---|---|---|
| `errors.Join` | 1.20 | combining failures into one error |
| `context.WithCancelCause`, `context.Cause` | 1.20 | attach a reason to a cancellation |
| `context.WithDeadlineCause`, `context.WithTimeoutCause` | 1.21 | attach a reason to a deadline |
| `slices`, `maps` | 1.21 | `slices.Sort`, `maps.Clone` instead of hand loops |
| `min`, `max` builtins | 1.21 | clamping without a helper |
| `log/slog` | 1.21 | structured logging with levels |
| `context.WithoutCancel`, `context.AfterFunc` | 1.21 | keep a request's values for work that outlives it; run cleanup on cancellation |
| `sync.OnceValue`, `sync.OnceFunc` | 1.21 | lazy init without a hand-rolled mutex |
| `http.ServeMux` method and wildcard patterns | 1.22 | `mux.HandleFunc("GET /items/{id}", …)`, no router |
| `for range n` | 1.22 | counting loops with no index variable |
| `iter` + the `slices`/`maps` iterators | 1.23 | `slices.Values`, `maps.All`, range-over-func pipelines |
| `unique` | 1.23 | intern repeated comparable values |
| `os.Root` | 1.24 | filesystem access confined to one directory |
| `testing.B.Loop` | 1.24 | benchmarks whose setup runs once |
| `crypto/rand.Text` | 1.24 | a random base32 string with at least 128 bits of entropy |
| `crypto/cipher.NewGCMWithRandomNonce` | 1.24 | AES-GCM with a prepended random nonce (2^32-message per-key limit) |
| `net/http.CrossOriginProtection` | 1.25 | built-in CSRF protection using `Sec-Fetch-Site`/`Origin` |
| `runtime.AddCleanup` | 1.24 | cleanup tied to an object's lifetime; preferred over `runtime.SetFinalizer` for new code |
| `crypto/hkdf` | 1.24 | HKDF key derivation |
| `crypto/mlkem`, `crypto/pbkdf2`, `crypto/sha3` | 1.24 | ML-KEM, PBKDF2, SHA-3 |
| `weak` | 1.24 | weak references for caches |
| `sync.WaitGroup.Go` | 1.25 | a fan-out barrier without the `Add`/`Done` pair |
| `crypto/hpke` | 1.26 | hybrid public-key encryption |
| `new(expr)` | 1.26 | initialise a pointer with an expression |
| `errors.AsType` | 1.26 | the generic, type-safe form of `errors.As` |
| `log/slog.NewMultiHandler` | 1.26 | fan out log records to several handlers |
| `testing/cryptotest.SetGlobalRandom` | 1.26 | deterministic crypto randomness in a test (seed, not a reader) |
| `encoding/json/v2`, `encoding/json/jsontext` | 1.27 | stricter JSON and faster decoding; `encoding/json` v1 stays supported |
| `crypto/mldsa` | 1.27 | post-quantum ML-DSA signatures |
| `uuid` | 1.27 | generate and parse UUIDs |
| `bytes.CutLast`, `strings.CutLast` | 1.27 | split around the last separator |
| `testing/synctest.Sleep` | 1.27 | sleep and `Wait` in one call inside a virtual-clock bubble |
| `net/http/httptest.NewTestServer` | 1.27 | in-memory HTTP server for `synctest` |
| generic methods | 1.27 | a method that declares its own type parameters |

Every row is gated by the module's `go` directive, not by the toolchain that happens to be installed: a module with `go 1.24` cannot use `wg.Go`, `errors.AsType` or `encoding/json/v2`, and `go vet`'s `stdversion` analyzer reports the mismatch (and `go test` runs `stdversion` by default since 1.27). `[REL]` `[CRC]`

When raising the `go` directive or toolchain, run `go fix -diff ./...` from a clean tree and review the patch: Go 1.26's rewritten `go fix` hosts the modernizers (`minmax`, `rangeint`, `stringscut`, `newexpr`, `waitgroupgo`, …), and a fixer fires only in a file whose module/build-tag floor permits the feature. `go tool fix help` lists analyzers; 1.27 adds `atomictypes`, `embedlit`, `slicesbackward`, `unsafefuncs`, renames `waitgroup` to `waitgroupgo`, and drops `fmtappendf`. `//go:fix inline` (1.26) on a deprecated forwarding function, type, or constant migrates callers at their next `go fix` — a source-level API migration, distinct from compiler inlining. Run it once per GOOS/GOARCH when platform files matter. `[BLOG]` `[REL]`

`runtime/secret` (Go 1.26) is still an experiment in Go 1.27, not a stable package: it exists only with `GOEXPERIMENT=runtimesecret` on linux/amd64 and linux/arm64, and `go list std` does not show it. Go 1.27 makes goroutines started in secret mode inherit secret mode.

Map iteration order is unspecified, so sort the keys before comparing or persisting anything
derived from a map. Build a string once and read it many times with `strings.Builder` behind a
`sync.Once`. `[EFF]` `[UBER]` `[DOC]`
```go
names := slices.Sorted(maps.Keys(counts))
v := min(max(v, lo), hi)

var b strings.Builder
b.Grow(8 * len(parts))
b.WriteString(strings.Join(parts, "."))
```

Confine filesystem access to one directory with `os.Root`: it rejects `..` and a symlink that
points out. `[DOC]`
```go
root, err := os.OpenRoot(dir)
if err != nil {
	return err
}
defer root.Close()
f, err := root.Open(name)
```

## Constructors, options and the zero value

- **`New` returns a concrete type**, validates what it can, and returns an error only for a real failure. It never returns an interface.
- **Defaults live next to the fields they fill**, and the caller's options override them afterwards; a default documented in prose but absent from the code is a bug.
- **Functional options** when most callers set one or two knobs; a config struct when every field is required. Do not mix both for the same type.

```go
type Option func(*Server)

func WithTimeout(d time.Duration) Option { return func(s *Server) { s.timeout = d } }

func NewServer(log *slog.Logger, addr string, opts ...Option) (*Server, error) {
	if addr == "" {
		return nil, errors.New("httpapi: empty address")
	}
	s := &Server{log: log, addr: addr, timeout: 30 * time.Second}
	for _, opt := range opts {
		opt(s)
	}
	return s, nil
}
```

- **A usable zero value is the exception, not the rule:** `bytes.Buffer`, `sync.Mutex`, and a struct whose fields are all optional work untouched; anything holding a channel, a map, or a dependency needs `New`.
- **An option never returns an error.** Validate in `New` before applying options, so a failure cannot leave half-built state.

## Module floor and dependency policy

`go mod init` writes the calling toolchain's full version (e.g. `go 1.27.5`; Go 1.26.0 temporarily wrote `go 1.(N-1).0`, reverted in 1.26.1). Set the floor explicitly with `go mod edit -go=1.24` (or `go get go@1.24.0`) when the module must build on an older release; the line gates every stdlib symbol, and `go test` fails on a newer one via `stdversion`. `[REL]`

Standard library first; every third-party module is an audit surface. Pick one test-double library per repository — `go.uber.org/mock` or `testify` — and say which. `[GOOG]`


## Module, package, repository

Three different nouns; conflating them is the usual source of a bad layout. `[MOD]` `[GOOG]`

- A **repository** is one Git history.
- A **module** is the unit of versioning, dependency resolution and release — one `go.mod`.
- A **package** is the unit of compilation and import — one directory.

A repository can hold one module (common for services) or several (a library plus a CLI, or a monorepo of independently released modules). A package never spans directories, and an import path is the module path plus the directory.

## Layout

```text
repo/
├── go.mod                  # module example.com/app
├── go.sum
├── cmd/
│   └── server/main.go      # one main package per binary: flags, wiring, run
├── internal/               # importable only within this module
│   ├── catalog/            # domain: types, rules, ports; no I/O
│   ├── storage/            # adapter: SQL, implements catalog ports
│   └── httpapi/            # adapter: handlers, middleware
├── configs/                # example config, not secrets
├── migrations/             # ordered SQL, applied by the migrator
└── tools/                  # build-tag-guarded tool deps (`go tool`), if needed
```

| Location | Rule | Why |
|---|---|---|
| `cmd/<binary>/` | `main` only: parse flags, build dependencies, run, shut down | Keeps wiring out of the domain and makes the binary obvious |
| `internal/…` | everything not meant for outside importers | The compiler enforces "not public API" |
| `pkg/…` | only when an outside module must import it | Otherwise it is a name that promises stability you did not intend |
| `migrations/` | forward-only, numbered, never edited after merge | A rewritten migration is a divergence between environments |

Flat is better than nested: `internal/catalog`, not `internal/domain/entities/catalog`. A package should be found by guessing its name, and a new engineer should read the layout once.

## Dependency direction

One rule keeps a service testable: **the domain does not know how it is stored, served, or logged.** `[GOOG]` `[UBER]`

```text
cmd/server  ──▶  httpapi ──▶ catalog ◀── storage
                   │            ▲
                   └── adapters implement interfaces declared by catalog
```

- The **domain** package imports only the standard library and small pure dependencies (`cmp`, `slices`). It declares the interfaces it needs (`Store`, `Clock`, `Publisher`) in terms of its own types.
- **Adapters** import the domain; the domain never imports an adapter. An import cycle here is the compiler telling you an interface belongs at the consumer.
- **`main`** constructs the concrete adapter and passes it in. No package looks up a dependency from a global registry.

A handler that imports `database/sql` directly has fused transport and storage: the SQL cannot be tested without a server, and a second transport (gRPC) duplicates the query. Put the interface in the domain and the driver in the adapter.

## Package boundaries

- **One purpose, named after it.** `catalog` sells items; `catalogutil` exists because the boundary was wrong.
- **Avoid `util`, `common`, `helpers`, `models`, `base`.** They become the dependency every package imports and nobody owns. A function belongs with the data it operates on (`user.go` in `user`), not in a grab bag.
- **Size by export surface, not line count.** A 2000-line package with five exported functions is often one cohesive algorithm; a 150-line package exporting fifteen unrelated helpers is already two packages.
- **Exported API is the contract.** Keep constructors narrow (`New(opts...)`), expose what callers use, and keep the rest unexported. Adding to a package's exported set is cheap; removing is a breaking change.
- **No package-level mutable state.** Package variables are fine for sentinels, compiled regexes, and `sync.Once`-guarded caches; anything else is a hidden singleton that tests cannot isolate.

## `init()` discipline

`init` runs before `main`, cannot return an error, cannot be tested in isolation, and its order between packages is only partially specified. `[CRC]`

- Allowed: registering a driver (`database/sql`), a `flag` in `main`'s own package, or an `encoding/gob` type — pure registrations.
- Forbidden: reading config, opening a connection, starting a goroutine, calling `os.Exit`, parsing `os.Args`.
- If a package needs setup, expose `New`/`Open` and let `main` call it; an error from `init` becomes a panic or a silent misconfiguration.

## Wiring in `main`

```go
func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "fatal:", err)
		os.Exit(1)
	}
}

func run() error {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	cfg, err := config.Load() // parse + validate once; no globals
	if err != nil {
		return err
	}
	db, err := storage.Open(ctx, cfg.DatabaseURL)
	if err != nil {
		return err
	}
	defer db.Close()

	app := catalog.NewService(storage.NewCatalog(db), clock.System{})
	srv := httpapi.NewServer(app, cfg.HTTP)

	return serve(ctx, srv) // listen, then shut down on ctx.Done()
}
```

- **`run() error` plus a thin `main`** makes the whole startup path testable and every failure path a returned error instead of a panic.
- **Constructors take what they need**, not a container: `NewService(store, clock)` beats `NewService(deps)` where `deps` is a struct of interface fields. A dependency struct is a service locator in disguise; it hides what the package actually uses.
- **No global logger, config, or DB handle.** Pass them in; a package that reads a global cannot be tested in parallel.

## Multiple modules and `go.work`

Splitting one repository into several modules buys independent versioning and release cadence, and costs a second dependency graph to keep aligned.

- **Split when** a library is consumed by other repositories on its own schedule, or one module's build dominates CI. **Do not split** a service into `api`, `domain`, `storage` modules — that adds `replace` directives and version skew for no release benefit.
- **`go.work`** ties local modules together during development: `go work init ./app ./lib`. Do not commit `go.work` by default — it can override a developer's parent workspace and make CI select the wrong dependency versions; commit it only when all workspace modules are developed exclusively together. Never let a `go.work` reach a release build (`GOWORK=off` in CI and the release pipeline). Run `go work sync` after a dependency bump, or the workspace's `go.sum` drifts from the modules it covers.
- **`replace` directives** belong in `go.work`, not in a released `go.mod` pointing at a local path. A `replace` to `../lib` makes the module unbuildable for anyone else.
- **`go.work.sum`** must be committed alongside `go.work`, or the build resolves different hashes.

## Configuration

- Parse once at the edge (`main` or a `config` package), into a struct with explicit fields; validate every field there and fail fast with the field name.
- Prefer explicit env vars over a config framework; standard library `os.Getenv` plus a small parse is enough for a service, and it keeps secrets out of a file the image ships.
- A config value with a default must have that default written next to the parse, not in documentation.
- Never read the environment from a library package: pass the parsed struct in. That is what makes the package testable without `t.Setenv` and parallel-safe.

## Build tags and platform files

Use file suffixes (`foo_linux.go`, `foo_windows.go`) for platform variants; use a build tag for a capability, not a platform: `//go:build integration` for the slow suite, `//go:build tools` for the tool-dependency file. `[DOC]`

A tag at the top of a file must be followed by a blank line; a misplaced `//go:build` is silently ignored and the file compiles when it should not. `gofmt` moves it into place, and `go vet` fails when the constraint is malformed.

## Documentation

- `doc.go` for a package whose purpose needs more than the package comment's first sentence.
- The package comment (`// Package catalog …`) is the package's front page in `go doc`; keep it to what the package is for and what it does not do.

## Sources

| Tag | Source |
|---|---|
| `[CRC]` | Go Code Review Comments — https://go.dev/wiki/CodeReviewComments |
| `[DOC]` | Standard library docs — https://pkg.go.dev/ |
| `[EFF]` | Effective Go — https://go.dev/doc/effective_go |
| `[GOOG]` | Google Go Style Guide — https://google.github.io/styleguide/go/ |
| `[MOD]` | Go Modules Reference — https://go.dev/ref/mod |
| `[REL]` | Go release notes — https://go.dev/doc/devel/release |
| `[UBER]` | Uber Go Style Guide — https://github.com/uber-go/guide/blob/master/style.md |
| `[BLOG]` | The Go Blog (`go fix`, `//go:fix inline`) — https://go.dev/blog/ |
