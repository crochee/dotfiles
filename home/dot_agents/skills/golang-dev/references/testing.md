**Load this reference when:** choosing which test layer a risk needs, writing table-driven or fuzz tests, running integration tests behind build tags, testing time and concurrency, wiring coverage/mutation/benchmarks into CI, or deciding what runs in which tier.

## Contents

- [Testing strategy: confidence per risk](#testing-strategy-confidence-per-risk)
- [Layer 0: the compiler and the free gates](#layer-0-the-compiler-and-the-free-gates)
- [The decision table: risk to layer](#the-decision-table-risk-to-layer)
- [What not to test](#what-not-to-test)
- [Table-driven tests: the default form](#table-driven-tests-the-default-form)
- [Waiting, time and leaks](#waiting-time-and-leaks)
- [Fuzzing: the seed corpus is the regression suite](#fuzzing-the-seed-corpus-is-the-regression-suite)
- [Integration tests behind build tags](#integration-tests-behind-build-tags)
- [Contract testing](#contract-testing)
- [External APIs you cannot run](#external-apis-you-cannot-run)
- [LLM APIs: non-deterministic output](#llm-apis-non-deterministic-output)
- [Test doubles: hand-written fakes first](#test-doubles-hand-written-fakes-first)
- [Benchmarks and performance tests](#benchmarks-and-performance-tests)
- [Testing the tests: mutation and per-package coverage](#testing-the-tests-mutation-and-per-package-coverage)
- [Race discipline](#race-discipline)
- [End to end: protocol first, browser only for a UI](#end-to-end-protocol-first-browser-only-for-a-ui)
- [CI tiers: what runs when](#ci-tiers-what-runs-when)
- [Smoke, regression and the flaky policy](#smoke-regression-and-the-flaky-policy)
- [Acceptance, UAT and the process blind spots](#acceptance-uat-and-the-process-blind-spots)
- [Command reference](#command-reference)

## Testing strategy: confidence per risk

Go's compiler proves far less than Rust's. `nil` dereferences, data races, ignored errors, lost cancellations and wrong authorization all compile cleanly, so the test budget cannot be spent the way a Rust project spends it: Go needs **breadth plus discipline**, not a smaller suite.

Two rules keep the budget honest:

- **Each risk gets exactly one owning layer.** If a risk is not in [the decision table](#the-decision-table-risk-to-layer), no test covers it — say so in the change description.
- **Every test names the failure it catches.** A test that cannot name the bug it would catch is deleted or rewritten; mutation testing audits that claim at the suite level.

The tools are the standard library plus a small, deliberate set: `testing`, `testing/synctest`, `go test -race`, native fuzzing, build tags, `testcontainers-go`, `pact-go`, `go.uber.org/mock` only where a fake cannot work, `benchstat`, and a mutation runner. Every added framework is a repository-wide decision, not a per-file one.

## Layer 0: the compiler and the free gates

| Gate | Catches | Command |
|---|---|---|
| Type checker, `go build` | Type errors, unused imports, missing returns | `go build ./...` |
| `go vet` | `printf`, `copylocks`, `lostcancel`, `loopclosure`, `waitgroup`, `hostport`, `stdversion`, `unusedresult` | `go vet ./...` |
| `gofmt`/`gofumpt` | Formatting drift and review noise | `gofmt -l .` |
| `golangci-lint` (curated) | `errcheck`, `staticcheck`, `govet`, `ineffassign`, `bodyclose`, `noctx`, `errorlint`, `gosec`, `revive` | `golangci-lint run` |
| `stdversion` (via `go test`) | A stdlib symbol newer than the module's `go` directive | `go test ./...` |
| `govulncheck` | Reachable CVEs, with the call path | `govulncheck ./...` |
| `go mod tidy -diff` | Untidy `go.mod`/`go.sum` | `go mod tidy -diff` |

`go test` runs only a high-confidence subset of vet checks (`atomic`, `bools`, `buildtag`, `directive`, `errorsas`, `ifaceassert`, `nilfunc`, `printf`, `stdversion`, `stringintconv`, `tests`); `copylocks`, `lostcancel`, `loopclosure`, `hostport`, `waitgroup`, and `unusedresult` require `go vet ./...`. Run both.

## The decision table: risk to layer

| Coverage area | Layer and tool | Write it when | Confidence bought |
|---|---|---|---|
| **Static** | `go vet`, curated `golangci-lint`, `govulncheck` | Always, every PR | Lint, dead code, misuse, reachable CVEs |
| **Unit** | `testing` + table-driven + `t.Run`/`t.Parallel` | Always — the default form | Local behaviour, boundaries, branches |
| **Property / invariant** | table + randomized inputs; `testing/quick` only for simple types | Parsers, encoders, state machines | Invariants over inputs no case list imagined |
| **Fuzz** | native `F.Fuzz` + committed corpus | Every parser, decoder, protocol frame | Panics and hangs on adversarial input |
| **Concurrency** | `-race`, `t.Parallel`, `synctest`, `goleak` | Anything starting a goroutine | Races, leaked goroutines, wrong time logic |
| **Integration** | `//go:build integration` + `testcontainers-go`/Compose | Real DB, queue, cache, or container wiring | SQL, transactions, driver behaviour, serialization |
| **Contract** | `pact-go` (V2/V4), or protobuf/OpenAPI diff | Every cross-team boundary | Provider never silently breaks a consumer |
| **External API (no sandbox)** | `httptest.Server` stub + a build-tagged probe on cron | A third party you cannot run or verify | Well-formed requests, and drift is *detected*, not blocked |
| **LLM output** | Recorded tape + invariant checks | A language model whose output is a sample | Shape and business rules hold; wording is not asserted |
| **Service E2E** | Real binary over HTTP/gRPC, real deps | Any service with wiring worth proving | Routing, serialization, auth, side effects |
| **UI E2E** | `playwright-go`, only if the artifact is a UI | WASM/server-rendered front end, ≤5 journeys | A user can finish the critical journey |
| **Benchmark** | `testing.B` + `b.Loop` + `benchstat` | Any hot path with a baseline | Function-level regression, statistically judged |
| **Load / stress / soak** | `vegeta`, `k6`, or `ghz` for gRPC | Any SLO | Saturation point, p99, leak over hours |
| **Mutation** | `mutator --changed` (installed with `crapper`/`dryer`); `gremlins unleash --diff` as a second opinion | Scoped to the package a risky change touched; full report weekly | That the suite fails when behaviour changes |
| **Smoke** | A `cmd/smoke` binary or a scripted deploy gate | After every deploy | Deployability in under a minute |
| **Compatibility** | CI matrix: `GOOS`/`GOARCH`, Go floor, DB versions | Anything shipped as a binary or against a DB | Every supported combination actually runs |
| **Acceptance** | Human sign-off against written criteria | Every user-visible release | Business correctness — not automatable |

## What not to test

- **Type-level facts** — that a struct field is assignable, that a method exists.
- **The standard library** — `encoding/json` is tested by its maintainers; test your types' tags and edge cases instead.
- **Plumbing an integration test already covers** — three mock-level tests of a handler → service → repository chain add no signal over one integration test.
- **Trivial getters, `String()` output of protobuf-generated types, `errors.New` text** — unless the text is a documented contract.
- **Implementation detail with no contract** — if a legitimate refactor changes it, the test pinned the wrong thing.
- **Sleep-based synchronization** — `time.Sleep(100 * time.Millisecond)` is a flaky test with a slow failure mode; wait on a condition (`synctest`, a channel, `require.Eventually` if you use testify).

## Table-driven tests: the default form

Cases in a slice of named structs, each in its own `t.Run`, error compared with `errors.Is`, structs diffed with `cmp.Diff`. Subtest names become the test's own documentation.

```go
func TestParsePort(t *testing.T) {
	t.Parallel()
	tests := []struct {
		name    string
		input   string
		want    int
		wantErr error
	}{
		{name: "zero is rejected", input: "0", wantErr: ErrPortRange},
		{name: "max", input: "65535", want: 65535},
		{name: "out of range", input: "65536", wantErr: ErrPortRange},
		{name: "not a number", input: "http", wantErr: ErrPortSyntax},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel() // cases share no state
			got, err := ParsePort(tt.input)
			if !errors.Is(err, tt.wantErr) {
				t.Fatalf("ParsePort(%q) error = %v, want %v", tt.input, err, tt.wantErr)
			}
			if got != tt.want {
				t.Errorf("ParsePort(%q) = %d, want %d", tt.input, got, tt.want)
			}
		})
	}
}
```

`t.Parallel` inside the subtest is what makes the race detector useful: parallel cases interleave, so a shared fixture that should not be shared shows up. Do not combine `t.Parallel` with `t.Setenv` or `t.Chdir` — they panic, because the environment is process-wide.

`cmp.Diff` beats `reflect.DeepEqual`: the failure names the field. `t.TempDir` gives scratch space removed with the test; `t.Cleanup` runs LIFO. `t.ArtifactDir()` (1.26) returns a directory for failure artifacts: with `go test -artifacts` it lives under `-outputdir` and the test log prints its path, otherwise it is cleaned up with the test.

**Examples are tests too.** A function named `ExampleFoo` with an `// Output:` comment runs under `go test`, fails when the printed output drifts, and shows up in `go doc -ex`. Unordered output uses `// Unordered output:`. It is the cheapest place to pin a CLI's or a formatter's contract.

## Waiting, time and leaks

**`t.Context()` (1.24+)** is cancelled just before `t.Cleanup` functions run, so a goroutine the test started is gone when cleanup asserts on it. Use it instead of `context.Background()` in tests.

**`testing/synctest` (GA 1.25)** gives a test a virtual clock: inside `synctest.Test`, `time.Sleep` and timers advance instantly and `synctest.Wait()` returns when every other goroutine in the bubble is durably blocked. No wall-clock sleeps, no flakes, no `-timeout` cliff.

```go
//go:build go1.25

func TestRetryDeadline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
		defer cancel()
		<-ctx.Done() // instant: the fake clock jumps to the deadline
		if !errors.Is(ctx.Err(), context.DeadlineExceeded) {
			t.Fatalf("ctx.Err() = %v", ctx.Err())
		}
	})
}
```

The `*testing.T` passed to `synctest.Test` must not call `T.Run`, `T.Parallel`, or `T.Deadline`; avoid network and external processes inside the bubble. cgo packages and `-race` work under Go 1.27 (test packages importing C directly remain unsupported by `go test`). Keep the `//go:build go1.25` tag so older toolchains skip the file.

- **Go 1.27 helpers:** `synctest.Sleep(d)` is `time.Sleep(d)` followed by `synctest.Wait()` — use it when the test and the system under test would otherwise sleep for the same duration. `httptest.NewTestServer(t, handler)` gives an in-memory network so an HTTP handler can run inside the bubble without a real listener.
- **Deterministic crypto (1.26):** crypto keygen and signing APIs now ignore caller-supplied `rand` arguments; use `testing/cryptotest.SetGlobalRandom(t, seed)` (not parallel-safe) to fix the process-wide crypto random stream. Also assert error types, not error strings, for `encoding/json` on 1.27 — v1 runs on the v2 engine and error text may differ.

**`goleak`** turns one leaked goroutine into a failing test binary. Run it from `TestMain` for packages that start goroutines:

```go
func TestMain(m *testing.M) {
	goleak.VerifyTestMain(m, goleak.IgnoreTopFunction("internal/poll.runtime_pollWait"))
}
```

For a running service, Go 1.27's `goroutineleak` pprof profile reports goroutines blocked on a primitive no runnable goroutine can unblock — the complement of `goleak`, because it needs no test.

## Fuzzing: the seed corpus is the regression suite

Native fuzzing is part of `go test`, so there is no separate toolchain to install. The durable value is not the fuzzing run: it is the corpus under `testdata/fuzz/FuzzX/`, which **replays as a normal test** on every later `go test`, with no `-fuzz` flag.

```go
func FuzzParseHeader(f *testing.F) {
	f.Add("Content-Length: 12\r\n")
	f.Fuzz(func(t *testing.T, input string) {
		h, err := ParseHeader(input)
		if err != nil {
			return // rejection is a valid outcome, tested separately
		}
		if got := h.Render(); got != input {
			t.Fatalf("round trip: %q -> %q", input, got)
		}
	})
}
```

Rules that keep fuzzing honest:

- **Assert both outcomes.** A target that only checks the accepting branch lets a parser that rejects everything pass forever; pair it with a table test that proves acceptance.
- **Commit `testdata/fuzz/`.** A crash input found once is a regression case forever; that is the payoff of fuzzing.
- **Bound the input.** Cap length and structure inside the target, or the fuzzer spends its budget on inputs your limits already reject.
- **Time-box in CI.** `-fuzztime=30s` per target nightly, longer weekly; a fuzz run has no natural end.
- **Fuzz protocols, not business logic.** Decoders, frame parsers, header parsers, compression wrappers, and anything that receives bytes from another process.

## Integration tests behind build tags

A build tag keeps the slow suite out of the default `go test ./...`, which is what makes the fast tier fast:

```go
//go:build integration

// Import github.com/testcontainers/testcontainers-go/modules/postgres
// and github.com/testcontainers/testcontainers-go; ctr is *postgres.PostgresContainer.
package store_test

func TestChargeIsAtomic(t *testing.T) {
	ctx := t.Context()
	ctr, err := postgres.Run(ctx, "postgres:19-alpine",
		postgres.WithDatabase("test"),
		postgres.WithUsername("test"),
		postgres.WithPassword("test"),
		postgres.BasicWaitStrategies(),
	)
	if err != nil {
		t.Fatal(err)
	}
	testcontainers.CleanupContainer(t, ctr) // removed even if the test fails
	dsn := ctr.MustConnectionString(ctx, "sslmode=disable")
	// connect via dsn, create the schema, run the case
}
```

```bash
go test -tags integration ./...            # local, needs Docker
go test -tags integration -short ./...     # skips heavy cases via testing.Short()
```

- **One tag name per repository** (`integration`), documented in the README; a second tag (`e2e`) only when the setup differs.
- **Fresh schema per test**, not one shared database: `CREATE SCHEMA test_<random>` or a template database. Shared state is the top cause of order-dependent integration failures.
- **Testcontainers over a hand-started Compose stack** when the test must own the lifecycle; Compose when the whole team needs a standing environment. Neither replaces a fake for a unit test — a container is a second slower.
- **A container test that passes because the container never started is worse than no test.** Poll readiness with a bounded timeout; fail loudly if it times out.

## Contract testing

A contract test answers the question no other layer can: *if the provider changes, does the consumer break?*

| Side | Tool | What it does |
|---|---|---|
| Consumer | `pact-go/v2` | Mocks the provider in a Go test, records the interaction, publishes the pact |
| Provider | `pact-go/v2` verifier | Replays each consumer's pact against the real provider, publishes the result |
| Gate | `pact-broker can-i-deploy` | Blocks the deploy when any consumer's pact is unverified |

When a broker is too much machinery, pick exactly one schema mechanism per boundary:

- **Golden fixtures** — commit the previous release's real payloads under `testdata/`, assert the new code parses them and that old code can parse the new ones (when you control both).
- **Protobuf** — `buf breaking --against '.git#branch=main'` is a contract test for gRPC.
- **OpenAPI** — `oasdiff breaking` fails on a removed field, a narrowed type, or a new required property.
- **Round-trip property** — `decode(encode(x)) == x` catches codec drift but proves nothing about other implementations; it never replaces a contract test.
- **Compressed output changed in 1.27:** `compress/flate` default levels 1–6 use the faster encoder (measured 3–12× faster, up to ~13% larger output). Never pin compressed bytes in a golden file or hash them into cache keys — compare decompressed content, and pick `gzip.BestCompression` only when size matters more than CPU.

## External APIs you cannot run

When the dependency is an HTTP API with neither a sandbox nor a container you may launch, the work
splits into three layers; only the drift probe stays out of the merge gate.

| Layer | Blocks the PR | What it proves | Tool |
|---|---|---|---|
| HTTP stub | Yes | URL building, headers, JSON, status mapping, retry and `Retry-After` | `httptest.NewServer` (default) or `gock` |
| Consumer contract | Yes | The expectation you recorded still matches what you believe the API does | `pact-go/v2`; the pact file in VCS |
| Drift probe | No — scheduled | The provider still behaves as expected | `//go:build probe` test on a cron + `oasdiff` |

- **`httptest.NewServer` is the default.** The real `http.Client` executes against a real listener, so
  routing, headers, encoding and status mapping all run. Point the client's base URL at
  `server.URL`; script `429` with `Retry-After`, a `5xx` series and a truncated body.
- **`gock` intercepts by swapping the transport.** Use it when the client dials a hard-coded
  third-party host you cannot inject; a client constructed with its own transport bypasses gock
  entirely, which is the silent failure to check for when a mocked test still reaches the network.
- **Never `gomock` your own `PaymentGateway` interface here.** It proves `Charge(100)` was called, not
  that the POST body, `Content-Type` or 429 handling is right; the HTTP boundary is the seam.
- **A consumer pact without provider verification documents your expectation**; it does not detect
  the provider changing. Commit the pact file and turn on verification only when the provider runs it.
- **The probe is the only layer that sees drift.** A `//go:build probe` test (or `testing.Short()`
  guard) keeps `go test ./...` offline; a nightly job runs `go test -tags=probe ./internal/probe` with
  a sandbox key, asserts status and `json.Unmarshal` into the typed model, and alerts. `oasdiff
  breaking` on the last-good spec is the cheaper variant.
- **No PR request reaches the real host**: quotas, rate limits and provider flakes would make the gate
  non-deterministic. The probe sends the smallest read, respects the limit, and keeps the last-good
  response.

## LLM APIs: non-deterministic output

A model's answer is a sample, not a value: `temperature=0` does not make it stable across model
versions. A literal comparison fails on rephrasing, and relaxing it to `strings.Contains` fails to catch type
drift. Assert the **invariant**; provider failure is its own risk.

| Layer | Blocks the PR | What it proves | Tool |
|---|---|---|---|
| Record/replay | Yes | The real client, JSON decoding and SSE consumption run offline and deterministically | `httptape` (tapes in VCS, redacted on write) |
| Protocol stub | Yes | Request shape and error branches, without a recording | `mockllm` (OpenAI/Anthropic wire), or `httptest` |
| Invariants | Yes | Shape and business rules hold, not wording | typed struct + `jsonschema` + explicit checks |
| Resilience | Yes, or a dedicated suite | `429`/`5xx`/timeout/stream cut → retry, bounded backoff, degrade, fail closed | `httptape`/`mockllm` error responses, a failing `RoundTripper`, `synctest` |
| Drift probe | No — scheduled | The provider still matches the schema | `//go:build probe`, one or two real calls |

- **Record once, replay forever.** `httptape` records request/response pairs **including SSE**, redacts
  secrets on write, and replays them as a mock server; commit the tape JSON, diff it in review, and
  re-record on a model bump and on a schedule.
- **Assert the invariant, not the wording.** Decode into the typed struct, validate required
  fields/types/enums, reject system-prompt leakage, and check the business rule (non-negative amount,
  conserved total, the action actually invoked).
- **Pin the model id** in the tape: identical input does not promise identical output.
- **Resilience is a separate layer.** Fail twice then succeed and assert the attempt count; with
  `synctest`, assert the backoff is bounded; a truncated SSE stream must surface as an error, not a
  partial success.
- **The generator feeds inputs, not expected outputs** — the invariant is the oracle.
- **Pin `httptape` and `mockllm` to concrete versions**: `httptape` requires a Go 1.26 floor (use `httptest` plus your own committed tape JSON on older floors); `mockllm` is early-stage; `gock` is unmaintained, prefer `httptest` or a small `http.RoundTripper`.
- **Only the scheduled probe observes provider drift**; it alerts rather than blocks.

## Test doubles: hand-written fakes first

Go's small consumer-owned interfaces make hand-written fakes cheap, and a fake keeps the test readable without a generator, an `EXPECT()` DSL, or a mock that drifts from the interface.

1. **A real double:** an in-memory repository, a `tempfile`, an `httptest.Server`, a fake clock from `synctest`. It exercises real serialization and real error paths.
2. **A function-field fake:** a struct with `func` fields the test sets, so the test states only the behaviour it uses.
3. **`go.uber.org/mock` (gomock):** when the *calls themselves* are the contract — call count, argument order, retry sequence. Generate with `mockgen`; keep the generated file next to the interface and regenerate in CI with `go generate ./...` plus a dirty check.

Never mock a type you do not own, and never mock the unit under test. Pick one doubling library per repository and say which in the README.

```go
// Store is the consumer's view; the fake implements exactly this.
type Store interface {
	Get(ctx context.Context, id string) (Item, error)
}

type fakeStore struct{ items map[string]Item }

func (f *fakeStore) Get(_ context.Context, id string) (Item, error) {
	it, ok := f.items[id]
	if !ok {
		return Item{}, ErrNotFound
	}
	return it, nil
}
```

## Benchmarks and performance tests

`b.Loop()` (1.24+) replaces the `for i := 0; i < b.N; i++` idiom: it resets the timer on first entry so setup is excluded, and it keeps the loop's results alive so the compiler cannot elide the work. Go 1.26 removed the inlining barrier `B.Loop` used to impose on the loop body, so converted benchmarks are safe to trust.

```go
func BenchmarkEncode(b *testing.B) {
	payload := buildPayload() // excluded from the measurement
	b.ReportAllocs()
	for b.Loop() {
		sink.Store(encode(payload))
	}
}
```

- **Compare, never eyeball:** `go test -bench=. -count=10 -benchmem ./pkg > old.txt`, then `benchstat old.txt new.txt`. A single run's 5% difference is noise.
- **Make the comparison visible:** publish the `benchstat` output as a PR comment or an artifact. `gobenchdata` adds a historical dashboard for repos that already run it, but a stored baseline plus `benchstat` is the part that catches a regression.
- **Sub-benchmarks for input sizes** (`b.Run("1KB", …)`), so a regression at scale is visible.
- **`-cpu=1,4`** exposes lock contention that one core hides.
- **Micro-benchmarks are not load tests.** They prove a function did not regress; they say nothing about throughput, queueing, or p99 under concurrency. Load tests belong to a deployed target.

## Testing the tests: mutation and per-package coverage

**Coverage per package, not a module total.** One well-tested utility package can drag a module-wide number above 80% while the payment package sits at 20%. Gate per package:

```bash
go test -coverprofile=cover.out ./...
go tool cover -func=cover.out | awk '$1 ~ /\/pkg\// && $3+0 < 70 {print}'
```

Set the threshold per package (70–80% for domain logic, no target for generated code), and ratchet rather than jumping to a number. The per-package number only counts the package's own statements — `-coverpkg=./...` measures a flow across packages and belongs to the integration or E2E run, not to the unit gate.

**Mutation testing** is the only check on whether the assertions have teeth. `mutator` (installed beside `crapper` and `dryer`) rewrites operators and literals in place and runs the suite once per mutant in a symlink overlay, leaving the working tree untouched:

```bash
mutator --scan ./internal/pricing/          # sites per function, no test runs
mutator --changed                           # only files git reports as added or modified
mutator ./internal/pricing/ --lines 42,43   # one function's sites
mutator --changed --test-command "go test -race -count=1 ./internal/pricing/"
```

- **Exit codes:** `2` the baseline suite failed and nothing was recorded, `3` at least one mutant survived, `0` every executed mutant died *or nothing ran*.
- **A kill is a failed test command, not an assertion.** A mutant that stops compiling, or that hangs past the timeout (10× the baseline, minimum 2 s), is recorded `killed` — `+` → `-` on a `string` is a build error, not a caught bug. Read the tests before quoting a 100% score.
- **Uncovered sites never run** and stay out of the score; a run whose coverage command exercised nothing reports every site uncovered and still exits `0`.
- **Go scoping:** the default command is `go test -count=1 ./<package of the mutated file>` at the nearest `go.mod`, so only that package's tests can kill its mutants — a cross-package assertion cannot. Coverage comes from `go test ./... -coverprofile=…` unless `--reuse-coverage` reads a report already on disk.
- **What it mutates:** arithmetic, comparison, equality and logical operators (`*` → `/` one-way; `/` is never touched), `!` removal, and `true`/`false`, `0`/`1` flips. It never deletes a statement or replaces a return value, so a missing branch survives it.
- **Survivors are the work:** write the test that fails on that mutant and re-run `--lines`, or record it as equivalent. `.metrics/mutate` keeps killed outcomes for unchanged functions, so a rerun costs only survivors plus rewritten functions.

`gremlins unleash --diff` stays the second opinion (`ooze` and `go-mutesting` are older fallbacks). Run a scoped pass on the package a risky change touched and a full report weekly; a surviving mutant on a boundary condition is a missing test, not a tool bug.

## Race discipline

`go test -race -count=1` is a **hard CI gate**, not a local convenience. The race detector needs cgo, so the race job must not set `CGO_ENABLED=0`:

```bash
CGO_ENABLED=1 go test -race -shuffle=on ./...
```

- **`t.Parallel()` is how you buy interleavings.** A suite that never runs anything in parallel gives the detector almost nothing to find.
- **`-shuffle=on`** randomizes test order and prints the seed; a failure that only reproduces with a seed is an order dependency, which is a real bug in the test.
- **`-count=2`** on a suspicious package catches state left behind by the first run.
- The detector finds races that *execute*. Absent a stress case, a race stays invisible; that is why `synctest` for timing plus parallel tests matter more than a single `-race` pass.

## End to end: protocol first, browser only for a UI

For a Go service, **E2E means the real binary behind its real protocol boundary** — HTTP, gRPC, or a queue — with real dependencies, asserting observable side effects: the row exists, the event was published, the downstream received the call. It never means driving the API through a browser.

- **Build the binary and run it** (`os/exec` or `testcontainers` with a built image), configure it through the same env vars production uses, and point it at throwaway dependencies.
- **Play the client**: `net/http`, `connect-go`, or a queue client. Assert through a second channel too (query the DB, read the topic) so the test proves persistence, not just the response body.
- **Seed through the API**, not by inserting rows behind the service's back; a fixture that bypasses the service can hide a broken write path.
- **Cap the count.** E2E tests are slow and broad; a handful of revenue-critical journeys plus contract tests cover the same risk more cheaply.

**If — and only if — the deliverable is a web UI** (a server-rendered or WASM front end owned by this repo), `playwright-go` is the right tool: it keeps one language and one CI image for the team, and it drives a real browser. Cap it at the handful of journeys whose failure is a business incident, select by role/label rather than CSS class, seed data through the API, and quarantine flakes with an owner instead of retrying silently.

## CI tiers: what runs when

Fast feedback and deep verification are different jobs. Running everything on every PR buys a slow queue and flaky retries.

| Tier | Runs | Budget | Rule |
|---|---|---|---|
| **Every PR** | `gofmt -l`, `go vet`, curated `golangci-lint`, `go test -race -shuffle=on -count=1 ./...`, fuzz corpus replay (implicit), `govulncheck -test`, `go mod tidy -diff` | < 10 min | No Docker; network only for module/vuln-DB fetch (or cache/pin `-db`); nothing long |
| **Merge / nightly** | Integration (`-tags integration`) against the DB matrix, timed fuzz per parser, `benchstat` comparison, contract verification, short load or soak | < 45 min | Deterministic budgets; publish artifacts |
| **Weekly / pre-release** | Hours-long soak, mutation report, full compatibility matrix (targets × Go floor × DB versions), E2E journeys, chaos game day, rollback drill, UAT sign-off | overnight | Every result is an artifact a release cites |

`-race` is in the PR tier because a race that ships is an outage with a random trigger. Everything that needs a container is not.

## Smoke, regression and the flaky policy

**Smoke** is the shortest path proving a deployed artifact can serve traffic, run before shifting any traffic:

- the binary starts and reports its version;
- `/livez` returns `200`; `/readyz` returns `200` only when dependencies are reachable;
- one authenticated read and one write to a scratch record;
- one round-trip per critical dependency (DB, cache, queue);
- one log line, one metric, and one trace exported from that request.

Keep it under a minute, assert behaviour rather than log text, and run it as the first canary gate.

**Regression** — every fixed bug ships a test that failed before, named after the issue:

```go
func TestRegressionIssue1234RejectsExpiredToken(t *testing.T) { /* expired at the boundary */ }
```

**Flaky policy:** quarantine with a tracked issue and an owner; fix within the sprint; never `-retry` the gate into green. A retried test hides the race it just found.

## Acceptance, UAT and the process blind spots

No suite converts into business correctness. Three gaps stay in the process:

- **Acceptance / UAT:** the product owner signs off on staging against written, quoted criteria, with the data seeded so the session is repeatable.
- **Authorization:** `gosec` and `govulncheck` do not prove a tenant cannot read another tenant's row. Only object-level tests with two tenants do — see [security.md](security.md#authentication-authorization-and-tokens).
- **Configuration and environment drift:** the same binary must be tested with the config production actually uses; a staging config that differs in one flag invalidates the soak.

Compatibility matrix, observability validity, and rollback are defined where they belong: [delivery.md](delivery.md#compatibility-matrix), [diagnostics.md](diagnostics.md#slos-alerts-and-the-acceptance-test), [delivery.md](delivery.md#smoke-canary-and-rollback).

## Command reference

| Command | Purpose |
|---|---|
| `go test ./...` | run every test in the module |
| `go test -race -shuffle=on -count=1 ./...` | the PR gate: races and order dependence |
| `go test -count=1 ./...` | ignore the result cache |
| `go test -run '^TestParsePort$/max' ./pkg` | one named subtest |
| `go test -short ./...` | skip the heavy cases the test marks |
| `go test -tags integration ./...` | the build-tagged suite |
| `go test -fuzz=FuzzParseHeader -fuzztime=30s ./pkg` | fuzz one target for a fixed time |
| `go test -coverprofile=cover.out ./...` | per-package coverage; `go tool cover -func` |
| `go test -bench=. -count=10 -benchmem ./pkg > new.txt` | benchmarks for `benchstat` |
| `go test -cpuprofile=cpu.out -bench=. ./pkg` | CPU profile of one benchmark |
| `go tool pprof -top ./pkg.test cpu.out` | read the profile |
| `go test -json ./...` | machine-readable output (1.27 adds `OutputType`) |
| `go fix -diff ./...` | the modernizers' patch, reviewed before applying |
| `go vet ./...` | `copylocks`, `waitgroup`, `hostport`, `stdversion`, `printf` |

`golangci-lint` applies the repository's configured linters on top of what `go vet` checks. A new finding is a bug to fix or a linter to disable in config with the reason written beside it — never an inline `//nolint` without a reason.
