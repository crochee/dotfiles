---
name: rust-dev
description: "Produces idiomatic, sound Rust that survives review and scales. Use when writing or reviewing Rust; taming Cargo workspaces and compile times; fixing clippy or borrow/lifetime/type errors; building async/Tokio, axum/tonic or SQLx services; profiling memory; auditing unsafe/FFI; designing a test strategy (unit/integration/contract/fuzz/load/chaos) or replaying an LLM integration; or shipping with a compat matrix, smoke gate, canary and rollback. Not for shell/YAML-only CI, non-Rust toolchains, CRD/reconcile semantics (k8s-operator), or code-free conceptual questions. 中文：写/审 Rust、Cargo/编译优化、借用/类型、async/并发、服务/SQLx、性能/内存、安全、unsafe/FFI、测试策略、发布门禁。"
license: MIT
metadata:
  version: "2.7.0"
---

# Rust Development

Produces idiomatic, sound Rust that scales across large workspaces: documented public APIs, branchable errors, leak- and futurelock-free concurrency, hardened production services, fast builds, and reproducible release artifacts. Rules cite source tags where applicable.

Testing is budgeted, not exhaustive. The type system, exhaustiveness checks, and lint gates are **Layer 0** and discharge most of what a dynamic-language suite would test; the remaining budget buys confidence where the compiler is blind — semantics, boundaries, time, failure, and other processes. Each risk gets exactly one owning layer, and every test names the failure it can catch.

## When to Use

- Designing or reviewing Rust public APIs: ownership, newtypes/typestates, DI ladder, errors, serialization boundaries.
- Solving hard borrow-checker, lifetime, variance, HRTB, GAT, RPITIT/`use<..>`, `dyn`-compatibility, or interior mutability problems.
- Structuring large multi-crate workspaces, tuning workspace lints, diagnosing compile/link bottlenecks, or building `macro_rules!`/proc-macro crates.
- Writing sync/async concurrency: Tokio runtimes, `JoinSet`/`TaskTracker`, cancellation safety, futurelock avoidance, `Pin`, streams, actors, atomics.
- Building production HTTP/gRPC/DB services: `axum`, `tower`, `tonic`, `sqlx`, `reqwest`, graceful shutdown, `tracing`, OpenTelemetry.
- Optimizing runtime throughput, memory layout, async stack sizes, allocators (`mimalloc`/`jemalloc`), zero-copy I/O, or profiling hot paths.
- Writing or auditing `unsafe` code, pointer provenance, FFI (`-sys`/`-ffi`/`cxx`), DLL isolation, Miri, or sanitizers.
- Hardening a service's trust boundary: request/parser caps, secrets and redaction, JWT/session authz, password hashing, crypto and TLS policy, CORS/CSRF, SSRF and path safety.
- Choosing a test layer per risk (static → unit → integration → contract → fault injection → load/soak → fuzz), or designing release rails: tiered CI, compatibility matrix, smoke gate, canary with SLO-gated shift, and a drilled rollback.
- Configuring features, MSRV, cross-compilation, multi-stage container images, supply-chain cooldowns/audits, or publishing crates.

Not for: shell or YAML editing, CI work with no Rust source, a non-Rust toolchain, or a conceptual question with no code.

## Workflow

