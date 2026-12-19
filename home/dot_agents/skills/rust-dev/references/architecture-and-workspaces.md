**Load this reference when:** structuring a multi-crate Cargo workspace, deciding where to split crates, configuring workspace lints, diagnosing and speeding up compile/link times, or designing `macro_rules!` and proc-macro crates.

## Contents

- [Large workspace layout](#large-workspace-layout)
- [Crate boundaries and dependency layering](#crate-boundaries-and-dependency-layering)
- [Workspace lints and #[expect] discipline](#workspace-lints-and-expect-discipline)
- [Compile-time and link-time engineering](#compile-time-and-link-time-engineering)
- [Workspace feature unification and build caching](#workspace-feature-unification-and-build-caching)
- [Automation with cargo xtask](#automation-with-cargo-xtask)
- [Macros and proc-macro architecture](#macros-and-proc-macro-architecture)

## Large workspace layout

For workspaces from ~10k to 1M LOC, keep a **virtual root `Cargo.toml`** and a **flat `crates/` directory** where every directory name matches its package name verbatim. `[MATKLAD]` `[MSRG]`

```text
repo/
├── Cargo.toml              # virtual manifest: [workspace], [workspace.package], [workspace.dependencies], [workspace.lints]
├── Cargo.lock              # commit for apps/services and any library whose CI uses --locked (or drop --locked in library gates)
├── rust-toolchain.toml     # pinned toolchain + components (clippy, rustfmt)
├── .cargo/config.toml      # linker, target flags, registry cooldowns
├── xtask/                  # repo automation in Rust (optional)
├── crates/                 # internal crates (version = "0.0.0", publish = false)
│   ├── myapp-domain/
│   ├── myapp-storage/
│   ├── myapp-api/
│   └── myapp-server/       # composition root binary
└── libs/                   # optional: published semver crates, kept unable to depend on crates/
```

```toml
# Root Cargo.toml (virtual manifest)
[workspace]
resolver = "3"
members = ["crates/*", "xtask"]
default-members = ["crates/myapp-server"]

[workspace.package]
version = "0.1.0"
edition = "2024"
rust-version = "1.96"   # supported floor: apps mirror rust-toolchain.toml, libraries set it deliberately

[workspace.dependencies]
# Centralize versions with `default-features = false`; members opt into only what they use.
tokio = { version = "1", default-features = false }
serde = { version = "1", default-features = false }
# Intra-workspace crates declared once so members write `myapp-domain.workspace = true`.
myapp-domain = { path = "crates/myapp-domain" }
```

- **Flat beats nested** up to ~20–40 crates: Cargo's crate namespace is flat, `ls crates/` gives the whole map, and splitting or moving crates never requires inventing taxonomy folders. Beyond ~40 crates, group one level by coarse domain (`crates/server/*`, `crates/common/*`), never nest a crate inside another crate or its `src/`. `[MATKLAD]` `[MSRG]`
- **Declare every dependency once in `[workspace.dependencies]`** with `default-features = false`, including sibling crates (`sibling.workspace = true`, never `path = "../sibling"`). `[MSRG]`
- **Use `version = "0.0.0"` and `publish = false`** on internal crates so semver effort focuses exclusively on public libraries. `[MATKLAD]`
- **Keep `default-members`** pointed at the primary binary/workspace slice so bare `cargo build` does not compile unrelated binaries or test harnesses. `[CARGO]`

## Crate boundaries and dependency layering

Cargo's compilation unit is the **crate** — splitting independent modules into sibling crates unlocks parallel compilation, isolates heavy dependencies, and makes cyclic dependencies a compile error. When in doubt, split. `[MSRG]`

```text
[myapp-server (binary / composition root)]
       │                  │
       ▼                  ▼
[myapp-api (HTTP/gRPC)] [myapp-storage (SQLx/Redis)]
       │                  │
       └────────┬─────────┘
                ▼
       [myapp-domain (pure types, business rules, port traits — zero I/O deps)]
```

| Layer | Allowed dependencies | Goal |
|---|---|---|
| `*-domain` / `*-core` | `std`, `thiserror`, minimal value types (no `tokio`, `sqlx`, `axum`, `reqwest`) | Instant incremental compiles; sans-IO unit/property testing `[MSRG]` |
| `*-wire` / `*-proto` | `serde` / `prost` | Keeps derive proc-macros out of domain logic |
| `*-storage` / `*-client` | `sqlx`, `reqwest`, `tokio`, `*-domain` | Encapsulates I/O adapters and external error translation |
| `*-api` | `axum`/`tonic`, `tower`, `*-domain` | Thin transport layer: extract → validate → call domain → map response |
| `*-server` / `*-cli` | All adapters + `tracing-subscriber` + `mimalloc` | Composition root: reads config, builds pools/clients, wires DI, runs shutdown |

- **Crates vs features:** Put independently usable functionality (e.g., `client` vs `server`) in separate crates; use Cargo features only for additive capabilities that cannot stand alone (e.g., `serde` derives on domain types). `[MSRG]`
- **Avoid God crates and micro-crate sprawl:** A crate earns its existence when it has a clear dependency reduction (hiding a heavy dep like `sqlx` or `syn`), a reusable public boundary, or independent rebuild frequency.

## Workspace lints and #[expect] discipline

Define lint policy once in the root manifest and inherit in every member with `[lints] workspace = true`. `[CARGO]` `[MSRG]`

```toml
# Workspace starts every crate at "deny"; non-FFI crates add
# #![forbid(unsafe_code)] at their crate root. A member with
# [lints] workspace = true cannot override an inherited lint.
[workspace.lints.rust]
unsafe_code = "deny"
missing_debug_implementations = "warn"
redundant_imports = "warn"
redundant_lifetimes = "warn"
unused_lifetimes = "warn"
trivial_numeric_casts = "warn"

[workspace.lints.clippy]
all = { level = "warn", priority = -1 }
pedantic = { level = "warn", priority = -1 }
perf = { level = "warn", priority = -1 }
# Selective restriction lints that catch real large-codebase bugs:
allow_attributes_without_reason = "warn"
clone_on_ref_ptr = "warn"
dbg_macro = "warn"
exit = "warn"
large_futures = "warn"
map_err_ignore = "warn"
result_large_err = "warn"
todo = "deny"
undocumented_unsafe_blocks = "warn"
unwrap_used = "warn"

# Rust 1.100+: built-in Cargo manifest lints
[workspace.lints.cargo]
unused_dependencies = "warn"
```

- **Use `#[expect(lint, reason = "...")]` instead of `#[allow(...)]`** (stable since Rust 1.81): if the underlying lint stops firing after a refactor, `#[expect]` warns so stale suppressions cannot accumulate. `[MSRG]`
- **Deny warnings via Cargo, not `RUSTFLAGS`:** Rust 1.97+ supports `CARGO_BUILD_WARNINGS=deny` (or `[build] warnings = "deny"` in `.cargo/config.toml`), which enforces warning-free builds without invalidating the compiler artifact cache the way `RUSTFLAGS="-D warnings"` does. `[CARGO]`

## Compile-time and link-time engineering

Never optimize compile times blind — measure the critical path first. `[CARGO]` `[PERF]`

### 1. Measure the bottleneck

| Symptom | Diagnostic command | What it reveals |
|---|---|---|
| Slow full build / poor parallelism | `cargo build --timings` | HTML Gantt chart of long-pole crates blocking downstream units |
| Slow single-crate codegen / huge binary | `cargo llvm-lines -p mycrate \| head -30` | Monomorphized generic functions producing the most LLVM IR lines |
| Heavy third-party crate compile cost | `cargo build --timings` or `cargo tree -d` | Slow dependencies and duplicate crate versions compiled twice; `cargo bloat --release --crates` breaks down binary size |
| Slow incremental CGU | `samply record cargo build` + `-Zhuman_readable_cgu_names=yes` | Which exact codegen unit dominates backend time |
| Mystery rebuilds | `CARGO_LOG=cargo::core::compiler::fingerprint=info cargo check` | Why Cargo invalidated a crate's fingerprint (often a bad `build.rs` or env var) |

### 2. High-impact build configuration

```toml
# Root Cargo.toml — faster dev builds & smaller target/
[profile.dev]
debug = "line-tables-only"     # keeps panic backtraces; skips full DWARF

[profile.dev.package."*"]
debug = false                  # no debuginfo for third-party deps
# opt-level = 2                # uncomment selectively for crypto/image/compression deps

[profile.debugging]
inherits = "dev"
debug = true                   # opt-in full DWARF when attaching lldb/gdb
```

```toml
# .cargo/config.toml — fast linkers
# Note: Rust 1.90+ uses rust-lld by default on x86_64-unknown-linux-gnu.
[target.x86_64-unknown-linux-gnu]
linker = "clang"
rustflags = ["-C", "link-arg=-fuse-ld=mold"]   # or `wild` for fastest incremental Linux linking

[target.aarch64-apple-darwin]
rustflags = ["-C", "split-debuginfo=unpacked"] # skips dsymutil on macOS debug builds
```

### 3. Code-level compile-time levers

- **De-monomorphize cold paths (non-generic inner function):** A public function taking `impl AsRef<Path>` or `impl Read` compiles a fresh copy of its entire body for every concrete type. Delegate immediately to a private non-generic inner function:

```rust
pub fn load_config(path: impl AsRef<std::path::Path>) -> Result<Config, Error> {
    load_config_inner(path.as_ref()) // monomorphized shim is 1 line; body compiles once
}
fn load_config_inner(path: &std::path::Path) -> Result<Config, Error> { todo!() }
```

- **Use `dyn Trait` at cold architectural seams** to break generic propagation across crate boundaries (see [patterns.md](patterns.md#the-di-and-polymorphism-ladder)).
- **Isolate proc-macros and `serde`/`clap` derives** in leaf crates; avoid broad `#[derive(Serialize, Deserialize)]` on internal domain types that never cross a wire boundary.
- **Discipline `build.rs`:** Always emit explicit `println!("cargo::rerun-if-changed=<path>");` — without it, Cargo re-runs `build.rs` whenever *any* file in the package changes, busting downstream fingerprints. `[CARGO]`
- **Use `cargo check` and `bacon`** (replaces archived `cargo-watch`) for the inner edit loop; reserve full codegen/link for tests and runs.
- **Optional nightly dev accelerators:** `-Zunstable-options --jobs-frontend=8` (parallel frontend; `-Zthreads` is a deprecated alias) and `codegen-backend = "cranelift"` (`[profile.dev]`) speed up local debug iteration, with slower runtime code and nightly-only caveats. `[CARGO]`

## Workspace feature unification and build caching

When different workspace members enable different feature subsets of shared dependencies (`tokio`, `serde`, `syn`), switching between `cargo test -p crate-a` and `cargo test -p crate-b` triggers full dependency recompilation because Cargo resolves features per invocation. `[CARGO]`

| Mechanism | Toolchain | How it works |
|---|---|---|
| [`cargo-hakari`](https://docs.rs/cargo-hakari/latest/cargo_hakari/) | Stable | Generates a `workspace-hack` crate unifying common dep features across all members so every `cargo` command hits one artifact set |
| `.cargo/config.toml` `[resolver] feature-unification = "workspace"` behind `-Z feature-unification` | Nightly | Built-in Cargo workspace-wide feature unification (verify member feature independence in CI separately) |
| Build-dir layout v2 | Rust 1.100+ | Scopes intermediate artifacts under `build/<package>/<unit-id-hash>` (hash of build unit + inputs, so feature sets do not collide); tooling must use Cargo JSON messages, not paths. For shared caches across worktrees set `build.build-dir` with `{workspace-path-hash}` |
| `CARGO_INCREMENTAL=0` in CI | Stable | Optional/legacy: Cargo 1.99+ already disables incremental compilation when `CI` is set; harmless to keep for older toolchains |
| `sccache` + `Swatinem/rust-cache@v2` | Stable | Caches compiled `.rlib`/object artifacts across branches and developer machines |

## Automation with cargo xtask

Replace sprawling shell scripts and Makefiles with a workspace-local `xtask/` binary crate wired via `.cargo/config.toml` alias (`xtask = "run --package xtask --"`). `[MATKLAD]`

- Runs cross-platform (Linux/macOS/Windows) with the same Rust toolchain and strong argument parsing.
- Keep `xtask` dependencies minimal (e.g., `xshell` or `std::process::Command`) so `cargo xtask` compiles in seconds and never drags workspace dependencies into tool scripts.
- Typical `xtask` subcommands: `codegen` (checked by CI for drift), `ci` (runs the exact local gate), `dist` (cross-builds + packages artifacts).

## Macros and proc-macro architecture

Macros are a **last resort** — exhaust generics, traits, closures, and `const fn` first. Every macro adds compile-time cost, obscures IDE expansion, and risks edition-boundary breakage. `[MSRG]`

### Escalation ladder

1. **Generics / traits / `const fn`** — first choice; type-checked once at definition, great diagnostics.
2. **`macro_rules!` (declarative macro)** — when syntax repetition is unavoidable (`impl_ops!(u32, u64)`). Always qualify paths with `$crate::` and avoid deeply recursive TT-munchers (quadratic compile time). `[MSRG]`
3. **Proc-macro (`derive` / attribute / function-like)** — only when inspecting struct/enum AST fields or generating complex boilerplate.
4. **`build.rs` or `xtask` codegen** — when generating Rust from external schemas (`.proto`, OpenAPI, SQL, grammar files); prefer committed `xtask`-generated code when consumers shouldn't need codegen tools at build time.

### Production proc-macro 3-crate layout

Split any non-trivial proc-macro into three crates so transformation logic is unit- and snapshot-testable as normal Rust: `[MSRG]`

```text
crates/
├── mylib/            # umbrella crate: runtime traits + `#[doc(hidden)] pub mod _private` + `pub use mylib_proc::MyDerive;` + `trybuild` UI tests
├── mylib-proc/       # `proc-macro = true` thin shim forwarding `TokenStream` to `mylib-proc-impl`
└── mylib-proc-impl/  # regular lib using `proc_macro2` + `syn` + `quote` + `insta` expansion snapshot tests
```

- **Pin companion macro crates with exact `=x.y.z`** in the umbrella crate (`mylib-proc = "=1.2.3"`) so macro output and runtime traits never drift across semver updates. `[MSRG]`
- **Re-export third-party helper items through `#[doc(hidden)] pub mod _private`** in the umbrella crate and emit `::mylib::_private::SomeTrait` — never force downstream users to add transitive dependencies to their own `Cargo.toml`. `[MSRG]`
- **Preserve spans and return `syn::Error::to_compile_error()`** instead of `panic!()` inside proc-macros so compiler errors point directly at the offending user token.
- **Never lie about signatures or synthesize surprise public items:** A macro must not secretly turn `fn` into `async fn`, inject hidden parameters, or pollute the caller's module with undocumented types. `[MSRG]`
- **Test both expansion and failure diagnostics:** Snapshot expansions with `insta` in `*-proc-impl` and assert compile-fail error messages with `trybuild` in the umbrella crate.
