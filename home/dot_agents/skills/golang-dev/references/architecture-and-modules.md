**Load this reference when:** laying out a repository or module, deciding where a package boundary goes, wiring dependencies in `main`, managing a `go.work` checkout, or fixing an import cycle.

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
- **`go.work`** ties local modules together during development: `go work init ./app ./lib`. Commit it for a monorepo checkout so everyone builds the same way; never let a `go.work` reach a release build (`GOWORK=off` in the release pipeline). Run `go work sync` after a dependency bump, or the workspace's `go.sum` drifts from the modules it covers.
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
- Every exported identifier starts its doc comment with its name — `go doc` and linters both depend on it.

## Sources

| Tag | Source |
|---|---|
| `[CRC]` | Go Code Review Comments — https://go.dev/wiki/CodeReviewComments |
| `[DOC]` | Standard library and `go` command docs — https://pkg.go.dev/ |
| `[GOOG]` | Google Go Style Guide (decisions, best practices) — https://google.github.io/styleguide/go/ |
| `[MOD]` | Go Modules Reference — https://go.dev/ref/mod |
| `[UBER]` | Uber Go Style Guide — https://github.com/uber-go/guide/blob/master/style.md |
