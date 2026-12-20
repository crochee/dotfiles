---
name: golang-dev
description: "Produces Go that survives review and scale: documented APIs, branchable errors, leak-free concurrency, hardened services, fast hot paths, and gates that catch what the compiler cannot. Use when writing or reviewing Go; laying out modules and packages; debugging goroutines, races or leaks with pprof; building HTTP/gRPC/SQL services (chi, gin, connect, sqlc); writing table-driven, fuzz or LLM replay tests; or wiring CI and release images. Not for shell or CI work with no Go source, another language's toolchain, CRD/reconcile semantics (k8s-operator), or a Go toolchain upgrade. 中文：写/审 Go、模块设计、并发与竞态、HTTP/gRPC/SQL 服务、测试与 fuzz、性能与 GC、安全、CI 与发布。"
license: MIT
metadata:
  version: "2.5.0"
---

# Go Development

Produces Go that survives review and scale: an exported API documented at the symbol, errors a caller can branch on, goroutines that cannot leak, a service that cannot be held open by one slow client, and a release that reproduces from `go.mod`.

Go trades compile-time proof for simplicity. `nil` dereferences, data races, ignored errors, lost cancellations, and wrong authorization all compile. **The gates replace the type system**: `go vet` + a curated linter + `-race` + `-shuffle` + fuzz corpus + per-package coverage are what make the implicit explicit, so treat them as part of the language rather than as optional tooling.

Covers Go 1.24 through 1.27 (currently supported releases are 1.27.x and 1.26.x; 1.24/1.25 are EOL; 1.28 is in RC). Gate every version-specific API on the module's `go` directive, not the installed toolchain: since Go 1.27, `go test` runs the `stdversion` vet check by default and fails a symbol newer than the module's floor.

## When to Use

- Implementing, reviewing, refactoring, or modernizing Go code.
- Designing a package boundary, module layout, or the exported API of a library.
- Writing concurrency: `errgroup`, `WaitGroup`, channels, `context`, cancellation, leak diagnosis.
- Building HTTP, gRPC/Connect, queue consumers, or the SQL layer behind them.
- Choosing a test layer per risk: table-driven, fuzz, integration with build tags, contract, load/soak.
- Optimizing a hot path, an allocation profile, or GC behaviour.
- Hardening a trust boundary: input caps, secrets, authn/authz, TLS, SSRF, path traversal.
- Shipping: static build, distroless image, compatibility matrix, canary, rollback, SBOM.
- Auditing `unsafe`, cgo, `//go:linkname`, or reflection — the boundary where the runtime's own checks stop.

Not for: shell or YAML editing with no Go source, another language's toolchain, CRD/reconcile semantics, or a Go toolchain upgrade.

## Workflow

1. **Establish the floor.** Read `go.mod` (`go` directive, module path), `go.work`, `cmd/`+`internal/` layout, and the CI gate. Decide the oldest supported Go version; every decision below is gated on it. *Exit:* floor, layout, and the repo's gate commands are stated. → [design.md](references/design.md)
2. **Fix the package and API surface.** Write the `Symbol | Signature | Purpose` table before code: constructor, zero value, receiver kind, interface ownership, error contract. *Exit:* every exported identifier added or changed has a documented signature and a named owner. → [design.md](references/design.md)
3. **Name the risk, then write the failing test.** Table-driven for logic, fuzz for any parser, `-race` for anything concurrent, build-tagged integration for I/O, and a contract test at a cross-team boundary. *Exit:* the new test fails for the reason expected, and its owning layer is written down. → [testing.md](references/testing.md)
4. **Implement along the runtime boundary.** Derive and cancel a context at the entry point; give every goroutine an owner and a stop condition; make the server's four timeouts and shutdown path explicit; keep I/O out of the domain package. *Exit:* no goroutine without a stop, no context in a struct, no blocking call inside a lock. → [runtime.md](references/runtime.md), [services.md](references/services.md)
5. **Harden what faces the network.** Body and depth limits, authz checked per object, secrets from the environment and never logged, tokens from `crypto/rand`, outbound calls bounded. *Exit:* each negative path has a test (401/403/404/413/429). → [security.md](references/security.md)
6. **Measure before optimizing.** Profile with pprof before touching code (`-sample_index=alloc_space` when GC CPU is high); read counters when wall time is noisy; set `GOMEMLIMIT`; verify with `benchstat` rather than one run. *Exit:* the profile excerpt and the before/after `benchstat` are quoted. → [diagnostics.md](references/diagnostics.md)
7. **Ship through the rails.** Static build, distroless non-root image, module and vulnerability gates, compatibility matrix, then smoke → canary → SLO-gated shift with a drilled rollback. *Exit:* the gate output is quoted, the previous digest is pinned, and a rollback was exercised. → [delivery.md](references/delivery.md)

