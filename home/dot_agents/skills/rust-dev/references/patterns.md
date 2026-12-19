**Load this reference when:** designing a crate's public API, choosing ownership/borrowing signatures, modeling domain invariants with newtypes/typestates/builders, designing library vs application error types, or setting serialization boundaries.

## Contents

- [Borrow before you own and sans-IO interfaces](#borrow-before-you-own-and-sans-io-interfaces)
- [Strong types, newtypes and parse-don't-validate](#strong-types-newtypes-and-parse-dont-validate)
- [Typestate and builder patterns](#typestate-and-builder-patterns)
- [The DI and polymorphism ladder](#the-di-and-polymorphism-ladder)
- [Error architecture: libraries, apps and panics](#error-architecture-libraries-apps-and-panics)
- [Enums, exhaustive matching and modern control flow](#enums-exhaustive-matching-and-modern-control-flow)
- [Cow and fallible iteration](#cow-and-fallible-iteration)
- [Coherence, extension traits and sealed traits](#coherence-extension-traits-and-sealed-traits)
- [Minimal public surface and API hygiene](#minimal-public-surface-and-api-hygiene)
- [The serialization boundary](#the-serialization-boundary)
- [RAII rollback with DropGuard](#raii-rollback-with-dropguard)

## Borrow before you own and sans-IO interfaces

Take `&str` / `&[T]` parameters and return borrowed data unless the callee must own it; ownership transfer is a decision, not a default. `[RAPI]`

- **Accept `impl AsRef<T>` in functions (not structs):** `impl AsRef<str>` covers `String`, `&str`, and `Cow<'_, str>`; `impl AsRef<Path>` covers `Path`, `PathBuf`, `&str`, and `OsStr` (`Path` never implements `AsRef<str>`). For range inputs, accept `impl RangeBounds<T>` over `(usize, usize)`. `[MSRG]`
- **Byte-index slicing of `str` panics off a UTF-8 boundary** — use `str::get`, or `floor_char_boundary`/`ceil_char_boundary` (Rust 1.91+). `[REF]`
- **Sans-IO design (`M-IMPL-IO`):** Keep parsing, protocol state machines, and domain logic decoupled from `File`/`TcpStream` by taking `impl std::io::Read`/`Write` or `&[u8]` — yields N×M composability and deterministic unit testing without sockets or disks. `[MSRG]`
- **Naming conventions (`C-CONV`, `M-WEASEL-WORDS`, `M-SHORT-NAMES`):** Follow `as_` (cheap borrow), `to_` (expensive/allocating conversion), `into_` (consuming conversion). Keep names short (`foo::Id`, not `foo::FooId`) and avoid OO weasel words (`Manager`, `Factory`, redundant `Service`). `[RAPI]` `[MSRG]`

## Strong types, newtypes and parse-don't-validate

Use the strongest stdlib type first (`PathBuf` over `String` for OS paths, `Duration` over `u64` milliseconds, `IpAddr` over `String`). For domain invariants (non-empty strings, valid ports, bounded percentages, tenant IDs), wrap in a **private-field newtype** that validates once at construction (`M-STRONG-TYPES-GUARD`): `[MSRG]`

```rust
use std::num::NonZeroU16;

/// A TCP port that can never be zero: the invariant is the type.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Port(NonZeroU16);

impl Port {
    /// Infallible: the caller already holds a `NonZeroU16`.
    pub const fn from_nonzero(value: NonZeroU16) -> Self { Self(value) }
    pub const fn get(self) -> u16 { self.0.get() }
}

/// Typed error — a public API never returns `Result<T, &'static str>`.
#[derive(Debug)]
pub struct InvalidPort;

impl std::fmt::Display for InvalidPort {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("port must be non-zero")
    }
}
impl std::error::Error for InvalidPort {}

impl TryFrom<u16> for Port {
    type Error = InvalidPort;
    fn try_from(value: u16) -> Result<Self, Self::Error> {
        NonZeroU16::new(value).map(Self).ok_or(InvalidPort)
    }
}
```

- Conversions from weaker types into a constrained newtype implement `TryFrom`/`FromStr`, never infallible `From`.
- Do **not** implement `Deref<Target = Inner>` on domain newtypes just to inherit methods — it breaks encapsulation and makes method resolution surprising; expose intentional methods or `AsRef<Inner>`.

## Typestate and builder patterns

- **Typestate:** Encode lifecycle transitions (e.g., `Connection<Disconnected>` → `Connection<Authenticated>`) as zero-sized marker types (`PhantomData<S>`) so invalid call sequences fail to compile instead of panicking at runtime. Keep typestates shallow (1 parameter) so callers are not burdened by nested generics (`M-SIMPLE-ABSTRACTIONS`).
- **Builders (`M-INIT-BUILDER`, `M-BUILD-RESULT`):** Use a builder when construction takes >3–4 parameters or optional config. Keep per-field setters **infallible** and perform all validation (including cross-field checks) in a single `.build() -> Result<T, BuildError>` — or derive compile-time-checked builders with [`bon`](https://bon-rs.com/). `[MSRG]`

```rust
let client = Client::builder()
    .endpoint("https://api.example.com")
    .timeout(std::time::Duration::from_secs(5))
    .build()?; // single fallible validation point
```

## The DI and polymorphism ladder

Follow the escalation ladder rather than importing interface-heavy OOP (`M-DI-HIERARCHY`): `[MSRG]`

1. **Concrete type** — default when only one production implementation exists.
2. **Enum dispatch** — when variants are a closed set (e.g., native + `#[cfg(feature = "test-util")]` mock, or 2–3 backends). Zero vtable, supports `async fn` and generics natively.
3. **Generics (`impl Trait` / `<T: Bound>`)** — when callers supply custom implementations and the generic does not nest visibly on service structs. Use named `<T: Bound>` when callers may turbofish; `impl Trait` when anonymous. Multiple bounds (`impl Display + Clone`) are one anonymous parameter. `[REF]`
4. **`dyn Trait` behind a newtype** — when generics would cause nested types (`Service<Backend<Store>>`, forbidden by `M-SIMPLE-ABSTRACTIONS`) or compile-time monomorphization bloat, or an open runtime plugin set is required. Wrap `Arc<dyn Store>` inside a concrete struct (`struct DynStore(Arc<dyn Store>)`) so smart pointers never leak into public APIs (`M-AVOID-WRAPPERS`). `[MSRG]`

**Cheaply cloneable services (`M-SERVICES-CLONE`):** Service handles (`Client`, `Pool`, `Store`) should wrap `Arc<Inner>` internally and derive/implement `Clone` so callers pass handles directly instead of juggling `Arc<Mutex<Client>>`. `[MSRG]`

## Error architecture: libraries, apps and panics

Choose the error representation by who consumes the crate:

| Crate role | Representation | Why |
|---|---|---|
| **Closed domain / internal crate** | `thiserror` typed `enum` | Exhaustive matching on known domain failure modes; `#[from]` implies `#[source]` `[RAPI]` |
| **Evolving public library** | Canonical opaque `struct` wrapping private `ErrorKind` + `Backtrace` + `is_xxx()` methods (`M-ERRORS-CANONICAL-STRUCTS`) | Lets you add/change internal failure causes without breaking semver, captures backtraces, exposes predicates callers can branch on `[MSRG]` |
| **Application / CLI / binary** | `anyhow::Result` (or `eyre`) + `.with_context(\|\| ...)` | Preserves full error chain and call-site context without boilerplate enums; pick one app error crate workspace-wide `[MSRG]` |
| **Zero-dependency library** | Hand-written `Display` + `std::error::Error` | Avoids proc-macro compile time when few errors exist |

```rust
use std::backtrace::Backtrace;

#[derive(Debug)]
enum ErrorKind {
    Io(std::io::Error),
    InvalidFormat,
}

/// Canonical library error: opaque struct with backtrace and branchable predicates.
#[derive(Debug)]
pub struct StorageError {
    inner: Box<StorageErrorInner>, // boxed to keep Result<T, E> small on the Ok hot path
}

#[derive(Debug)]
struct StorageErrorInner {
    kind: ErrorKind,
    backtrace: Backtrace,
}

impl StorageError {
    pub fn is_io(&self) -> bool { matches!(self.inner.kind, ErrorKind::Io(_)) }
    pub fn is_retryable(&self) -> bool { self.is_io() }
}
```

- **Keep `Result` error types small:** Box error payloads (`Box<ErrorInner>`) whenever an error struct/enum grows large (`clippy::result_large_err`) — large errors bloat stack frames even when returning `Ok`.
- **Panics vs `Result` (`M-PANIC-IS-STOP`, `M-PANIC-ON-BUG`, `M-PANIC-MESSAGE`):**
  - Return `Result` for all expected runtime/external failures (I/O, bad input, network, permissions).
  - Panic on **detected programming bugs / broken invariants** (never invent an unhandleable `Error::Bug` variant), always with an actionable message via `.expect("invariant: ...")` or `assert!(cond, "got {x}")`.
  - Never use `catch_unwind` in libraries to continue after panics — a caught panic can leave invariants torn. The one legitimate call site is an `extern "C"` export, which must not unwind into foreign code (see [unsafe-and-ffi.md](unsafe-and-ffi.md#ffi-architecture--sys--ffi-and-cc-interop)). `[MSRG]`

## Enums, exhaustive matching and modern control flow

- Model states as an enum and let exhaustiveness checking catch missing cases. `[RAPI]`
- `#[non_exhaustive]` only affects **downstream** crates (requiring a wildcard `_` arm); inside the defining crate matching remains exhaustive. `[REF]`
- **Modern idioms (gate each on the crate's `rust-version`):**
  - `let` chains (edition 2024, Rust 1.88+): `if let Some(user) = auth && user.is_active() { ... }` eliminates rightward match drift.
  - `if let` match guards (Rust 1.95+): `Event::Msg(raw) if let Ok(parsed) = parse(raw) => ...` binds in the guard instead of nesting a second `match`.
  - Never type `!` (Rust 1.100+): now nameable anywhere, so `Result<T, !>` is the canonical infallible signature; `std::convert::Infallible` became an alias of `!`. The same release changed never-type fallback from `()` to `!` on all editions and removed the `dependency_on_unit_never_type_fallback` migration lint — expect rarer inference regressions and the `method_call_on_diverging_infer_var` future-incompatibility warning.

## Cow and fallible iteration

- **`Cow<'_, str>` / `Cow<'_, [u8]>`:** Accept `&str` and return `Cow<'_, str>` when the common path returns input unchanged (`Cow::Borrowed(s)`) and only rare rewrites allocate (`Cow::Owned(next)`). `[RAPI]`
- **Fallible iteration:** Chain iterator adapters and collect once (`collect::<Result<Vec<_>, _>>()`), or use `try_fold` / `try_for_each` (returning `Result`, stopping at the first `Err`) with pre-allocated capacity. `[STYLE]`

```rust
fn parse_all(fields: &[&str]) -> Result<Vec<u32>, std::num::ParseIntError> {
    fields.iter().try_fold(Vec::with_capacity(fields.len()), |mut acc, field| {
        acc.push(field.parse::<u32>()?);
        Ok(acc)
    })
}
```

## Coherence, extension traits and sealed traits

- **Orphan rule:** You may implement `Trait` for `Type` only if either `Trait` or `Type` is defined in your crate. Workarounds: wrap the foreign type in a local newtype, or define a local **extension trait** (`pub trait StrExt { fn ... }`) implemented for the foreign type. `[REF]`
- **Sealed traits:** When a public trait must not be implemented by downstream crates (so you can add methods without breaking semver), require a private supertrait:

```rust
mod sealed {
    pub trait Sealed {}
}

/// Only types within this crate may implement `Store`.
pub trait Store: sealed::Sealed {
    fn get(&self, key: &str) -> Option<String>;
}
```

## Minimal public surface and API hygiene

- **Private modules + explicit `pub use`:** Keep modules private (`mod api;`) and re-export only intentional names (`#[doc(inline)] pub use api::{Request, Service};`). Avoid `pub use foo::*;` glob re-exports (`M-NO-GLOB-REEXPORTS`) and avoid custom `prelude` modules (`M-NO-PRELUDE`). `[RAPI]` `[MSRG]`
- **Single canonical path (`M-SINGLE-ITEM-PATH`):** Expose each public item through one path; do not re-export third-party types (`M-FOREIGN-REEXPORTS`) and avoid leaking third-party crate types in public signatures unless essential or feature-gated (`M-DONT-LEAK-TYPES`). `[MSRG]`
- **Eager common traits (`C-COMMON-TRAITS`, `M-PUBLIC-DEBUG`):** Implement `Debug` on every public type — **with a manual redacting impl and unit test** for types holding secrets/tokens/PII (`write!(f, "ApiKey([REDACTED])")`). Implement `Display` for human-readable types and errors. `[RAPI]` `[MSRG]`
- **Regular functions over associated utilities (`M-REGULAR-FN`):** Reserve associated functions on `impl T` for constructors (`new`, `from_*`); put stateless helpers as module functions. `[MSRG]`
- **Canonical doc sections (`M-CANONICAL-DOCS`):** First doc line ≤15 words; document `# Errors`, `# Panics`, `# Safety`, and `# Examples` (runnable doctest) on public items. `[MSRG]`
- **Ship the build metadata, not just the prose:** `[package.metadata.docs.rs] all-features = true` + `rustdoc-args = ["--cfg", "docsrs"]`, feature-gated items marked `#[cfg_attr(docsrs, doc(cfg(feature = "x")))]`, and `#![doc = include_str!("../README.md")]` so the crate front page and the README cannot drift.
- **Direct the compiler's error message:** `#[diagnostic::on_unimplemented(message = "...", label = "...", note = "...")]` (stable) turns "trait bound not satisfied" into an actionable error — the highest-leverage DX work in a generic API.
- **Mark the contract in the type system:** `#[must_use]` on pure or ignored-at-your-peril returns, `#[track_caller]` on panicking helpers so the panic points at the caller, `#[deprecated(since, note)]` on removals, and a `SECURITY.md` + `CHANGELOG.md` next to `README.md`.

## The serialization boundary

Keep *wire* types separate from *domain* types: derives (`Serialize`/`Deserialize`) live on wire DTOs, and `TryFrom<WireDto>` constructs validated domain types. Untrusted input uses `#[serde(deny_unknown_fields)]` so typos or unexpected keys fail closed instead of being silently dropped. [serde](https://serde.rs/)

```rust
use serde::Deserialize;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct NewAccountRequest {
    name: String,
}

pub struct Account {
    name: String,
}

#[derive(Debug)]
pub struct InvalidName;

impl std::fmt::Display for InvalidName {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("name must not be empty")
    }
}
impl std::error::Error for InvalidName {}

impl TryFrom<NewAccountRequest> for Account {
    type Error = InvalidName;
    fn try_from(r: NewAccountRequest) -> Result<Self, Self::Error> {
        let name = r.name.trim().to_string();
        if name.is_empty() { return Err(InvalidName); }
        Ok(Account { name })
    }
}
```

## RAII rollback with DropGuard

Use `core::mem::DropGuard` (stable Rust 1.100+) for scope-bound cleanup or transactional rollback across early returns, `?`, and panics — call `DropGuard::dismiss(guard)` on the commit path. (For pre-1.100 MSRVs, implement a small local `Drop` guard struct or use `scopeguard`.)