1. **Establish baseline and workspace shape.** Read root `Cargo.toml`, `rust-toolchain.toml`, `.cargo/config.toml`, workspace members, feature sets, and CI gates; gate syntax/stdlib APIs on the crate's `rust-version` and `edition` (2024 requires Rust 1.85+). `[EDITION]` `[CARGO]` *Exit:* edition, MSRV, workspace layering, and project gate commands are stated. → [architecture-and-workspaces.md](references/architecture-and-workspaces.md), [deployment.md](references/deployment.md)
2. **Fix types, ownership, and error contracts.** Apply the DI ladder (concrete → enum → generic → newtype `dyn`), enforce domain invariants via private-field newtypes/typestates, keep wire types separate from domain types, and choose the error representation. *Exit:* every new/changed public item has a concrete signature, ownership form, and error contract. → [patterns.md](references/patterns.md), [borrowing-and-types.md](references/borrowing-and-types.md)
3. **Name the risk, then write the failing test.** Pick the owning layer from the decision table before writing code: unit for private logic, single-binary `tests/` for the public surface, `proptest` for parser/algorithm invariants, `insta`/`trybuild` for snapshots and compile-fail diagnostics, `pact` for a cross-team boundary, `doctest` for public items. *Exit:* the changed risk is named, its owning layer is stated, and the new test fails before the implementation and passes after it. → [testing.md](references/testing.md)
4. **Implement cleanly along the runtime boundary.** Stay synchronous unless real concurrent I/O justifies async; bind every spawned task to `JoinSet` or `TaskTracker` + `CancellationToken`; verify cancel safety and futurelock freedom; harden service timeouts, body limits, pool bounds, and span propagation; isolate any `unsafe`/FFI behind a sound module boundary. *Exit:* no blocking on workers, no cancel-unsafe `select!` data loss, every `unsafe` block justified with `// SAFETY:`. → [async-and-concurrency.md](references/async-and-concurrency.md), [services-and-observability.md](references/services-and-observability.md), [unsafe-and-ffi.md](references/unsafe-and-ffi.md)
5. **Run the tier's gate, then measure what it cannot see.** Run exactly the commands of the current tier ([testing.md](references/testing.md#ci-tiers-what-runs-when)) and profile (`samply`/`dhat`/`divan`/`cargo --timings`) before optimizing. *Exit:* every command for that tier exits 0 with quoted output; no slow test sits in the PR tier. → [testing.md](references/testing.md), [performance-and-memory.md](references/performance-and-memory.md)
6. **Ship through the rails, then prove you can undo it.** Compatibility matrix, `--locked` release, distroless/static image, `audit`/`deny`/`semver-checks`; then smoke → canary → SLO-gated shift, with expand-and-contract migrations so the previous image still runs. *Exit:* smoke green on the canary, previous image pinned, rollback exercised rather than imagined. → [deployment.md](references/deployment.md), [supply-chain.md](references/supply-chain.md), [services-and-observability.md](references/services-and-observability.md)

## Quick Decisions

| Polymorphism / DI (`M-DI-HIERARCHY`) | Form |
|---|---|
| Single implementation | Concrete type |
| Closed set (e.g., native + `test-util` mock) | Enum dispatch (zero vtable, native `async fn`) |
| Caller supplies type, caller may turbofish | Named generic `fn f<T: Bound>(t: T)` |
| Caller supplies type, anonymous | `impl Trait` argument position (`impl AsRef<T>`) |
| Return concrete hidden type | `-> impl Trait` (+ `use<'a, T>` in edition 2024) |
| Break generic nesting / open runtime plugins | Newtype wrapping `Arc<dyn Trait>` (`struct DynStore(...)`) |
| Prevent external crate implementations | Sealed private supertrait |

| Error representation | Choice |
|---|---|
| Closed domain / workspace internal crate | `thiserror` typed `enum` (`#[from]` implies `#[source]`) |
| Evolving public library | Canonical opaque `struct` + private `ErrorKind` + `Backtrace` + `is_xxx()` predicates (box if large) |
| Application / CLI / server binary | `anyhow::Result` (or `eyre`) + `.with_context(...)` |
| Programming bug / violated invariant | `panic!` / `expect("invariant: ...")` — never an unhandleable `Error::Bug` |

| Concurrency & Cancellation | Choice |
|---|---|
| Default / sequential | Synchronous code |
| Scoped OS threads borrowing stack data | `std::thread::scope` |
| CPU data parallelism | Dedicated `rayon::ThreadPool` (isolated from Tokio) |
| Concurrent I/O | Async on Tokio (`rt`, `sync`, `time`, `net`, `signal`) |
| Blocking call inside async | `spawn_blocking` gated by a `Semaphore` |
| Owned scatter/gather (abort on drop) | `tokio::task::JoinSet` (`shutdown().await` to abort + wait) |
| Graceful worker drain (no abort on drop) | `tokio_util::task::TaskTracker` + `CancellationToken` + bounded `timeout` |
| Stateful I/O resource shared by callers | Tokio actor (handle + bounded `mpsc` + `oneshot` reply) |
| Read-mostly config/table snapshots | `arc_swap::ArcSwap<T>` |

| Channel | Choice |
|---|---|
| Sync bounded / MPMC | `std::sync::mpsc::sync_channel(n)` / `crossbeam_channel::bounded(n)` |
| Async back-pressure | Bounded `tokio::sync::mpsc::channel(n)` (`reserve()` for cancel safety) |
| Async request/reply | `tokio::sync::oneshot` |
| Async fan-out | `broadcast` (every event) or `watch` (latest value only) |