## Quick Decisions

| Concurrency need | Choice |
|---|---|
| Fan-out where the first failure cancels the rest | `errgroup.WithContext` + `g.SetLimit(n)` |
| Fan-out that cannot fail | `sync.WaitGroup` (Go 1.25+: `wg.Go`) |
| Streaming or bounding a producer | channels, buffered to the burst you accept |
| One counter or flag | `sync/atomic` (`atomic.Int64`, not a mutex) |
| Shared map read by many | `sync.RWMutex`; `sync.Map` only for disjoint per-key ownership |
| One result, one caller | a function call, not a channel |
| Deduplicating concurrent identical work | `singleflight.Group` |
| Repeating work at an interval | `time.Ticker` + `ctx.Done()`, never `time.Sleep` in a loop |

| Error contract | Choice |
|---|---|
| Caller branches on a failure mode | sentinel `var ErrX = errors.New("pkg: …")` + `errors.Is` |
| Caller needs fields from the error | typed error + `errors.As` (Go 1.26+: `errors.AsType[T]`) |
| Several independent failures | `errors.Join` |
| Boundary that adds context | one `%w`, at that boundary only |
| Library code | return the error; never `panic` |
| Process boundary | `recover` in one middleware; log the stack, answer 500, count it |

| Test layer (see [testing.md](references/testing.md#the-decision-table-risk-to-layer)) | When |
|---|---|
| Table-driven unit | default for every pure function and state machine |
| Fuzz seed corpus | every parser, decoder, and protocol frame |
| `-race` + `t.Parallel` | anything that starts a goroutine or shares state |
| Build-tagged integration | real DB, queue, or container (`//go:build integration`) |
| Contract | any cross-team or cross-service boundary |
| Load / soak | any SLO, against a deployed target |
| Browser E2E | only when the deliverable is a web UI (≤5 journeys) |

| HTTP surface | Choice |
|---|---|
| Router | `http.ServeMux` patterns (1.22+); no third-party router until a measured need |
| Timeouts | all four fields on `http.Server`, never `ListenAndServe` |
| Shutdown | `signal.NotifyContext` → `srv.Shutdown(ctx)` with a deadline < the pod's grace period |
| Middleware | `func(http.Handler) http.Handler`; wrappers implement `Unwrap()` |
| gRPC / Connect | Connect for new services (HTTP/1.1+2, `net/http` native); interceptors for auth, deadlines, recovery |
| Body and header limits | `http.MaxBytesReader` plus `Server.MaxHeaderBytes`/`MaxHeaderValueCount`; check `Content-Length`, map `*http.MaxBytesError` to 413; depth/count caps in the decoder |

| Performance hot spot | Choice |
|---|---|
| Allocating in a hot loop | heap profile with `-sample_index=alloc_space`, `-gcflags=-m`; sub-slice/`Cut`, `Builder.Grow`, preallocate; small slices may already stack-allocate |
| Generics in a hot loop | pass compare/key/hash as a `func` argument (inlineable), not a method constraint; `go.shape` + method frame in pprof is the tell |
| Sorting structs | `slices.SortFunc`, never `sort.Slice` (reflection swaps, 1.5–1.7× slower) |
| Sharded per-goroutine counters | accumulate locally, or pad to the platform cache line (64 B x86, 128 B Apple Silicon) |
| JSON on 1.27 | v1 unmarshal faster; benchmark marshal with/without `GOEXPERIMENT=nojsonv2`; `encoding/json/v2` for strict decode |
| CPU-bound service | keep hot paths inlineable; ship `default.pgo` from a ≥30 s production profile, confirmed with counters |

## Output Contract

| Deliverable | Must contain |
|---|---|
| Source | Changed files at final paths; a doc comment on every exported identifier, starting with its name. |
| API table | `Symbol \| Signature \| Purpose`, one row per exported identifier added or changed, signature copied from source. |
| Tests | The failing-before/passing-after output, the owning layer named, and the race/fuzz command that covers it. |
| Command output | Quoted output of the Verification Checklist for the current tier. |
| Service wiring | The server's four timeouts, the shutdown deadline, the pool bounds, and the context entry point. |

## Guardrails

- **No discarded error** — `_ = f()` only with a comment saying why the failure is safe; `errcheck` enforces the rest. `[LINT]`
- **No `context.Context` in a struct field, no `nil` context** — first parameter, named `ctx`, never stored. `[CRC]`
- **No goroutine without an owner and a stop condition** — `ctx.Done()`, a closed channel, or a bounded `WaitGroup`; a request's goroutine never outlives the request. `[UBER]`
- **No blocking call while holding a lock** — network, channel send, or `ctx` wait; copy out, unlock, work. `[LINT]`
- **No `panic` in library code** — one `recover` at the process boundary; `http.Server` and queue consumers are boundaries. `[GOOG]`
- **Errors are matched by type or sentinel, never by message text** — and wrapped once, at the layer that adds meaning. `[CRC]`
- **Interfaces belong to the consumer, 1–3 methods, no constructor returns an interface** — accept an interface, return a concrete type. `[GOOG]`
- **`http.Server` sets `ReadHeaderTimeout`, `ReadTimeout`, `WriteTimeout`, `IdleTimeout`** — a zero is an intentional decision, not a default. `[SEC]`
- **Every input has a size limit** — body, JSON depth, decompressed bytes, query count, uploaded file; an unbounded read is a DoS. `[ASVS]`
- **Secrets and tokens come from `crypto/rand` and the environment** — never `math/rand`, never a literal, never a log line. `[SEC]`
- **`go.mod`'s `go` directive gates every stdlib symbol** — `stdversion` fails the build on a newer symbol; `go fix` modernizes only up to that floor. `[REL]`
- **`unsafe` lives behind one safe wrapper** — every pointer conversion states its invariant, `checkptr` is clean under `-race`, and `//go:linkname` is absent. `[CGO]`
- **No new dependency without a named reason and a pinned version** — standard library first; every module is an audit surface. `[MOD]`

## Review Mode

| Check | How to verify | Source |
|---|---|---|
| Exported symbols documented, names Go-shaped | `go list ./... \| xargs -n1 go doc -all`, `revive` doc rules | `[CRC]` |
| Errors are sentinels/types, wrapped once | grep `%w`, `errors.Is/As`, `Err` declarations | `[CRC]` |
| No discarded error | `golangci-lint run` (`errcheck`) | `[LINT]` |
| No context in a struct, no `nil` context | grep `context.Context` in type definitions; `containedctx` | `[LINT]` |
| Every goroutine has a stop path | `go test -race` + `goleak.VerifyTestMain` | `[UBER]` |
| No lock held across I/O | inspect `Lock()` scopes; `golangci-lint` (`copylocks`, `contextcheck`) | `[LINT]` |
| Server timeouts and shutdown present | grep `http.Server{`; run the SIGTERM path | `[SEC]` |
| Body, header, depth, and count caps on every input | grep `MaxBytesReader`, `MaxHeaderBytes`, `MaxHeaderValueCount`, decoder limits | `[ASVS]` |
| Authz checked per object, not per route | read the query: `WHERE tenant_id = $1`; negative tests for 401/403/404 | `[ASVS]` |
| Secrets not logged, tokens from `crypto/rand` | grep `rand.` and log fields; redaction test | `[SEC]` |
| Accept interfaces, return structs | `grep -rn "func New.*) [A-Z][a-zA-Z]* interface"` | `[GOOG]` |
| No wall-clock sleeps in tests | grep `time.Sleep` in `*_test.go`; `synctest` where time matters | `[UBER]` |
| `unsafe`/cgo boundary sound | A comment per conversion names its invariant; `go test -race` (checkptr on); every `C.CString` freed; no Go pointer retained by C | `[CGO]` |
| Race detector clean, including `t.Parallel` | `go test -race -shuffle=on -count=1 ./...` | `[DOC]` |
| Hot path measured, not guessed | profile excerpt + `benchstat`; `-sample_index=alloc_space` when GC CPU is high; counters when wall time is noisy | `[BLOG]` |
| Hot generic code inlineable, func-keyed | pprof shows no method frame under a `go.shape` function; `-gcflags=-m=2` shows inline costs; `go tool nm` lists shapes | `[BLOG]` |
| JSON on 1.27 checked | bench marshal with/without `GOEXPERIMENT=nojsonv2`; error assertions use types, not strings | `[REL]` |
| `go.mod` tidy, `go.sum` committed, floor respected | `go mod tidy -diff`, `go vet ./...` (`stdversion`) | `[MOD]` |
| No reachable vulnerability | `govulncheck ./...` | `[GOVULN]` |
| Test tiers honest | no integration test without a build tag; no slow tier in the PR gate | `[TEST]` |

## References

| File | Load when |
|---|---|
| [references/design.md](references/design.md) | **APIs, packages, modules, wiring:** naming/doc comments, error design, receivers, interface ownership, generics/generic methods, hot-generic `func` keys, constructors/options/zero value, modern stdlib helpers, `go fix` modernizers/`//go:fix inline`, repository/module layout, `internal/`/`cmd/`, `go.work`, dependency direction, package size, `init()` discipline, `main()` wiring, configuration, build tags. (Logging/metrics/tracing are in `diagnostics.md`.) |
| [references/runtime.md](references/runtime.md) | **Concurrency and unsafe boundaries:** primitive choice, context rules, `errgroup`, `WaitGroup.Go`, channel ownership, `sync`/atomic, leak detection (`goleak`, `goroutineleak`), timers, `GOMAXPROCS`, `singleflight`, shutdown ordering, atomics memory model; `unsafe.Pointer` aliasing lifetime, `checkptr`, reflection, JSON v1/v2 performance and migration, cgo pointer rules/`cgo.Handle`/`Pinner`, `C.CString` lifetime, `//go:linkname` ban, plugins, `-race`/ASan verification. |
| [references/services.md](references/services.md) | **Servers and data:** HTTP timeouts/shutdown, routing/middleware, headers/body limits, gRPC/Connect, queue consumers, client resilience, health, TLS; driver choice (`pgx`/`sqlc`), pool sizing, contexts/`statement_timeout`, transactions/isolation/retries, idempotency, outbox, scalable queries, migrations, cache races, data-layer testing. |
| [references/diagnostics.md](references/diagnostics.md) | **Performance and observability:** pprof CPU/heap/block/mutex (`alloc_space` vs `inuse_space`), allocations/escape analysis, 1.25–1.27 compiler stack allocation and size-specialized malloc, generics GC-shape dictionaries, false sharing/cache lines, `GOMEMLIMIT`/`GOGC`, `sync.Pool`, batching, `strings`/`[]byte`/`slices.SortFunc`, `benchstat`/counters, `go tool trace`, PGO profile recipe, SIMD, compression defaults; `slog`/redaction, OTel traces/metrics, RED/saturation, label cardinality, SLOs/burn-rate alerts, pprof safety, shutdown/flush, synthetic probes. |
| [references/security.md](references/security.md) | Trust boundaries, input caps, `os.Root` path safety, secrets and rotation, authn/authz (JWT/session, object-level), password hashing, crypto choices, TLS/PQC, CORS/CSRF, SSRF, template/SQL/shell injection, audit surface. |
| [references/delivery.md](references/delivery.md) | **Build, CI, supply chain, release:** static build/ldflags, distroless image, compatibility matrix, CI gates/actions, smoke/canary/rollback, module graph/proxy/vendor, `govulncheck`, `gosec`, linter config, licences, version cooldowns, SBOM/signing/SLSA provenance, `go:generate`/tool pinning, incident response, version milestones. |
| [references/testing.md](references/testing.md) | **The strategy spine:** risk→layer decision table, table-driven tests, `-race`/`-shuffle`, fuzz and seed corpus, `synctest`, `goleak`, build-tagged integration, `testcontainers-go`, contract (`pact-go`), third-party API stubs (`httptest`), scheduled drift probes, LLM replay with invariant assertions, benchmarks/`benchstat`, mutation with `mutator`, per-package coverage, CI tiers, smoke and UAT. |

## Verification Checklist

Every change:

- [ ] `gofmt -l .` (or `gofumpt -l .`) is empty; `go vet ./...` passes.
- [ ] `golangci-lint run` reports nothing new; every new disable carries a reason.
- [ ] `go test -race -shuffle=on -count=1 ./...` passes, and the new test fails when the change is reverted.
- [ ] Parser or decoder boundaries have a fuzz target whose seed corpus is committed.
- [ ] `go mod tidy -diff` is empty; no new dependency without a stated reason.
- [ ] `govulncheck ./...` reports no reachable vulnerability.
- [ ] An LLM integration replays a committed tape offline, with the provider host unreachable, and asserts the schema plus the business invariants; never the prose. `[LLM]`
- [ ] Every new `unsafe` conversion states its invariant and passes `go test -race` (checkptr) — or the change adds none.

Before a release:

- [ ] Integration suite (`-tags integration`) and the compatibility matrix are green.
- [ ] `CGO_ENABLED=0` build runs in the target image as non-root, with `GOMEMLIMIT` set.
- [ ] Smoke gate passed on the canary, traffic shifted behind SLO gates, previous digest pinned.
- [ ] Rollback drilled in staging; each paging alert proven by an injected fault.

## Sources

| Tag | Source |
|---|---|
| `[CRC]` | Go Code Review Comments — https://go.dev/wiki/CodeReviewComments |
| `[GOOG]` | Google Go Style Guide — https://google.github.io/styleguide/go/ |
| `[UBER]` | Uber Go Style Guide — https://github.com/uber-go/guide/blob/master/style.md |
| `[EFF]` | Effective Go — https://go.dev/doc/effective_go |
| `[DOC]` | Standard library docs — https://pkg.go.dev/ |
| `[REL]` | Go release notes — https://go.dev/doc/devel/release |
| `[MOD]` | Go Modules Reference — https://go.dev/ref/mod |
| `[LINT]` | golangci-lint — https://golangci-lint.run/ |
| `[SEC]` | Go Security Best Practices — https://go.dev/doc/security/best-practices |
| `[PROF]` | Go Diagnostics (pprof, trace, GC guide) — https://go.dev/doc/diagnostics |
| `[TEST]` | `testing` package and `go test` docs — https://pkg.go.dev/testing |
| `[CGO]` | cgo documentation (`cmd/cgo`) — https://pkg.go.dev/cmd/cgo |
| `[GOVULN]` | govulncheck — https://go.dev/doc/security/vuln/ |
| `[SRE]` | Google SRE Workbook: SLOs and burn-rate alerting — https://sre.google/workbook/alerting-on-slos/ |
| `[ASVS]` | OWASP Application Security Verification Standard — https://owasp.org/www-project-application-security-verification-standard/ |
| `[OWASP]` | OWASP Password Storage Cheat Sheet — https://cheatsheetseries.owasp.org/cheatsheets/Password_Storage_Cheat_Sheet.html |
| `[PGX]` | pgx documentation — https://pkg.go.dev/github.com/jackc/pgx/v5 |
| `[PGC]` | PostgreSQL documentation — https://www.postgresql.org/docs/current/ |
| `[GC]` | A Guide to the Go Garbage Collector — https://go.dev/doc/gc-guide |
| `[PGO]` | Profile-guided optimization — https://go.dev/doc/pgo |
| `[BLOG]` | The Go Blog — https://go.dev/blog/ |
| `[SLSA]` | SLSA supply-chain levels — https://slsa.dev/ |
| `[LLM]` | `httptape` (HTTP/SSE record-replay) — https://httptape.dev · `mockllm` (OpenAI/Anthropic wire formats) — https://github.com/kagent-dev/mockllm |
