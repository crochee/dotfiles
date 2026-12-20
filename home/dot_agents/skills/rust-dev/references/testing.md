**Load this reference when:** choosing which test layer a risk needs, writing unit/integration/contract/property tests, driving a deployed service end to end, proving resilience with fault injection, load or soaking a service, deciding what runs in which CI tier, or reviewing whether a suite actually catches bugs.

## Contents

- [Testing strategy: confidence per risk](#testing-strategy-confidence-per-risk)
- [Layer 0: compiler and static gates](#layer-0-compiler-and-static-gates)
- [The decision table: risk to layer](#the-decision-table-risk-to-layer)
- [What not to test](#what-not-to-test)
- [CI tiers: what runs when](#ci-tiers-what-runs-when)
- [The test runner: cargo nextest](#the-test-runner-cargo-nextest)
- [Unit tests](#unit-tests)
- [Integration and end-to-end tests](#integration-and-end-to-end-tests)
- [Contract testing](#contract-testing)
- [External APIs you cannot run](#external-apis-you-cannot-run)
- [LLM APIs: non-deterministic output](#llm-apis-non-deterministic-output)
- [Table-driven tests with rstest](#table-driven-tests-with-rstest)
- [Snapshot and compile-fail UI tests: insta and trybuild](#snapshot-and-compile-fail-ui-tests-insta-and-trybuild)
- [Mocking: sans-IO test-util vs mockall](#mocking-sans-io-test-util-vs-mockall)
- [Async tests](#async-tests)
- [Property-based tests with proptest](#property-based-tests-with-proptest)
- [Fuzzing boundaries with cargo-fuzz](#fuzzing-boundaries-with-cargo-fuzz)
- [Mutation testing: mutator and cargo-mutants](#mutation-testing-mutator-and-cargo-mutants)
- [Concurrency model checking with loom](#concurrency-model-checking-with-loom)
- [Deterministic simulation and fault injection](#deterministic-simulation-and-fault-injection)
- [Load, stress and soak testing](#load-stress-and-soak-testing)
- [Feature-flag matrix testing](#feature-flag-matrix-testing)
- [Benchmarks: divan, criterion and gungraun](#benchmarks-divan-criterion-and-gungraun)
- [Doc tests, coverage and Miri](#doc-tests-coverage-and-miri)
- [Regression and smoke testing](#regression-and-smoke-testing)
- [Acceptance, UAT and the process blind spots](#acceptance-uat-and-the-process-blind-spots)

## Testing strategy: confidence per risk

The goal is not coverage breadth; it is **the highest confidence per risk for the smallest tool set**. The type system, exhaustiveness checks, ownership, and lint gates already discharge most of what a dynamic-language suite spends its budget on, so the remaining budget goes where the compiler is blind: **semantics, boundaries, time, failure, and other processes**.

Two rules keep the budget honest:

- **Each risk gets exactly one owning layer.** If a risk is not named in [the decision table](#the-decision-table-risk-to-layer), no test covers it — say so instead of assuming coverage.
- **Every test claims a failure it can catch.** A test that cannot name the bug it would catch is deleted or rewritten; [mutation testing](#mutation-testing-mutator-and-cargo-mutants) audits that claim at scale.

## Layer 0: compiler and static gates

Static analysis is the cheapest tier: it runs in the editor, fails in seconds, and never flakes.

| Gate | Catches | Command |
|---|---|---|
| Type checker, exhaustiveness, borrow checker | Wrong shapes, unhandled variants, use-after-move, data races | `cargo check --workspace --all-targets` |
| `rustfmt` | Formatting drift, review noise | `cargo fmt --all -- --check` |
| `clippy` (all + pedantic + selected restriction) | `unwrap`, `clone_on_ref_ptr`, `large_futures`, `result_large_err`, `await_holding_lock`, `map_err_ignore` | `CARGO_BUILD_WARNINGS=deny cargo clippy --workspace --all-targets --all-features` |
| `cargo-deny` / `cargo-audit` | Known CVEs, licence violations, banned or duplicated crates | `cargo deny check && cargo audit` |
| `cargo-semver-checks` | Accidental breaking change in a published library | `cargo semver-checks` |
| `cargo hack` | Feature combinations that only compile with defaults | `cargo hack check --feature-powerset --no-dev-deps` |
| `trybuild` | A public invariant that must *fail* to compile | `cargo test --test ui` |
| Miri / sanitizers | Undefined behaviour behind `unsafe` | see [below](#doc-tests-coverage-and-miri) |

Deny warnings through Cargo (`CARGO_BUILD_WARNINGS=deny`, Rust 1.97+) rather than `RUSTFLAGS="-D warnings"`, which busts the artifact cache on every CI run. `[CARGO]`

## The decision table: risk to layer

| Coverage area | Layer and tool | Write it when | Confidence bought |
|---|---|---|---|
| **Static checks** | `cargo check`, `clippy`, `fmt`, `deny`/`audit`, `semver-checks` | Always, every PR | Types, lints, licences, CVEs, API breaks |
| **Unit** | `#[test]` + `assert!`, inline `#[cfg(test)]` | Always — private logic the public API cannot reach | Local behaviour, edge arithmetic, state machines |
| **Integration** | `tests/` directory (one binary per suite) | Every published library, and a service's pure logic surface (no sockets, no real DB) | That the *public* API contract works as documented |
| **Service integration / E2E** | Single-binary `tests/e2e/main.rs` driving the in-process router on `127.0.0.1:0` or the compiled binary: `testcontainers`/`#[sqlx::test]`, `wiremock`, `reqwest`/`tonic` client | Any service whose wiring, serialization, DB behavior, or side effects need proof | Real sockets, real DB, real serialization, real routing, real side effects |
| **Contract** | `pact_consumer` + `pact_verifier`/`pact_verifier_cli`, or schema + golden fixtures | Every cross-service or cross-team boundary | That a provider never silently breaks a consumer |
| **External API (no sandbox)** | `wiremock` stub at the wire + a scheduled `#[ignore]` probe | A third party you cannot run, start or verify | Well-formed requests, and drift is *detected*, not blocked |
| **LLM output** | Committed fixture + invariant checks | A model whose output is a sample | Shape and business rules hold; wording is not asserted |
| **Property** | `proptest` (+ `proptest-state-machine`) | Parsers, codecs, serializers, core algorithms, state machines | Invariants across inputs no hand-written case imagined |
| **Snapshot** | `insta` | CLI/HTTP output, rendered diagnostics, proc-macro expansion, JSON/TOML payloads | Stability of complex output without brittle `assert_eq!` |
| **Mock / stub** | `mockall` on traits you own; prefer real doubles | Only where no real double exists (no in-memory impl, fake clock, temp dir) | Isolation of a trait seam — nothing else |
| **Robustness / fault** | `turmoil`, `fail`, Toxiproxy, chaos in staging | Code with retries, timeouts, circuit breakers, rollback, or multi-node consensus | That failure paths *fire* — not just that they compile |
| **Load / stress / soak** | `oha`, `goose`, `k6` against a deployed target | Any service with a throughput or latency SLO | Saturation point, p99 under concurrency, leak-free hours |
| **Benchmark** | `divan`, `criterion`, `gungraun` | Any module with a performance baseline | Function-level regression detection, noiseless in CI |
| **Fuzz** | `cargo-fuzz` + `arbitrary` | Every parser, decoder, deserializer, protocol frame | Panics and UB on adversarial input |
| **Mutation** | `cargo-mutants` | Nightly on domain crates; `--in-diff` on critical PRs | That the suite actually fails when behaviour changes |
| **UI E2E** (only if the artifact *is* a UI) | `ferridriver`, `thirtyfour`, `fantoccini`, or Playwright from the UI repo | WASM/desktop front ends written in Rust — a handful of journeys | That a user can finish the critical journey in a browser |
| **Compatibility matrix** | CI matrix + `testcontainers` + `cargo-zigbuild` | Cross-platform binaries, MSRV promise, multi-version middleware | That every supported combination is supported |
| **Smoke / regression** | Deploy gate + named regression tests | After every deploy; on every fixed bug | Deployability, and that fixed bugs stay fixed |
| **Acceptance / UAT** | Human sign-off on staging against written criteria | Every user-visible release | Business correctness — not automatable |
| **Monitoring / alerts** | SLO rules + fault injection in staging | Before the first production deploy | That an incident pages someone with a runbook |

## What not to test

Spend the budget elsewhere when the compiler already proves it:

- **Type-level facts** — that `Err` returns `Err`, that an enum variant exists, that a field is `pub`.
- **Plumbing an integration test already covers** — handler → service → repository wired end to end needs no three additional mock-level unit tests.
- **Trivial getters, `Default`/`From` impls, `Debug` output** — except secret redaction, which *is* a security assertion.
- **Tautologies** — a constant asserted against itself, or the implementation re-written inside the assertion (`M-TAUTOLOGICAL-TESTS`). `[MSRG]`
- **Implementation detail with no contract** — if a legitimate refactor changes it, the test pinned the wrong thing.

## CI tiers: what runs when

Fast feedback and deep verification are different jobs; running everything on every PR buys a slow queue and flaky retries. `[PERF]` `[MSRG]`

| Tier | Runs | Target | Rule |
|---|---|---|---|
| **Every PR** | `fmt`, `clippy`, `audit`, `deny`, `semver-checks` (libraries), MSRV check on the declared `rust-version`, `nextest --workspace` for unit + integration (prune with `-p` only after the measured suite exceeds the budget), `cargo test --doc`, `trybuild`, feature-powerset for changed crates | < 10 min | Nothing slow, nothing that needs a browser or a cluster |
| **Merge / nightly** | Full-workspace `nextest`; `proptest` with raised `PROPTEST_CASES`; time-boxed `cargo-fuzz` per parser; benchmark comparison vs baseline; contract provider verification; short load or soak (10 s–2 min); container/DB matrix | < 45 min | Deterministic budgets; publish the comparison as an artifact |
| **Weekly / pre-release** | Hours-long soak; UI E2E if a UI ships; `cargo-mutants` report; Miri on `unsafe` crates; long fuzz campaign; full compatibility matrix; chaos game day; rollback drill; UAT sign-off | overnight | Every result is an artifact a release can cite |

Pipeline mechanics (workflow YAML, caching, matrices) live in [deployment.md](deployment.md#ci-pipeline); this table is the policy those mechanics implement.

## The test runner: cargo nextest

`cargo nextest run` runs **each test in its own process**, while `cargo test` runs a binary's tests in one shared process — so one abort or corrupted global no longer takes down the rest. [nextest](https://github.com/nextest-rs/nextest)

```bash
cargo install cargo-nextest --locked
cargo nextest run --locked --workspace      # --profile ci for retries + JUnit XML; feature combinations belong to `cargo hack`
```

```toml
# .config/nextest.toml — cap concurrency on shared resources and configure CI retries
[test-groups]
db-heavy = { max-threads = 4 }

[profile.ci]
retries = { backoff = "exponential", count = 2, delay = "1s" }
slow-timeout = { period = "30s", terminate-after = 2 }
fail-fast = false
junit = { path = "junit.xml" } # resolves under target/nextest/<profile>/junit.xml
```

- **nextest does not run doctests** — keep `cargo test --doc --locked` as a separate step.
- For large suites: `--partition hash:m/n` (stable shards) and `cargo nextest archive` (compile once, fan out without rebuilding). [nextest-partitioning](https://nexte.st/docs/ci-features/partitioning/)
- Mark genuinely slow suites with a profile filter or a separate test binary rather than `#[ignore]`, so the nightly tier still runs them.

## Unit tests

Keep private-implementation tests in the same file under `#[cfg(test)] mod tests`; tests that only touch the public API belong in `tests/` so `src/` stays legible (`M-INTEGRATION-TESTS`). `[MSRG]` Name the behaviour, not the mechanics: `adds_two_positive_numbers` survives a refactor, `test_add` does not.

Prefer testing a **pure function over its wrapper**: extract the decision into a sans-IO function and test that, leaving the thin I/O wrapper to the integration tier (see [mocking](#mocking-sans-io-test-util-vs-mockall)).

## Integration and end-to-end tests

For a service, **E2E means the compiled binary over its real protocol boundary** — HTTP, gRPC, or a queue — with real dependencies, asserting the side effects (rows written, messages published, emails handed to a sink); binding the router in-process on `127.0.0.1:0` is the HTTP-boundary integration tier. It never means driving the API through a browser: that tests the frontend, and it is the slowest, flakiest way to reach a handler.

| Shape | Target lifecycle | External dependencies | Primary crates |
|---|---|---|---|
| **In-process black-box** | `tokio::spawn` bound to `127.0.0.1:0` | Per-test DB/schema + HTTP mock | `reqwest`, `wiremock`, `#[sqlx::test]` |
| **Containerized deps** | In-process app, containerized datastores | Ephemeral Docker containers | `testcontainers`, `testcontainers-modules` |
| **CLI / binary black-box** | Spawn the compiled binary | `tempfile` + HTTP mock | `assert_cmd`, `predicates`, `trycmd`/`snapbox` |
| **Deployed target** | Pre-deployed environment (Compose / K8s) | The whole stack | `reqwest`/`tonic` client + `libtest-mimic` (`harness = false`), or a `publish = false` `[[bin]]` crate |

**Layout: one binary per suite.** Cargo links every top-level `tests/*.rs` as its own binary, multiplying link time. `[MATKLAD]` Group modules under one entry point (`tests/e2e/main.rs` with `mod helpers; mod auth;`) so the suite links once; isolate cluster-targeted suites in a dedicated `publish = false` crate.

**In-process black-box.** Bind the server to `127.0.0.1:0` and read `local_addr().port()` so parallel tests never collide. Give each test its own database or schema (`#[sqlx::test]`, or a UUID-named database created in `spawn_app`) and stub third-party HTTP with [wiremock](https://docs.rs/wiremock/latest/wiremock/).

**Containerized dependencies.** [testcontainers](https://rust.testcontainers.org/quickstart/testcontainers/) starts real Postgres, MariaDB, Redis, or Kafka and stops them on `Drop`, keeping local and CI runs identical without shared mutable state. The image tag is the compatibility knob: parameterize it (`POSTGRES_IMAGE`) and let CI's matrix set it (see [deployment.md](deployment.md#compatibility-matrix)).

**CLI black-box.** Drive the compiled binary with [assert_cmd](https://docs.rs/assert_cmd/latest/assert_cmd/), assert streams and exit status with `predicates`, isolate the filesystem with `tempfile::TempDir`, and use `trycmd`/`snapbox` for snapshot-heavy output.

**Deployed target (cross-service E2E).** Play the role of a real client: authenticate, call the public API, then assert observable effects through *other* interfaces — the row exists in the DB, the event landed on the topic, the outbox drained, the downstream stub recorded the call. Seed fixtures through the API or a migration, never by poking the datastore the service will read. Declare `[[test]] harness = false` with [libtest-mimic](https://docs.rs/libtest-mimic/latest/libtest_mimic/) when the suite needs `before_all`/`after_all`, and give it explicit CLI flags for base URL, credentials, and timeout so one binary serves every environment.

**UI E2E — only when the Rust artifact is itself a UI** (Leptos/Yew/Dioxus/WASM, Tauri desktop). Then use [`ferridriver`](https://crates.io/crates/ferridriver) (Playwright-compatible API, no Node toolchain), Playwright from the UI repo, [`thirtyfour`](https://crates.io/crates/thirtyfour) (WebDriver), or [`fantoccini`](https://crates.io/crates/fantoccini) (async WebDriver). Cap it at the handful of journeys whose failure is a business incident; seed data through the API; select by role/label, never CSS class; capture trace/screenshot on failure; quarantine flakes with an owner instead of retrying silently.

**Isolation rules for every shape:**
- Poll a readiness endpoint with bounded timeout and backoff — never a fixed `tokio::time::sleep`.
- Cap concurrency on shared resources with nextest test groups; configure `retries`/`slow-timeout` only for network-bound profiles.
- Tie cleanup to RAII (`Drop`), unique namespaces, or container labels so aborted runs leave nothing behind.

## Contract testing

A contract test answers the one question no other layer can: *if the provider changes, does the consumer break?* Neither side's unit tests nor an E2E test you happen to own proves that across team boundaries. `[PACT]`

| Side | Crate | What it does |
|---|---|---|
| Consumer | [`pact_consumer`](https://docs.rs/pact_consumer/latest/pact_consumer/) | Mocks the provider in a normal test and records the interactions as pact JSON |
| Provider | [`pact_verifier`](https://docs.rs/pact_verifier/latest/pact_verifier/) / [`pact_verifier_cli`](https://crates.io/crates/pact_verifier_cli) | Replays the broker's pacts against the running provider, including provider-state setup |

Flow: the consumer test publishes the pact to a broker tagged with its branch → the provider's CI verifies every pact for its branch → the release gate calls `pact-broker can-i-deploy --pacticipant <name> --to-environment production`. `can-i-deploy` is the actual guarantee; publishing pacts without it is bookkeeping.

**When a broker is too much machinery,** pick exactly one schema mechanism per boundary:

- **Golden fixtures:** commit the previous release's real payloads under `tests/fixtures/` and assert new code still parses them, and that old code can parse new output where forward compatibility is promised.
- **Protobuf:** `buf breaking --against '.git#branch=main'` is a contract test for gRPC.
- **OpenAPI:** `oasdiff breaking` (or `openapi-diff`) fails the build on a removed field, a narrowed type, or a new required property.
- **Round-trip property:** `proptest` on `decode(encode(x)) == x` catches codec drift but proves nothing about *other* implementations — it never replaces a contract test at a cross-team boundary.

A contract test belongs to the **consumer**; the verification belongs to the **provider**; breaking changes ship as expand-and-contract (add → migrate → remove), never as a simultaneous rename.

## External APIs you cannot run

A dependency you can reach only over HTTP — no sandbox, no container to start — splits into three
layers. Only the drift probe stays off the merge gate.

| Layer | Blocks the PR | What it proves | Tool |
|---|---|---|---|
| HTTP stub | Yes | Your URL building, headers, serde, status mapping, retry and backoff | `wiremock` (or `mockito`) |
| Consumer contract | Yes | The expectation you recorded still matches what you believe the API does | `pact_consumer`; the pact file in VCS |
| Drift probe | No — scheduled | The provider still behaves as expected | An `#[ignore]` probe against the real host + `oasdiff` |

- **Stub at the wire, never at the trait.** `mockall` on your own `PaymentGateway` proves that
  `charge(100)` was called; it cannot see a missing `Content-Type`, a wrong body, or an ignored
  `Retry-After`. Start a `wiremock::MockServer`, point the real `reqwest` client at it, assert
  method/path/headers/body, and script the edge responses: `429` with `Retry-After`, a `5xx` series, a
  truncated body, and `set_delay` for the timeout path.
- **A pact no provider ever verifies is documentation.** It stops your refactor from redefining the
  interface, but it cannot see the provider change. Commit the pact file and enable `pact_verifier`
  only when the provider actually runs it.
- **The probe is the only layer that sees drift.** Keep it behind `#[ignore]` (or a separate binary)
  so `cargo test` stays offline; a nightly job runs it with a sandbox key, asserts the status and that
  the body still deserializes into the typed model, and alerts. With a spec, `oasdiff breaking` against
  the last-good document is cheaper than a bespoke diff.
- **The PR never touches the real host**, not even once: rate limits, quotas and provider flakes would
  turn the gate into a coin flip. The probe owns the real call, sends the smallest possible read,
  respects the limit, and keeps the last-good payload for comparison.

## LLM APIs: non-deterministic output

An LLM response is a sample, not a value — even at `temperature=0` it changes between model versions.
Asserting a literal value is a false red when the wording moves, and a false green once it is relaxed
to `contains("amount")`. Assert the **invariant**; treat provider failure as its own risk.

| Layer | Blocks the PR | What it proves | Tool |
|---|---|---|---|
| Record/replay | Yes | The real client, serde and SSE parsing run offline and deterministically | Committed JSON/SSE fixtures replayed by `wiremock` |
| Protocol stub | Yes | Request shape, tool calls, error branches | `llmposter` (OpenAI/Anthropic/Gemini) or `wiremock` |
| Invariants | Yes | Shape and business rules hold, not wording | `serde` + `jsonschema` + explicit checks |
| Resilience | Yes, or a dedicated suite | `429`/`5xx`/timeout/stream cut → retry, bounded backoff, degrade, fail closed | `llmposter` failure injection and streaming chaos; `tokio::time::pause` |
| Drift probe | No — scheduled | The provider still matches the schema | `#[ignore]` probe, one or two real calls |

- **Record once, replay forever.** `httpmock` 0.9 supports record/playback and proxy mode for generic HTTP; llmposter 0.5+ has a `record` feature for its supported LLM APIs (pre-1.0); otherwise
  capture the JSON (and the SSE frames) into `tests/fixtures/`, replay through
  `wiremock` with matching request assertions, and snapshot the decoded struct with `insta`. Re-record
  on a model bump and on a schedule.
- **Check the invariant, never the wording.** Deserialize into the typed model, validate required
  fields/types/enums, reject system-prompt leakage, and check the business rule (non-negative amount,
  conserved total, the action actually invoked).
- **Pin the model id** in the fixture: the provider never promised that one input yields one output.
- **Resilience is a separate layer.** `llmposter` injects `429`/`5xx`, delay and streaming chaos;
  assert the attempt count and a bounded backoff with `tokio::time::pause`, and that a stream cut
  surfaces as an error rather than a partial success.
- **Inputs are generated, not outputs** — `proptest` drives the invariant.
- **Pin `llmposter`**: it is pre-1.0; keep `wiremock` plus committed fixtures as the fallback.
- **Only the scheduled probe sees provider drift**; it alerts, and it never blocks a merge.

## Table-driven tests with rstest

`rstest` gives each case a name and reusable fixtures, so a failure points at the case rather than at a loop line. [rstest](https://docs.rs/rstest/latest/rstest/)

```rust
use rstest::rstest;

#[rstest]
#[case("valid@email.com", true)]
#[case("invalid", false)]
fn validates_email(#[case] input: &str, #[case] expected: bool) {
    assert_eq!(is_valid_email(input), expected);
}
```

## Snapshot and compile-fail UI tests: insta and trybuild

- **[`insta`](https://insta.rs/):** structural snapshots for JSON/TOML payloads, rendered diagnostics, and proc-macro expansions (`assert_json_snapshot!` with redactions for timestamps/UUIDs). Review with `cargo insta review`, commit the `.snap` files so drift is a reviewable diff. Prefer JSON snapshots over string compare — key order and formatting stop mattering.
- **[`trybuild`](https://docs.rs/trybuild/latest/trybuild/):** compiles `.rs` fixtures and verifies the exact compiler error output (`.stderr`) — essential for proc-macro diagnostics, sealed traits, and typestate invariants that *must* fail to compile.

## Mocking: sans-IO test-util vs mockall

Prefer **sans-IO / feature-gated `test-util` doubles** before adding `mockall` (`M-MOCKABLE-SYSCALLS`, `M-TEST-UTIL`): `[MSRG]`

1. **Sans-IO & internal enum dispatch:** isolate OS/network/clock/RNG behind a private enum (`Native` vs `#[cfg(feature = "test-util")] Mocked(MockCtrl)`), expose `Library::new_mocked() -> (Self, MockCtrl)` behind `test-util`, so production binaries cannot invoke fakes.
2. **Real doubles first:** an in-memory repository, `tokio::time::pause()`, a `tempfile::TempDir`, an in-process fake queue. A real double exercises real serialization and ordering; a mock asserts the calls you *guessed* the implementation makes — the most common way suites calcify around a design.
3. **Trait mocking with [`mockall`](https://docs.rs/mockall/latest/mockall/):** only for a trait port you own where no real double is practical. Gate `#[cfg_attr(test, mockall::automock)]` on the trait so mocks track the signature and compile out of release; traits with `where` clauses need `mock!`.

Never mock a type you do not own, and never mock the unit under test.

## Async tests

`#[tokio::test]` builds a runtime per test (`macros` + `rt`; add `rt-multi-thread` for `flavor = "multi_thread"`). Pass `start_paused = true` (requires `test-util`) to make Tokio's clock **deterministic**: `sleep` and `timeout` advance instantly, eliminating flaky timing tests. [tokio](https://docs.rs/tokio/latest/tokio/)

```rust
#[tokio::test(start_paused = true)]
async fn times_out_deterministically() {
    let pending = std::future::pending::<()>();
    assert!(tokio::time::timeout(std::time::Duration::from_secs(30), pending).await.is_err());
}
```

Also test **cancellation**: drop the future mid-flight and assert no half-written state; assert `Send` on public futures with a `const fn assert_send::<F>()` bound (see [async-and-concurrency.md](async-and-concurrency.md#cancel-safety-cancel-correctness-and-select)).

## Property-based tests with proptest

A property test generates many inputs and shrinks failures to minimal counterexamples. **The oracle must assert only what the implementation guarantees** — e.g. compare projected sort keys rather than whole elements when the sort is unstable. [proptest](https://docs.rs/proptest/latest/proptest/)

```rust
proptest! {
    #[test]
    fn roundtrips_wire_format(msg in any::<Message>()) {
        prop_assert_eq!(decode(&encode(&msg))?, msg);
    }
}
```

Use `prop_assert*!` for shrunk diagnostics and `prop_assume!` to drop out-of-domain inputs. Raise `PROPTEST_CASES` in the nightly tier (e.g. `PROPTEST_CASES=100000`) and keep it small in PRs; persist the regression file so found counterexamples stay found. For stateful protocols use `proptest-state-machine` against a simple reference model.

## Fuzzing boundaries with cargo-fuzz

Fuzzing is the highest-leverage test for code that turns **untrusted bytes into typed values**: it finds panics, index errors, quadratic blowups, and UB no property test reaches. Point a target at every parser, decoder, deserializer, protocol frame, and `unsafe` boundary. [cargo-fuzz](https://github.com/rust-fuzz/cargo-fuzz)

```bash
cargo install cargo-fuzz --locked
cargo +nightly fuzz run parse_target -- -max_total_time=300
```

- Use [`arbitrary`](https://docs.rs/arbitrary/latest/arbitrary/) to derive structured inputs so the fuzzer reaches deeper states than random byte mutation.
- **Commit the corpus:** it makes crashes reproducible and turns each fixed crash into a regression case.
- **Time-box in CI**, run a long campaign weekly, and gate merges on any *new* crash — not on coverage.
- Run targets under Miri or ASan periodically to catch UB that does not panic.
- [`bolero`](https://github.com/camshaft/bolero) unifies proptest/arbitrary/libFuzzer backends — reach for it only when you need more than one backend.

## Mutation testing: mutator and cargo-mutants

Coverage proves code *ran*, not that a test would *fail* if behaviour broke. Two runners, different mutant sets.

`mutator` (installed beside `crapper` and `dryer`) rewrites operators and literals in place and runs the suite once per mutant in a symlink overlay, leaving the working tree untouched:

```bash
mutator --scan crates/pricing/src/         # sites per function, no test runs
mutator --changed                          # only files git reports as added or modified
mutator crates/pricing/src/ --lines 42,43  # one function's sites
mutator --changed --test-command "cargo nextest run -p pricing"
```

- **Exit codes:** `2` the baseline suite failed and nothing was recorded, `3` at least one mutant survived, `0` every executed mutant died *or nothing ran*.
- **Rust kills by compile error.** The default command is `cargo test` at the nearest `Cargo.toml`, and a mutant that does not type-check — `+` → `-` on a `String`, `==` → `!=` on a non-`bool` — fails the build and is recorded `killed`; so does one that hangs past the timeout (10× the baseline, minimum 2 s). A 100% score proves less here than in a dynamic language: read the assertions, not the percentage.
- **Uncovered sites never run** and stay out of the score; coverage comes from `cargo llvm-cov` or `cargo tarpaulin` unless `--reuse-coverage` reads a report already on disk. A run whose coverage command collected nothing reports every site uncovered and still exits `0`.
- **What it mutates:** arithmetic, comparison, equality and logical operators, `!` and unary `-` removal, `true`/`false`, `0`/`1`. It never deletes a statement or returns a default — that is [`cargo-mutants`](https://mutants.rs/)' job:

```bash
cargo mutants --in-diff git.diff --test-tool nextest
```

Treat survivors as a to-do list, not a score: a survivor on a real branch is a missing assertion; a survivor in generated code or an unreachable defensive arm is a documented exclusion. Run a scoped `mutator` pass on the crate a risky change touched and a full report weekly; never gate a PR on a global mutation percentage.

## Concurrency model checking with loom

For lock-free structures and subtle shared state, [`loom`](https://docs.rs/loom/latest/loom/) exhaustively explores interleavings and weak memory reorderings under a `cfg(loom)` gate:

```bash
RUSTFLAGS="--cfg loom" cargo test --release --test loom_tests
```

Keep the models tiny (few threads, few operations) — the state space explodes — and run them in the nightly tier.

## Deterministic simulation and fault injection

Resilience code (retries, timeouts, circuit breakers, backoff, rollback, consensus) is the least exercised in testing and the most exercised in an incident. Prove the paths *fire*, escalating through three tools:

**1. Deterministic simulation with [`turmoil`](https://docs.rs/turmoil/latest/turmoil/).** Simulated hosts and a network with configurable latency, loss, and partitions; a fixed seed reproduces a failure exactly, and a test runs in milliseconds instead of a container orchestration.

```rust
let mut sim = turmoil::Builder::new().rng_seed(42).build();
sim.host("db", || async { Ok(()) });
sim.client("api", async { /* assert retry, backoff, convergence after heal */ Ok(()) });
sim.run()?;
```

**2. Fail points with [`fail`](https://crates.io/crates/fail).** Named sites compile in behind a `failpoints` feature and are driven per test:

```rust
fail::cfg("storage_write_error", "return").unwrap();
assert!(store.put("k", b"v").unwrap_err().is_retryable());
```

Use them to prove rollback, retry classification, partial-write recovery, and fail-closed behaviour without waiting for a real disk to break.

**3. Network faults with [Toxiproxy](https://github.com/Shopify/toxiproxy)** for seams simulation cannot reach (real TCP, real driver, real TLS). Point the service at the proxy, then attach toxics: latency, bandwidth, timeout, `reset_peer`, or `enabled = false` (listener refuses — the cleanest "dependency is down").

Assertions must be **behavioural, not incidental**: the request returns `503` within the configured deadline, upstream attempts stay within the retry budget, the circuit opens and recovers once the toxic is removed, and the pool evicts dead connections. A test that only asserts "we handled the error" proves nothing about the timeout.

**4. Chaos in staging** ([Chaos Mesh](https://chaos-mesh.org/), [xk6-disruptor](https://grafana.com/docs/k6/latest/testing-guides/injecting-faults-with-xk6-disruptor)) for pod kills, node drains, DNS failures, and multi-service partitions — a scheduled game day with a written hypothesis ("killing one replica costs < 1% error rate") and a recorded result.

## Load, stress and soak testing

Benchmarks answer "is this function slower?"; load and soak testing answer "does this service hold its SLO?". Writing a `criterion` bench does **not** cover throughput or leaks. `[PERF]`

| Test | Question | Tool | Duration |
|---|---|---|---|
| **Microbenchmark** | Did the hot function regress? | `divan`, `criterion`, `gungraun` | milliseconds |
| **Load** | Does it meet p99/throughput at expected concurrency? | [`oha`](https://github.com/hatoo/oha), [`goose`](https://www.goose.rs/), `wrk`, `hey`, `k6` | minutes |
| **Stress** | Where does it break, and does it fail *safely*? | Same, above the ceiling | minutes |
| **Spike** | Does it recover from 0→N instantly? | `k6` ramping, `oha` burst | seconds–minutes |
| **Soak** | Does it leak or degrade over hours? | Long-running `goose`/`k6` + metric snapshots | hours |

- **`oha`** for one endpoint: p50/p95/p99, TUI, `--output-format json` (with `--no-tui` in CI) so parsed JSON can assert thresholds. **`goose`** when load must follow a user journey (login → browse → checkout) or run distributed (`Gaggle`). **`k6`** when SLO thresholds should be code (`thresholds: { http_req_duration: ['p(99)<250'] }`), failing the run automatically.
- **Always measure a deployed target** with production-like topology and pool sizes — not `cargo test --release` in-process, which skips the kernel, the proxy, and connection pooling.
- **Soak assertions are trends, not absolutes:** RSS at hour 4 vs hour 1, open FDs (`/proc/<pid>/fd | wc -l`), thread count, pool saturation, p99 drift per 15-minute window. A monotonic rise is the finding; one high reading is noise.
- **Include a saturation run** that hits the admission limit and asserts `503` + `Retry-After` rather than a timeout storm — the only place that requirement is observable.
- Record SHA, environment shape, and tool version with every result; a number without them is not comparable.

## Feature-flag matrix testing

`--all-features` hides broken combinations. Verify with [`cargo-hack`](https://github.com/taiki-e/cargo-hack):

**Which gate gets `--all-features`:** lint and doc gates do (they must see every `cfg` branch); test execution, coverage and MSRV checks run `--workspace` and leave combination coverage to `cargo hack`. A feature set that cannot coexist is a design bug under the additive-features rule, not a CI problem.

```bash
cargo hack check --each-feature --no-dev-deps
cargo hack check --feature-powerset --no-dev-deps
```

Target, MSRV, and middleware-version matrices belong to the release pipeline — see [deployment.md](deployment.md#compatibility-matrix).

## Benchmarks: divan, criterion and gungraun

| Tool | Measures | Best for |
|---|---|---|
| [`divan`](https://github.com/nvzqz/divan) | Wall time + optional allocation counts (`AllocProfiler`) | Fast local micro-benchmarks across generic types and input sizes |
| [`criterion`](https://docs.rs/criterion/latest/criterion/) | Statistical distributions + HTML reports | Detailed local latency regression tracking (`b.iter_batched` isolates setup) |
| [`gungraun`](https://gungraun.github.io/gungraun/) *(successor to `iai-callgrind`)* | Valgrind instruction counts, cache misses, DHAT heap stats | **Noiseless CI regression gates**, immune to shared-runner jitter |

Wrap inputs/outputs in `std::hint::black_box` so LLVM cannot fold the work away, and assert heap ceilings with `dhat-rs` (see [performance-and-memory.md](performance-and-memory.md#measure-before-optimizing)). `[PERF]`

## Doc tests, coverage and Miri

- **Doc tests** (`cargo test --doc --locked`) keep examples valid against the real public API — the only tests that show the API to a reader. Prefix setup lines with `# ` to hide boilerplate while still executing it. `[STYLE]`
- **Coverage** (`cargo-llvm-cov`, after `rustup component add llvm-tools`) finds untested error and edge branches; never treat it as a target. Prefer mutation results when the two disagree. `cargo llvm-cov nextest --locked --workspace --lcov --output-path lcov.info`
- **Miri / sanitizers:** `MIRIFLAGS="-Zmiri-tree-borrows -Zmiri-strict-provenance" cargo +nightly miri test` on every `unsafe` module; ASan/TSan for FFI. Full commands in [unsafe-and-ffi.md](unsafe-and-ffi.md#verifying-unsafe-code-miri-sanitizers-and-kani).

## Regression and smoke testing

**Smoke (deploy gate).** The shortest path proving a deployed artifact can serve traffic — run it before shifting traffic:

- the binary starts and reports its version;
- `/livez` returns `200`; `/readyz` returns `200` only once dependencies are reachable;
- one authenticated read and one write against a scratch record;
- one round-trip per critical dependency (DB, cache, queue);
- one log line, one metric, and one trace exported from that request.

Keep it under a minute, assert behaviour (not log text), and make it the first canary gate (see [deployment.md](deployment.md#smoke-tests-canary-and-rollback)).

**Regression (bug pin).** Every fixed bug ships with a test that failed before the fix and names the issue:

```rust
#[test]
fn regression_issue_1234_rejects_expired_token() { /* expired at exactly the boundary */ }
```

Never delete one without a linked replacement; keep them in their normal tier, not a graveyard module; when a regression test becomes redundant with a property test, delete the weaker one deliberately.

**Flaky policy.** A flaky test is a defect in the harness or the code's determinism. Quarantine it with a tracked issue and an owner, fix it within the sprint, and never let retries be the answer — a suite that needs two retries to go green has stopped being a gate.

## Acceptance, UAT and the process blind spots

No suite converts into business correctness:

- **Acceptance / UAT:** the product owner signs off on staging against written, quoted criteria (not "looks fine"). Automate the setup and data so the session is repeatable and record the sign-off with the release.
- **Data-migration verification:** run the forward migration against a production-sized snapshot and assert query plans, lock time, and row counts — a migration only ever run on an empty database is untested.
- **Compatibility, observability, rollback:** the remaining three gaps are defined where they belong — [deployment.md](deployment.md#compatibility-matrix), [services-and-observability.md](services-and-observability.md#slos-alerts-and-observability-acceptance), [deployment.md](deployment.md#smoke-tests-canary-and-rollback).
