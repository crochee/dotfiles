**Load this reference when:** diagnosing runtime slowness or high memory usage, tuning struct/enum layout and async stack frames, choosing a global or arena allocator, implementing zero-copy parsing, or profiling CPU and heap allocations.

## Contents

- [Measure before optimizing](#measure-before-optimizing)
- [Memory layout, niches and async stack size](#memory-layout-niches-and-async-stack-size)
- [Heap allocations, reuse and compact types](#heap-allocations-reuse-and-compact-types)
- [Global allocators and custom Allocator API](#global-allocators-and-custom-allocator-api)
- [Collections and hashing](#collections-and-hashing)
- [Zero-copy I/O and deserialization](#zero-copy-io-and-deserialization)
- [CPU optimization, bounds checks, SIMD and PGO](#cpu-optimization-bounds-checks-simd-and-pgo)

## Measure before optimizing

Never guess hot paths — profile a release build with debug symbols (`[profile.release] debug = 1` or `[profile.bench] debug = 1`). `[PERF]` `[MSRG]`

| Question | Tool | Command / usage |
|---|---|---|
| Where is CPU time spent? | `samply` / `perf` / `cargo-flamegraph` | `samply record ./target/release/myapp` (Firefox Profiler UI) or `cargo flamegraph --release` |
| Where do heap allocations happen? | `dhat-rs` / `jemalloc_pprof` | Feature-gated `#[global_allocator]` wrapper (`dhat::Alloc`) reporting alloc count, bytes, and peak live heap |
| Why is async latency spiking? | `tokio-console` | `RUSTFLAGS="--cfg tokio_unstable"` + `console_subscriber::init()` — shows task poll times and starvation |
| Did my micro-optimization work? | `divan` / `criterion` / `gungraun` | `divan` for fast local wall-time + allocs; `gungraun` (Valgrind/instruction-count) for noiseless CI regression gates |
| Why is the binary or IR huge? | `cargo-bloat` / `cargo-llvm-lines` | `cargo bloat --release --crates` / `cargo llvm-lines --release` |

Optimize for **throughput (items per CPU cycle)** and batching rather than spinning for single-item latency (`M-THROUGHPUT`). `[MSRG]`

## Memory layout, niches and async stack size

### Struct layout and padding

- `#[repr(Rust)]` (the default) currently lets rustc reorder fields to minimize padding and use enum niches; these are implementation details, not FFI/serialization/size guarantees — use `#[repr(C)]`/`#[repr(transparent)]` or compile-time assertions at boundaries. `#[repr(C)]` preserves source field order (order largest-alignment fields first). `[REF]`
- Guard hot struct sizes with compile-time assertions so accidental regressions fail the build:
  ```rust
  const _: () = assert!(std::mem::size_of::<HotEntry>() <= 64); // fits in one cache line
  ```
- **Avoid nested heap indirection (`M-AVOID-INDIRECTION`):** Reflexively wrapping nested structs in `Arc<T>` forces sequential DRAM pointer chases. Embed small data inline and lift hot booleans/flags into the parent struct; consider Struct-of-Arrays (SoA) for tight scans. `[MSRG]`

### Enums, niches and boxing large variants

An `enum` is sized to its **largest variant** plus discriminant + alignment. `[PERF]`

- **Exploit niches:** `Option<NonZero<u64>>`, `Option<NonNull<T>>`, `Option<Box<T>>`, and `Option<bool>` take zero extra bytes (`size_of::<Option<NonZero<u64>>>() == 8`).
- **Box rare large variants:** If one variant is 256 bytes and others are 16 bytes, `Box` the large variant so every instance shrinks (`clippy::large_enum_variant`).
- **Box large `Result` error types:** `Result<T, E>` carries `max(size_of::<T>(), size_of::<E>())` on every return and `?` propagation — even on the `Ok` hot path. If `E` exceeds ~128 bytes (`clippy::result_large_err`), store `Box<ErrorInner>` inside your error struct.

### Hot async stack frames (`M-ASYNC-STACK-SIZE`)

Every `async fn` compiles into a state machine storing all locals held across `.await` points inline. Deeply nested `async fn` calls stack their state machines inside the outer future, easily producing 10–100+ KiB futures that hurt L1/L2 cache or overflow worker stacks (`clippy::large_futures`). `[MSRG]` `[PERF]`

- Drop large temporaries **before** `.await` (using a scoped block `{ let buf = ...; }` so they are not captured in the state machine).
- `Box::pin(cold_or_large_future()).await` on cold or heavyweight sub-futures (e.g., error recovery, initialization, large handshake paths) to keep the hot path's future small.

## Heap allocations, reuse and compact types

Heap allocation is the single most common runtime bottleneck in idiomatic Rust. `[PERF]`

| Pattern | Instead of | Use | Why |
|---|---|---|---|
| Reusable buffers (`M-MEM-REUSE`) | Allocating a fresh `Vec`/`String` per loop iteration | Hoist outside the loop + `.clear()`, or accept `&mut Vec<u8>` (`get_in(&mut buf)`) | Reuses heap capacity across iterations with zero allocs `[MSRG]` |
| Formatting without allocating | `format!("{a}:{b}")` inside loops | `use std::fmt::Write; buf.clear(); write!(&mut buf, "{a}:{b}")` or a `Display` wrapper struct | Eliminates temporary `String` allocations `[PERF]` |
| Known size (`M-INITIAL-CAPACITY`) | `Vec::new()` + repeated `push` | `Vec::with_capacity(n)` / `HashMap::with_capacity(n)` | Avoids log(N) reallocations and copies `[MSRG]` |
| Shrink after build (`M-SHRINK-TO-FIT`) | Retaining 2x over-allocated long-lived collections | `.shrink_to_fit()` once building finishes | Eliminates up to 50% wasted RAM `[MSRG]` |
| Immutable owned sequences (`M-BOX-DST`) | `Vec<String>` / `Vec<Vec<u8>>` for thousands of immutable items | `Box<str>`, `Box<[T]>`, or `Arc<str>` | Drops `capacity` word (16B vs 24B on 64-bit) and shrinks to exact length `[MSRG]` |
| Short strings / small arrays | `String` / `Vec<T>` when 95% of entries are tiny | `smol_str::SmolStr` / `compact_str::CompactString` / `smallvec::SmallVec<[T; N]>` | Inline stack storage eliminates heap allocs for common small cases |
| Ref-counted byte slices | `Vec<u8>` cloning across network/framing layers | `bytes::Bytes` + `bytes::BytesMut` | O(1) zero-copy slicing and sharing across tasks |
| Phase-scoped allocations | Thousands of tiny `Box`/`Vec` allocations per request/parse | Bump arena (`bumpalo::Bump`) reset once per phase | Single pointer-bump allocation, O(1) bulk deallocation `[MSRG]` |

## Global allocators and custom Allocator API

### Global allocator in production applications

Default system `malloc` varies across platforms. musl's `mallocng` is a known contention concern under multi-threaded allocation workloads; replace it in allocation-heavy multithreaded services and static-musl containers, and measure the result on your workload. `[PERF]`

| Allocator | Crate | Best for | Trade-off |
|---|---|---|---|
| **mimalloc** | `mimalloc` (`M-MIMALLOC-APPS`) | General apps & services (often 10–25% speedup on allocating workloads, strong on Windows & Linux) `[MSRG]` | Small C build dep; no built-in pprof |
| **jemalloc** | `tikv-jemallocator` | Long-running multi-threaded Linux services, musl static binaries, live heap profiling (`jemalloc_pprof`) | Slightly higher baseline RSS; Linux/macOS focused |

```rust
// In the application's main.rs ONLY — libraries NEVER set #[global_allocator].
#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;
```

### Scoped allocators (`std::alloc::Allocator`, Rust 1.100+)

Rust 1.100 stabilized the core `std::alloc::Allocator` trait with `Vec::new_in`, `Vec::with_capacity_in`, and `Box::new_in`. Use scoped allocators when hot subsystems need custom allocation locality without changing the global allocator:

```rust
let mut v: Vec<u8, std::alloc::Global> = Vec::with_capacity_in(n, std::alloc::Global);
```

  `bumpalo::Bump` does **not** implement `std::alloc::Allocator` (3.20); use `bumpalo::collections::Vec`/`String` or write a sound `unsafe impl Allocator` wrapper. A custom allocator must uphold matching deallocation semantics.

## Collections and hashing

- **Fast non-cryptographic hashers (`M-FAST-HASHER`):** `std::collections::HashMap` defaults to SipHash 1-3 for HashDoS resistance against untrusted keys. For internal maps with trusted or integer keys, switch to `foldhash::HashMap` (fast, default in modern `hashbrown`), `rustc_hash::FxHashMap` (fastest for integer/pointer keys), or `ahash::AHashMap`. **Never** use `FxHash`, `foldhash`, or `ahash` on attacker-controlled HTTP headers, query keys, or JSON fields; use SipHash or a keyed cryptographic hasher for untrusted input. `[PERF]` `[MSRG]`
- **Pick the right collection:**
  - Small sets (< ~16–32 items): linear scan over `Vec` / `SmallVec` often beats `HashMap` due to cache locality.
  - Ordered iteration / range queries / low memory overhead: `BTreeMap` (cache-friendly B-tree nodes).
  - Deterministic insertion order + O(1) lookup: `indexmap::IndexMap`.
  - Avoid `LinkedList` (pointer-chasing cache misses; `VecDeque` wins almost universally). `[PERF]`

## Zero-copy I/O and deserialization

- **Buffer every file/socket I/O:** Unbuffered `File::read`/`write` issues a syscall per call; wrap in `BufReader`/`BufWriter` (or `tokio::io::BufReader`/`BufWriter`). `[PERF]`
- **Zero-copy `serde`:** Borrow strings/bytes directly from the input buffer with `#[serde(borrow)]` (`Cow<'a, str>` handles escaped JSON strings cleanly where `&'a str` fails).
- **Zero-copy binary protocols:**
  - [`zerocopy`](https://docs.rs/zerocopy/latest/zerocopy/) / [`bytemuck`](https://docs.rs/bytemuck/latest/bytemuck/): safe, alignment- and validity-checked transmutation between byte slices and `#[repr(C)]` packet structs (zero `unsafe` in your crate).
  - [`rkyv`](https://docs.rs/rkyv/latest/rkyv/): zero-copy deserialization for archived structured data; if using `default-features = false`, enable `bytecheck` and validate untrusted bytes with `rkyv::access` (never `access_unchecked`).

## CPU optimization, bounds checks, SIMD and PGO

- **Eliminate bounds checks safely:** Prefer iterators (`zip`, `chunks_exact`, `windows`) over indexed `for i in 0..n { a[i] }`. When indexing is required, assert or re-slice once before the loop (`let slice = &buf[..n];`) so LLVM hoists the bounds check out of the loop — reach for `get_unchecked` *only* after profiling proves the check remains hot, and gate it with Miri (see [unsafe-and-ffi.md](unsafe-and-ffi.md)). `[PERF]`
- **`#[inline]` and `#[cold]` discipline:**
  - Within a single crate, LLVM already makes good inlining decisions; cross-crate calls to non-generic functions need `#[inline]` (and are automatic for generic/const functions and under Thin/Fat LTO).
  - Avoid `#[inline(always)]` except for tiny measured hot wrappers — it bloats code size and hurts instruction cache.
  - Mark error-construction and rare fallback paths `#[cold]` + `#[inline(never)]` so the happy path stays tight in the instruction cache. `[PERF]`
- **Target CPU (`M-TARGET-CPU`):** For fleet-deployed server binaries with known hardware (e.g., modern x86-64 servers), compile with `-C target-cpu=x86-64-v3` (AVX2/BMI2/FMA) in `.cargo/config.toml` rather than the 2003 x86-64 baseline. Never set `target-cpu=native` in reproducible release CI images unless the build host matches every deploy host. `[MSRG]`
- **SIMD:** Rely on LLVM auto-vectorization on simple contiguous loops first (verify with `cargo-show-asm`). For explicit runtime-dispatched SIMD on stable Rust, use `pulp` (`Arch::dispatch` / `#[pulp::with_simd]`) or manual `#[target_feature]` functions dispatched with `is_x86_feature_detected!`/`multiversion`; `wide` is build-time-only, and portable `std::simd` remains nightly-only on 1.100.
- **PGO and BOLT:** For CPU-bound servers, compilers, or databases, Profile-Guided Optimization (`-Cprofile-generate` → representative workload → `llvm-profdata merge` → `-Cprofile-use`, automated via [`cargo-pgo`](https://github.com/Kobzol/cargo-pgo)) routinely yields 5–15% speedup with zero source changes. BOLT in `cargo-pgo` is experimental and needs `llvm-bolt`/`merge-fdata`/LLVM tooling; measure it separately. `[PERF]`
