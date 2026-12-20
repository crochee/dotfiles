**Load this reference when:** wiring Cargo features, pinning toolchains and MSRV, cross-compiling, declaring a compatibility matrix, building multi-stage container images, designing tiered CI, shipping a canary with rollback, migrating to Rust 2024+, or tuning release profiles. (For workspace layout, workspace lints, and compile-time optimization, see [architecture-and-workspaces.md](architecture-and-workspaces.md); for what each test layer means, see [testing.md](testing.md).)

## Contents

- [Cargo features](#cargo-features)
- [Toolchain, edition and MSRV](#toolchain-edition-and-msrv)
- [Cross-compilation](#cross-compilation)
- [Compatibility matrix](#compatibility-matrix)
- [Container image](#container-image)
- [CI pipeline](#ci-pipeline)
- [Smoke tests, canary and rollback](#smoke-tests-canary-and-rollback)
- [Edition 2024 and Rust 1.85–1.100 milestones](#edition-2024-and-rust-1851100-milestones)
- [Release profile and binary size](#release-profile-and-binary-size)

## Cargo features

Features are **additive**: enabling one must never disable functionality, and any combination must compile and remain semver-compatible. Model optional `std` support as a `std` feature that *enables* `std`, never as a `no_std` feature that removes it. `[CARGO]` `[MSRG]`

- `default-features = false` only holds if **every** crate in the dependency graph sets it — one omission re-enables defaults through Cargo feature unification.
- Feature names avoid placeholder prefixes (`serde`, not `use-serde` or `with-serde`; `C-FEATURE`). `[RAPI]`
- A feature-gated public item is still public API: removing it is a breaking change.
- Always test combinations with `cargo hack check --feature-powerset --no-dev-deps` — a feature that only builds with defaults is broken.
- Use features for *capabilities* (`test-util`, `tls-rustls`, `metrics`), and separate crates for independently usable components. `[MSRG]`

```toml
[features]
default = ["std"]
std = []
test-util = []   # feature-gate mocks & test helpers (M-TEST-UTIL)
```

## Toolchain, edition and MSRV

Three distinct controls: `edition` selects language idioms (2024 requires Rust 1.85+ and enables `resolver = "3"`), `rust-version` declares the MSRV Cargo enforces, and `rust-toolchain.toml` pins the development/CI toolchain (`channel`, `components = ["rustfmt", "clippy", "llvm-tools"]`, optionally `targets` for the matrix). `[CARGO]` `[EDITION]`

- **New crates target the latest edition (`M-LATEST-EDITION`)** — older editions grant zero ecosystem compatibility benefits because crates of different editions interop seamlessly. `[MSRG]`
- **MSRV policy (`M-MSRV`):** a *published library* declares the oldest channel it actually tested — at most four releases (~6 months) behind stable — and raising it is a **minor** bump; a *deployed application* sets `rust-version` to the channel in `rust-toolchain.toml`. A stale value is not free: `resolver = "3"` will then select dependencies old enough to satisfy it, costing you security fixes. `[MSRG]`
- **Verify the dependency graph:** `rust-version` is a claim; prove it with a CI job on that exact toolchain plus `resolver = "3"` (MSRV-aware resolver). `cargo msrv verify` automates the bisect.
- **Gate unstable features:** anything nightly-only (`miri`, `cargo-fuzz`, parallel frontend, Cranelift backend) stays in its own CI job so the stable gate never depends on it.

## Cross-compilation

- **Linux musl static binaries:** Rust's musl targets ship self-contained libc and CRT objects (`rustup target add x86_64-unknown-linux-musl` + `cargo build --release --target x86_64-unknown-linux-musl`). **Critical production note:** musl's default allocator (`mallocng`) has severe multi-threaded lock contention — pair static musl services with `mimalloc` or `tikv-jemallocator` (see [performance-and-memory.md](performance-and-memory.md#global-allocators-and-custom-allocator-api)).
- **Targeting older glibc / cross-OS builds:** Use [`cargo-zigbuild`](https://github.com/rust-cross/cargo-zigbuild) (targets a specific glibc, e.g. `x86_64-unknown-linux-gnu.2.28`) or [`cross`](https://github.com/cross-rs/cross) for full containerized toolchains.
- **Avoid OpenSSL in cross-builds:** Prefer pure-Rust TLS (`rustls` + `aws-lc-rs` / `ring`) over `openssl-sys` to eliminate host C-library version coupling.
- **Verify the artifact, not the build log:** `file target/.../myapp` (static vs dynamic), `ldd` (empty for static), and one `--version` execution in a scratch container of the target base image.

## Compatibility matrix

A support claim is only real if CI runs it. Every axis below is a **matrix dimension** with an owner and a gate; an axis nobody runs is not supported, it is hoped for.

| Axis | Dimensions | How to run it | Gate |
|---|---|---|---|
| **Target triple / libc** | `x86_64-unknown-linux-gnu` (+ glibc floor), `x86_64-unknown-linux-musl`, `aarch64-unknown-linux-gnu/musl`, `aarch64-apple-darwin`, `x86_64-pc-windows-msvc` | CI `strategy.matrix.target` with `cargo zigbuild`/`cross`; `cargo check --target` for check-only lanes | Release tier |
| **MSRV** | the exact `rust-version` | Dedicated job on `cargo +$MSRV check --locked --workspace` (combination coverage is `cargo hack`'s job) | Every PR |
| **Feature powerset** | each feature alone + full combinations + `--no-default-features` | `cargo hack check --feature-powerset --no-dev-deps` | Every PR for changed crates |
| **Middleware versions** | e.g. Postgres 15/16/17, MySQL 8.x LTS, Redis 7.x, Kafka 3.x — the majors you support | `testcontainers` image tag as an env var (`PG_IMAGE`), CI matrix sets it; run the DB-touching integration suite per version | Merge/nightly |
| **TLS / runtime variants** | `rustls` vs `native-tls`, `tokio` flavors, `no_std` targets if claimed | Feature matrix + a smoke build per variant | Merge/nightly |
| **WASM / embedded targets** | `wasm32-unknown-unknown`, `thumbv*-none-eabi` where claimed | `cargo check --target` (link and run only when the platform supports it) | Merge/nightly |
| **Public API (libraries)** | previous published version vs current | `cargo semver-checks` | Every PR |
| **Wire schema** | previous release's payload fixtures | Golden fixtures in `tests/fixtures/`, `buf breaking` (protobuf), `oasdiff breaking` (OpenAPI); see [testing.md](testing.md#contract-testing) | Every PR |

```yaml
# The image tag is the only thing the matrix changes: keep it an env var, not a literal.
strategy:
  matrix:
    pg: ["postgres:15-alpine", "postgres:16-alpine", "postgres:17-alpine"]
env:
  PG_IMAGE: ${{ matrix.pg }}
```

Rules: keep the matrix honest (drop versions you no longer support in the same PR that drops the claim); pin every image to a digest or a minor tag, never `latest`; and record the matrix result with the release so "supported" has evidence.

## Container image

Build in one stage and ship only the binary in a minimal runtime stage. Use [`cargo-chef`](https://github.com/LukeMathWalker/cargo-chef) so the dependency build layer caches cleanly across workspace path deps, proc-macros, and build scripts:

```dockerfile
# syntax=docker/dockerfile:1
ARG RUST_VERSION=1.100
ARG DISTROLESS=gcr.io/distroless/cc-debian13:nonroot

FROM rust:${RUST_VERSION}-slim AS chef
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked --mount=type=cache,target=/var/lib/apt,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends gcc make perl m4 && rm -rf /var/lib/apt/lists/*
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    cargo install cargo-chef --version 0.1.78 --locked
WORKDIR /build

FROM chef AS planner
COPY . .
RUN cargo chef prepare --recipe-path recipe.json

FROM chef AS cacher
COPY --from=planner /build/recipe.json recipe.json
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    cargo chef cook --release -p myapp --bin myapp --recipe-path recipe.json

FROM cacher AS builder
COPY . .
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    cargo build --release --locked -p myapp && mkdir -p /build/data /build/tmp && chmod 0755 /build/data /build/tmp

FROM ${DISTROLESS}
COPY --chown=65532:65532 --from=builder /build/target/release/myapp /usr/local/bin/myapp
COPY --chown=65532:65532 --from=builder /build/data /data
COPY --chown=65532:65532 --from=builder /build/tmp /tmp
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/myapp"]
```

- **COPY . . includes `.cargo/config.toml` in every build stage** so `target-cpu`, aliases, and build settings used by profiling/CI are actually applied; also copy `rust-toolchain.toml` if present. Pin `cargo-chef` (e.g. `0.1.78`); with Cargo 1.100, `cargo install --locked` is redundant because published `.crate` tarballs carry a lockfile.
- **Match libc between builder and runtime:** pair Debian 13 builder (`rust:*-slim`) with `cc-debian13`, or build static musl and ship `FROM scratch`. Measure the allocator on your workload; mimalloc/jemalloc are strongly recommended for allocation-heavy multithreaded services and static-musl containers. Mismatched glibc fails at startup with `GLIBC_2.x not found`.
- **Use `cc`, not `base`:** Distroless `cc` includes `libgcc_s`/`libstdc++` needed by unwinding and native allocators.
- **Non-root uid 65532 + pre-created dirs:** Distroless has no shell — create writable dirs in `builder` and transfer with `COPY --chown=65532:65532`.
- **Exec-form `ENTRYPOINT`, handle `SIGTERM`, and expose `/livez` + `/readyz`:** Never install `curl` in runtime images just for `HEALTHCHECK`.
- **Tag immutably:** push `sha-<git-sha>` (and optionally a digest-pinned semver tag); a mutable `latest` cannot be rolled back to because you no longer know what it was.
- **Make the artifact attestable:** `cargo auditable build` (dependency list inside the binary), `cargo cyclonedx` (SBOM), `cosign sign`/`attest`, and `RUSTFLAGS="--remap-path-prefix=$PWD=/build"` with `SOURCE_DATE_EPOCH` for byte-stable rebuilds — see [supply-chain.md](supply-chain.md#provenance-sbom-and-signing).
- **Align shutdown with the orchestrator:** `terminationGracePeriodSeconds` must exceed the `preStop` delay plus the drain limit, `preStop: sleep 5` lets endpoint removal propagate before `SIGTERM`, and a PodDisruptionBudget keeps a node drain from taking every replica. A drain bound larger than the grace period is a `SIGKILL` in production.
- **Exclude `target/` and secrets in `.dockerignore`.**

## CI pipeline

Baseline jobs (`lint`, `test`, `docs`, `msrv`, `security`, plus `semver`/`features` for published libraries) with least-privilege `permissions: { contents: read }`, `CARGO_BUILD_WARNINGS=deny` (Rust 1.97+ — never invalidates the cache, unlike `RUSTFLAGS=-Dwarnings`), and an optional `CARGO_INCREMENTAL=0` (Cargo 1.99+ already disables incremental builds by default when `CI` is set, so keeping it is harmless but no longer required). Which *tests* run in which tier is policy, defined in [testing.md](testing.md#ci-tiers-what-runs-when); this section is the mechanics.

```yaml
name: CI
on: [push, pull_request]
permissions: { contents: read }
concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
env:
  CARGO_TERM_COLOR: always
  CARGO_INCREMENTAL: 0
  MSRV: "1.99"        # keep in sync with [workspace.package] rust-version; derive via cargo metadata for one source of truth
jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: Swatinem/rust-cache@v2
      - run: cargo fmt --all -- --check && CARGO_BUILD_WARNINGS=deny cargo clippy --workspace --all-targets --all-features
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: Swatinem/rust-cache@v2
      - uses: taiki-e/install-action@nextest
      - run: cargo nextest run --profile ci --locked --workspace
      # feature combinations are covered by `cargo hack`; `--all-features` here would hide broken ones
      - run: cargo test --doc --locked --workspace
  docs:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: Swatinem/rust-cache@v2
      - run: RUSTDOCFLAGS="-D warnings" cargo doc --workspace --no-deps --locked
  msrv:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - run: rustup toolchain install $MSRV --profile minimal --component clippy
      # the job proves the claim in [workspace.package] rust-version; the env var is the only pin
      - run: cargo +$MSRV check --locked --workspace
  semver:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: taiki-e/install-action@cargo-semver-checks
      - run: cargo semver-checks
  features:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: Swatinem/rust-cache@v2
      - uses: taiki-e/install-action@cargo-hack
      - run: cargo hack check --feature-powerset --no-dev-deps
  security:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: taiki-e/install-action@cargo-audit
      - run: cargo audit
      - uses: taiki-e/install-action@cargo-deny
      - run: cargo deny check
```

- **Cache Cargo caches and dependency artifacts, not a hand-rolled whole `target/`:** `Swatinem/rust-cache@v2` caches `~/.cargo` and `./target` dependency artifacts keyed by lockfile/rustc and prunes stale entries; a raw `actions/cache` over all of `target/` restores stale artifacts and costs more than it saves.
- **Split compile from test** when the suite is slow: one job produces `cargo nextest archive`, execution jobs consume it — a failed test then needs no rebuild.
- **Matrix jobs** (target, middleware version, TLS variant) use `fail-fast: false` for diagnostics and a `continue-on-error: false` release gate separately, so a red lane is never silently tolerated.
- **Release-only gates:** contract `can-i-deploy`, image build + trivy/Grype scan, and the smoke suite from the next section; `cargo semver-checks` and feature-powerset checks run on PRs for published libraries.
- **Never let the security job be advisory:** an ignored advisory needs a written comment and an expiry date (see [supply-chain.md](supply-chain.md#auditing-the-dependency-graph)).
- **Cancel superseded PR runs, and merge through a queue:** `concurrency` cancels in-progress runs on new pushes; a merge queue re-runs the gate on the merge result, so a green PR plus a green main still cannot produce a red main.

## Smoke tests, canary and rollback

A deploy is complete only when the new version has proven itself on live traffic and can be undone without a code change. The pipeline is the same for every release:

```mermaid
flowchart LR
  A[Build + sign image<br/>sha tag] --> B[Migrations<br/>expand phase]
  B --> C[Deploy canary<br/>1 replica / 1%]
  C --> D{Smoke gate<br/>livez readyz<br/>read write dep trace}
  D -- fail --> R[Abort: no traffic shifted]
  D -- pass --> E[Shift 10% → 50%]
  E --> F{SLO gate<br/>5xx, p99, saturation<br/>burn rate}
  F -- breach --> W[Rollback: previous sha<br/>keep expanded schema]
  F -- ok --> G[Shift 100%<br/>observe one window]
  G --> H[Migrations<br/>contract phase]
```

1. **Pre-deploy prerequisites.** Migrations are **expand-and-contract**: add nullable columns/tables/indexes first, ship code that writes both shapes or tolerates both, and only drop the old shape in a later release. The new binary must run against the schema the *previous* binary also still understands, or rollback is impossible.
2. **Canary to a small slice.** One replica, one zone, or a 1% weighted route. Keep the previous image tagged and pinned (`sha-<previous>`); a rollback that requires a rebuild is not a rollback.
3. **Smoke gate before shifting traffic.** Run the suite defined in [testing.md](testing.md#regression-and-smoke-testing) and abort the rollout if it fails.
4. **Progressive shift with automatic SLO gates.** 1% → 10% → 50% → 100%, each step gated on error rate, p99 latency, saturation, and error-budget burn (see [services-and-observability.md](services-and-observability.md#slos-alerts-and-observability-acceptance)). Automate the abort: a human noticing is a hope, a burn-rate threshold is a gate.
5. **Rollback is a first-class path.** `kubectl rollout undo` / re-point the service to the previous `sha` tag, with feature flags defaulting **off** so a bad path can be disabled without a deploy. Because migrations are forward-only in most setups, "rollback" usually means *roll forward the fix*; the expand/contract window is what buys you a working previous binary either way.
6. **Drill it.** In staging, deploy a version that fails its smoke gate and confirm the pipeline aborts before traffic shifts; then roll back a healthy canary and confirm the previous version serves against the current schema. Record the drill like a test result — an untested rollback is a plan, not a capability.
7. **Contract phase.** After the new version has held for a full observation window, drop the deprecated column/table/route in a separate release. Never combine the drop with the code change that stopped using it.

## Edition 2024 and Rust 1.85–1.100 milestones

### Migrating to Edition 2024

Run `cargo fix --edition`, set `edition = "2024"` in `Cargo.toml`, run `cargo test`, then re-run `cargo fix --edition`. Key breaking changes: `[EDITION]`

| Change | Impact |
|---|---|
| RPIT lifetime capture | `-> impl Trait` captures all in-scope lifetimes/types; narrow with `+ use<'a, T>` |
| `if let` & tail-expression temporary scopes | Scrutinee drops before `else`; block tail temporaries drop before locals |
| `unsafe extern` & `#[unsafe(...)]` | `unsafe extern "C" { ... }`, `#[unsafe(no_mangle)]`, `#[unsafe(export_name)]` |
| `unsafe_op_in_unsafe_fn` & `static mut` refs | Explicit `unsafe {}` inside `unsafe fn`; `&static mut` denied (use atomics / `SyncUnsafeCell`) |
| `gen` keyword & `Box<[T]>: IntoIterator` | `gen` reserved; `Box<[T]>` iterates by value; `rustfmt` 2024 style updates |

### Key stable milestones (gate on crate `rust-version`)

| Version | Notable stable capability |
|---|---|
| **1.81 / 1.84** | `#[expect(lint, reason = "...")]`; strict provenance pointer APIs (`.addr()`, `.with_addr()`); `resolver = "3"` |
| **1.85** | Rust 2024 edition; `async` closures (`async \|\| {}`) |
| **1.86** | Trait upcasting (`dyn Sub` → `dyn Super`); `get_disjoint_mut` on slices & `HashMap` |
| **1.88** | `let` chains in `if`/`while` (edition 2024) |
| **1.90** | `rust-lld` default linker on `x86_64-unknown-linux-gnu` |
| **1.91** | `str::floor_char_boundary` / `ceil_char_boundary` |
| **1.97** | `CARGO_BUILD_WARNINGS=deny` / `[build] warnings = "deny"` — deny warnings without `RUSTFLAGS` cache invalidation |
| **1.99** | `extern "C"` / `extern "C-unwind"` variadic function definitions (`...` → `VaList`, `VaArgSafe`); `Box::into_non_null`/`from_non_null`; `String::from_utf8_lossy_owned`; `size_of_val_raw`/`align_of_val_raw`; guidance against round-trip unleaking after `Box::leak` |
| **1.100** | Never type `!` (`Infallible = !`); `std::alloc::Allocator` (`Vec::new_in`, `Box::new_in`); `core::mem::DropGuard`; `conjure_zst`; `[lints.cargo] unused_dependencies`; `.cargo/config.toml` `[registry] global-min-publish-age`; build-dir layout v2 |

## Release profile and binary size

```toml
[profile.release]
lto = "thin"          # strong cross-crate optimization without full LTO's RAM spike
codegen-units = 1     # best optimization & smallest binary (slower release builds)
strip = "symbols"     # strip symbol tables from release artifacts (keep debug = 1 in a separate `profiling` profile)
panic = "abort"       # smaller binary — ONLY when no code needs catch_unwind, per-request panic recovery, or an error status from an exported ABI
overflow-checks = true # deliberate fail-fast on wraparound (default off in release); see the note below

[profile.profiling]
inherits = "release"
debug = 1
strip = "none"
```

- Measure size contributors with `cargo bloat --release --crates` (estimates; non-WASM) and compile fleet apps with `-C target-cpu=x86-64-v3` (see [performance-and-memory.md](performance-and-memory.md#cpu-optimization-bounds-checks-simd-and-pgo)). `[PERF]` `[MSRG]`
- Always build release binaries with `--locked` from a committed `Cargo.lock` for reproducible artifacts; omit `Cargo.lock` in pure published library repos. `[CARGO]`
- Keep the `profiling` profile with free debug symbols; it is what makes `samply`, `perf`, and core dumps usable in production without shipping symbols in the release image.
- **Decide `overflow-checks` explicitly.** Release defaults to `false`, so a wraparound in a counter, length, or id becomes silent corruption. Enabling it costs roughly 1–3% on arithmetic-heavy code and nothing measurable on I/O-bound services; under `panic = "abort"` an overflow then becomes a restart, so choose per service instead of copying a template.