| Testing & Benchmarking | Choice |
|---|---|
| Layer 0, every PR | `check` + `clippy` + `fmt` + `deny`/`audit` + `semver-checks` (published libraries) — the free tier, always on |
| Which layer for this risk | Read [testing.md](references/testing.md#the-decision-table-risk-to-layer); one owning layer, no duplicate coverage |
| Service E2E | Real binary over HTTP/gRPC/queue + real deps (`testcontainers`, `#[sqlx::test]`, `wiremock`); assert side effects |
| UI E2E | Only if the Rust artifact *is* a UI (`ferridriver`/Playwright/WebDriver); ≤5 journeys |
| Slow tiers | Contract verify, fuzz, load/soak, chaos, mutation, UI E2E — nightly or weekly, never the PR gate |

| Build & Runtime Performance | Choice |
|---|---|
| Large workspace feature rebuilds | `cargo-hakari` (stable), or `.cargo/config.toml` `[resolver] feature-unification = "workspace"` behind `-Z feature-unification` (nightly) |
| Dev build speed | `debug = "line-tables-only"`, deps `debug = false`, `mold`/`wild`/`lld`, `bacon` |
| Production app allocator (measure on workload; strongly advised on musl) | `mimalloc` (`M-MIMALLOC-APPS`) or `tikv-jemallocator` (with `jemalloc_pprof`) |

## Output Contract

| Deliverable | Must contain |
|---|---|
| Source | Changed files at final paths; every public item documented (`# Errors`, `# Panics`, `# Safety` where applicable). |
| Public API table | `Symbol \| Signature \| Semantics`, one row per added or changed public item, signature copied verbatim from source. |
| Tests | A test that fails when the change is reverted, with that failure shown. |
| Command output | Quoted output of every command in the Verification Checklist for the current tier, plus the failing-before/passing-after test run. |
| Dependency and release delta | Added/removed crates with `cargo add` lines and `rust-version`; for releases, target triple, artifact path, and `cargo audit`, `cargo deny check`, `cargo semver-checks` results. |

## Guardrails

- **No `.unwrap()` in library code** — return `Result` for runtime failures, or use `.expect("invariant: ...")` only for documented programming-bug invariants. `[RAPI]` `[MSRG]`
- **No unreasoned `.clone()` or nested smart pointers in APIs** — hide `Arc`/`Mutex` inside cheaply `Clone` service handles (`M-SERVICES-CLONE`, `M-AVOID-WRAPPERS`). `[MSRG]`
- **No sync lock guard (`std::sync::Mutex`, `parking_lot`, `DashMap`) held across `.await`**, and **no blocking call on an async worker** — drop guards before `.await`, offload blocking work to semaphore-bounded `spawn_blocking`. `[TOKIO]`
- **No cancel-unsafe futures or futurelock in `select!`** — use cancel-safe APIs (`read_buf`, `write_all_buf`, `reserve()`) or spawn behind a task boundary; never `.await` locks/sends in `select!` branches while sibling `&mut` futures hold resources. `[TOKIO]` `[OXIDE]`
- **No detached unbounded tasks or un-instrumented spawns** — own tasks in `JoinSet`/`TaskTracker`, pass `CancellationToken`, bound shutdown drains with `timeout`, and attach spans via `.instrument(...)`. `[TOKIO]`
- **Bound every service boundary** — `RequestBodyLimitLayer` globally plus `DefaultBodyLimit` per route, `TimeoutLayer` (excluding SSE/WS), reverse-proxy keep-alive shorter than the configured hyper `header_read_timeout` (requires a `Timer`; `axum::serve` installs none), shared `reqwest::Client` with timeouts, bounded `PgPoolOptions`, never hold DB transactions across external HTTP calls.
- **No `unsafe` without module-level soundness proof** — `unsafe_code = "deny"` in `[workspace.lints.rust]` plus `#![forbid(unsafe_code)]` in every non-FFI crate (a member cannot override an inherited workspace lint; use `-sys`/`-ffi` crates for FFI); justify every block with `// SAFETY:`, wrap FFI exports in `catch_unwind`, and pass `miri` (or ASan/TSan for FFI). `[NOM]` `[MSRG]`
- **Additive features & centralized workspace deps** — declare deps once in `[workspace.dependencies]` with `default-features = false`; suppress lints with `#[expect(..., reason = "...")]`, never bare `#[allow]`. `[CARGO]` `[MSRG]`
- **E2E exercises the protocol, not a browser** — backend E2E drives the real binary over HTTP/gRPC/queue with real dependencies and asserts the side effects; browser automation only when the Rust artifact is itself a UI, and then at most a handful of journeys.
- **Release rails are gates, not rituals** — cross-team boundaries verified by contract on the provider side with `can-i-deploy`; no deploy without a smoke gate, a canary behind SLO gates, a pinned previous image, a drilled rollback, and paging alerts proven by injected fault.

## Review Mode

| Check | How to verify | Source |
|---|---|---|
| No bare `unwrap()` in library `src/` | grep `\.unwrap()` in `src/` excluding tests; clippy `unwrap_used` | `[RAPI]` `[MSRG]` |
| Every public item documented & doctested | `RUSTDOCFLAGS="-D warnings" cargo doc --no-deps --locked` and `cargo test --doc` | `[STYLE]` |
| Public types implement `Debug` without secret leaks | `missing_debug_implementations` + redaction unit tests on secret wrappers | `[MSRG]` |
| No sync mutex/`DashMap` guard across `.await` | Inspect `lock()` / `get_mut()` scopes in `async fn`; `clippy::await_holding_lock` | `[TOKIO]` |
| Cancel safety & futurelock in `select!` | Audit every `tokio::select!` for `read_exact`/`write_all`, `&mut fut` holding locks, or `.await` in arms | `[OXIDE]` |
| Graceful shutdown cancels SSE/workers with bounded drain | Verify `SIGTERM` + `ctrl_c` → `CancellationToken::cancel()` → bounded `TaskTracker::wait()` | `[TOKIO]` |
| Spans propagated & OTel flushed | Check `tokio::spawn` uses `.instrument(...)`; `main` shuts down OTel providers | `[MSRG]` |
| Service limits, single `reqwest::Client`, short DB txns | Check `RequestBodyLimitLayer` + `DefaultBodyLimit`, `TimeoutLayer`, `AppState` client reuse, no HTTP inside SQLx txn | `[TOKIO]` |
| `#[expect]` with reason, no stale `#[allow]` | `clippy::allow_attributes_without_reason`; grep `#\[allow\(` | `[MSRG]` |
| `unsafe` & FFI soundness | Verify `// SAFETY:` comments, `catch_unwind` on `extern "C"`, `miri` / sanitizer green | `[NOM]` `[MSRG]` |
| Trust boundary hardened | Body/depth/count caps set; secrets wrapped, never logged, redaction tested; authorization checked per object in the query; tokens validated with pinned alg + aud/iss; SSRF allowlist on user-supplied URLs | `[ASVS]` |
| Workspace deps, features & MSRV | `[workspace.dependencies]` uses `default-features = false`; `cargo hack` + MSRV CI job | `[CARGO]` `[MSRG]` |
| Test strategy honest | Every changed risk has one owning layer; contract verified at each boundary; no slow test in the PR tier | `[MSRG]` `[PACT]` |
| Resilience paths actually fire | A `turmoil`/`fail`/Toxiproxy test exists for each retry, timeout, breaker and rollback, and asserts recovery | `[MSRG]` |
| Release rails drilled | Traffic moves only after smoke; previous `sha` pinned; rollback drill recorded; each paging alert reached `firing` under injected fault | `[SRE]` |

## References

| File | Load when |
|---|---|
| [references/patterns.md](references/patterns.md) | API design, borrowing & sans-IO, newtypes/typestates/builders, DI & polymorphism ladder, canonical struct vs `thiserror` vs `anyhow` errors, panics, sealed/extension traits, serde boundary, `DropGuard`. |
| [references/borrowing-and-types.md](references/borrowing-and-types.md) | Split borrows, NLL/Polonius workarounds, self-referential structs & arenas (`slotmap`/`bumpalo`/`yoke`), graphs, variance, `'static` bounds, HRTB `for<'a>`, GATs, Rust 2024 `+ use<..>`, `dyn`-compatibility & upcasting, interior mutability matrix. |
| [references/async-and-concurrency.md](references/async-and-concurrency.md) | Sync-first & `rayon` isolation, Tokio features, `Send` across `.await`, `JoinSet` vs `TaskTracker`, `CancellationToken`, cancel safety (RFD 400), futurelock (RFD 609), `Pin`/`pin_project_lite`, bounded streams, Tokio actors, `DashMap` traps, cooperative yielding, channels, async traits/closures, atomics & memory orderings. |
| [references/architecture-and-workspaces.md](references/architecture-and-workspaces.md) | Large flat workspaces (`crates/`/`libs/`), crate splitting & layering, `[workspace.lints]` & `#[expect]`, compile/link profiling (`--timings`, `cargo-llvm-lines`, `mold`/`wild`, `cargo-hakari`, de-monomorphization, `build.rs`), `cargo xtask`, `macro_rules!` & 3-crate proc-macro architecture. |
| [references/services-and-observability.md](references/services-and-observability.md) | Hardened `axum`/`tower`/`tonic` servers (body limits, keep-alive alignment, timeouts, `ServiceBuilder` order, 503 load shedding, graceful shutdown), shared `reqwest::Client` & retries, `sqlx` pools/offline/outbox/`PgListener`/cache races, `tracing` + OpenTelemetry + `/livez`/`/readyz`, RED/saturation metrics & label cardinality, SLO burn-rate alerts, observability acceptance by fault injection, synthetic probes, trace propagation. |
| [references/performance-and-memory.md](references/performance-and-memory.md) | Profiling (`samply`, `dhat-rs`, `tokio-console`), struct/enum layout & niches, boxing large errors/futures (`M-ASYNC-STACK-SIZE`), buffer reuse, `Box<str>`/`SmallVec`/`Bytes`/arenas, `mimalloc`/`jemalloc` (critical on musl), the scoped `Allocator` API (stabilized in Rust 1.100), fast hashers, zero-copy (`zerocopy`/`bytemuck`/`rkyv`), bounds checks, SIMD, `target-cpu`, PGO/BOLT. |
| [references/unsafe-and-ffi.md](references/unsafe-and-ffi.md) | `unsafe` policy & module soundness boundaries, aliasing (`noalias`/`UnsafeCell`), strict provenance & Tree Borrows, `MaybeUninit`, `conjure_zst`, panic safety (`DropGuard`), `-sys`/`-ffi`/`bindgen`/`cbindgen`/`cxx`, `catch_unwind` at FFI, DLL state isolation, Miri/ASan/TSan/Kani. |
| [references/security.md](references/security.md) | Trust-boundary threat model, request/parse caps and decompression depth, `secrecy`/`zeroize`/redaction, JWT alg pinning + object-level authz, Argon2id parameters, crypto/TLS policy (rustls, AEAD nonce discipline), CORS/CSRF/security headers, SSRF allowlists, `cap-std` path safety, SQL binding, `cargo geiger` and negative-path tests. |
| [references/testing.md](references/testing.md) | **The strategy spine:** Layer 0 static gates, risk→layer decision table, what not to test, CI tiering (PR/nightly/weekly), `cargo-nextest` profiles/partitioning, unit & single-binary integration/E2E (`wiremock`, `testcontainers`, `assert_cmd`, `libtest-mimic`), contract testing (`pact` / schema fixtures), third-party API stubs (`wiremock`) plus a scheduled drift probe, LLM replay with invariant assertions, protocol-level E2E and UI E2E only when the artifact is a UI, `rstest`, `insta`, `trybuild`, sans-IO `test-util` vs `mockall`, paused async time, `proptest`, `cargo-fuzz`/`arbitrary`, `mutator` and `cargo-mutants`, `loom`, `turmoil`/`fail`/Toxiproxy fault injection, load/stress/soak (`oha`/`goose`/`k6`), `cargo-hack`, `divan`/`criterion`/`gungraun`, doc tests/coverage/Miri, regression & smoke, UAT and process blind spots. |
| [references/deployment.md](references/deployment.md) | Additive Cargo features, `rust-toolchain.toml`/edition/MSRV, musl & `cargo-zigbuild`/`cross`, **compatibility matrix** (targets × libc × MSRV × middleware versions × wire schema), `cargo-chef` + distroless images, CI mechanics (`CARGO_BUILD_WARNINGS=deny`, `CARGO_INCREMENTAL=0`, archive/partition), **smoke + canary + SLO-gated shift + rollback drill**, Edition 2024 & Rust 1.85–1.100 milestones, release profiles. |
| [references/supply-chain.md](references/supply-chain.md) | `cargo add`/`tree`, Rust 1.100 `registry.global-min-publish-age` cooldowns, `cargo-audit`/`cargo-deny`/`cargo-vet`, `cargo-about` attribution, built-in `cargo::unused_dependencies` + `cargo-shear`/`udeps`/`cargo-features-manager`, `cargo-semver-checks`/`cargo-public-api`, publishing & workspace releases (`release-plz`), pre-release checklist. |

## Verification Checklist

- [ ] `cargo fmt --all -- --check` and `CARGO_BUILD_WARNINGS=deny cargo clippy --workspace --all-targets --all-features` pass cleanly. `[CLIPPY]` `[CARGO]`
- [ ] `cargo nextest run --locked --workspace` (or `cargo test --locked --workspace`) passes, the new test fails when the change is reverted, and `cargo test --doc --locked --workspace` passes. Feature combinations belong to `cargo hack`.
- [ ] `RUSTDOCFLAGS="-D warnings" cargo doc --workspace --no-deps --locked` emits no warning; libraries with features pass `cargo hack check --feature-powerset --no-dev-deps`.
- [ ] Any changed `unsafe` crate passes `MIRIFLAGS="-Zmiri-tree-borrows -Zmiri-strict-provenance" cargo +nightly miri test` (or ASan/TSan for FFI) per its tier (PR for unsafe changes, otherwise weekly/pre-release per testing.md). `[NOM]`
- [ ] `cargo audit` and `cargo deny check` pass; published libraries pass `cargo semver-checks`. `[SEC]` `[DENY]`
- [ ] Every changed risk names its owning layer; parser/codec boundaries have a `proptest` or fuzz target, cross-team boundaries a verified contract, and no slow tier was smuggled into the PR gate. `[PACT]` `[PERF]`
- [ ] An LLM integration replays a committed fixture offline, with the provider host unreachable, and asserts the schema plus the business invariants; never the prose. `[LLM]`
- [ ] For a release: compatibility matrix green, smoke gate passed on the canary, traffic shifted behind SLO gates, previous image pinned, rollback drilled, and paging alerts verified by fault injection. `[SRE]`

## Sources

| Tag | Source |
|---|---|
| `[RAPI]` | Rust API Guidelines — https://rust-lang.github.io/api-guidelines/ |
| `[REF]` | The Rust Reference — https://doc.rust-lang.org/reference/ |
| `[STYLE]` | Rust Style Guide — https://doc.rust-lang.org/style-guide/ |
| `[CLIPPY]` | Clippy — https://doc.rust-lang.org/clippy/ |
| `[CARGO]` | The Cargo Book — https://doc.rust-lang.org/cargo/ |
| `[EDITION]` | Rust 2024 Edition Guide — https://doc.rust-lang.org/edition-guide/ |
| `[ASYNC]` | Rust Async Book — https://rust-lang.github.io/async-book/ |
| `[TOKIO]` | Tokio docs — https://docs.rs/tokio/latest/tokio/ |
| `[NOM]` | The Rustonomicon — https://doc.rust-lang.org/nomicon/ |
| `[PERF]` | Rust Performance Book — https://nnethercote.github.io/perf-book/ |
| `[MSRG]` | Microsoft Pragmatic Rust Guidelines (2026.6) — https://microsoft.github.io/rust-guidelines/ |
| `[OXIDE]` | Oxide RFD 400 (Cancel Safety) — https://rfd.shared.oxide.computer/rfd/0400 · RFD 609 (Futurelock) — https://rfd.shared.oxide.computer/rfd/0609 |
| `[MATKLAD]` | Matklad: Large Rust Workspaces & Fast Rust Builds — https://matklad.github.io/2021/08/22/large-rust-workspaces.html |
| `[SEC]` | RustSec / cargo-audit — https://github.com/rustsec/rustsec |
| `[DENY]` | cargo-deny — https://embarkstudios.github.io/cargo-deny/ |
| `[PACT]` | Pact docs (Rust consumer & verifier) — https://docs.pact.io/implementation_guides/rust |
| `[SRE]` | Google SRE Workbook: SLOs, error budgets, alerting on burn rate — https://sre.google/workbook/alerting-on-slos/ |
| `[ASVS]` | OWASP Application Security Verification Standard — https://owasp.org/www-project-application-security-verification-standard/ |
| `[LLM]` | `llmposter` (OpenAI/Anthropic/Gemini stubs, SSE, failure injection) — https://docs.rs/llmposter · `wiremock` — https://docs.rs/wiremock |
