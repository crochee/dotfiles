**Load this reference when:** writing or reviewing `unsafe` Rust, building FFI (`-sys`, `-ffi`, `cxx`, `bindgen`), reasoning about aliasing/provenance/MaybeUninit/panic safety, isolating DLL state, or running Miri and sanitizers.

## Contents

- [Unsafe policy and soundness boundaries](#unsafe-policy-and-soundness-boundaries)
- [Aliasing, provenance and common UB traps](#aliasing-provenance-and-common-ub-traps)
- [Panic safety and adversarial code in unsafe](#panic-safety-and-adversarial-code-in-unsafe)
- [FFI architecture: -sys, -ffi and C/C++ interop](#ffi-architecture--sys--ffi-and-cc-interop)
- [Isolating DLL state across FFI boundaries](#isolating-dll-state-across-ffi-boundaries)
- [Verifying unsafe code: Miri, sanitizers and Kani](#verifying-unsafe-code-miri-sanitizers-and-kani)

## Unsafe policy and soundness boundaries

Set `unsafe_code = "deny"` in `[workspace.lints.rust]`, then add crate-level `#![forbid(unsafe_code)]` to every non-FFI crate; `-sys`/`-ffi` crates inherit the workspace `deny` and allow `unsafe` locally. Cargo 1.100 **cannot merge a member's `[lints.rust]` override with `[lints] workspace = true`** (`cannot override workspace.lints in lints`), and a member with only its own `[lints]` table stops inheriting all workspace lints. Only three reasons justify `unsafe`: **FFI/platform syscalls**, **measured hot-path performance** (after benchmarking), or **novel low-level abstractions** with no established safe crate (`bytemuck`, `zerocopy`, `slotmap`, `pin-project-lite`). `[NOM]` `[MSRG]`

- **All safe APIs must be sound — zero exceptions (`M-UNSOUND`):** A safe function is *unsound* if *any* sequence of safe calls (including weird trait impls or panics) can trigger undefined behavior. `[MSRG]`
- **Soundness boundary = the module, not the `unsafe {}` block:** Safe functions in the same module may mutate private fields that an `unsafe` block relies on. Isolate `unsafe` data structures into their own small module with strictly private fields so no outside code can break the invariant. `[NOM]` `[MSRG]`
- **`unsafe` means "can cause UB", never "is dangerous" (`M-UNSAFE-IMPLIES-UB`):** Do not mark `delete_database()` as `unsafe`. `[MSRG]`
- **Edition 2024 rules:** `unsafe_op_in_unsafe_fn` warns by default — wrap every unsafe operation inside an `unsafe fn` in an explicit `unsafe { ... }` block with a `// SAFETY:` comment stating the *invariant*, and document caller preconditions under `# Safety`. `[EDITION]`

```rust
use std::mem::MaybeUninit;

/// Returns the initialized prefix of `buf`.
///
/// # Safety
/// `len <= buf.len()` and the first `len` elements of `buf` must be initialized.
pub unsafe fn assume_init_prefix(buf: &[MaybeUninit<u8>], len: usize) -> &[u8] {
    debug_assert!(len <= buf.len());
    // SAFETY: Caller guarantees `len <= buf.len()` and `buf[..len]` is initialized;
    // `MaybeUninit<u8>` has identical layout to `u8`.
    unsafe { std::slice::from_raw_parts(buf.as_ptr().cast::<u8>(), len) }
}
```

## Aliasing, provenance and common UB traps

| UB category | Rule | Safe / sound practice |
|---|---|---|
| **Aliasing (`noalias`)** | `&mut T` is strictly exclusive; `&T` forbids mutation except behind `UnsafeCell<T>` | Never cast `&T` → `*mut T` to mutate unless the memory sits inside `UnsafeCell<T>`; keep raw pointers raw until the borrow ends `[NOM]` |
| **Pointer provenance** | Pointers carry provenance (which allocation and permission tag they came from); integer casts lose it | Use Strict Provenance APIs (Rust 1.84+): `.addr()`, `.with_addr(a)`, `.map_addr(f)` for pointer tagging/alignment; use `expose_provenance`/`with_exposed_provenance` only when forced by C APIs `[REF]` |
| **Uninitialized memory** | Reading or creating `&T`/`&mut T` to uninitialized bytes is instant UB (even for `u8`) | Use `MaybeUninit<T>`, initialize via `.write()` or `ptr::write`, then `.assume_init()`; never `mem::zeroed()` on types with non-zero invariants (`NonNull`, `bool`, `&T`) `[NOM]` |
| **Invalid bit patterns** | Creating invalid `bool` (not 0/1), invalid `char`, invalid enum discriminant, or null `&T` is instant UB | Validate integer tags via `match` or `try_from` before constructing enums; never `transmute` raw bytes into enums `[REF]` |
| **Alignment & dangling** | References `&T` must always be non-null, aligned, and dereferenceable | Use `ptr::read_unaligned` / `ptr::write_unaligned` on packed or wire buffers; use `NonNull<T>` + `ptr::dangling()` for empty ZSTs `[REF]` |
| **Zero-sized types (ZSTs)** | Conjuring an arbitrary ZST via `transmute` or `MaybeUninit::uninit()` is error-prone | `unsafe { std::mem::conjure_zst::<T>() }` (Rust 1.100+): requires an inhabited ZST and panics if `size_of::<T>() != 0`; never conjure `!` or uninhabited enums |
| **Ad-hoc `unsafe impl Send/Sync`** | Bypassing compiler thread-safety checks causes data races (instant UB) | Prove the type's synchronization invariant explicitly; never wrap `!Send`/`!Sync` types in a fake `AlwaysSend<T>` `[MSRG]` |

## Panic safety and adversarial code in unsafe

Any generic or callback-accepting `unsafe` abstraction must assume **adversarial safe code**: user closures, `Clone`, `Deref`, `Eq`, `Ord`, or `Drop` can panic (or return inconsistent results on repeated calls). `[NOM]` `[MSRG]`

- **Never leave a half-moved or uninitialized value reachable if a panic unwinds:** Before invoking user code, either establish a valid state first (e.g., set `vec.set_len(old_len)` before writing new elements) or install a `core::mem::DropGuard` (Rust 1.100+) so unwinding restores the invariant cleanly:

```rust
use std::mem::DropGuard;
use std::num::ParseIntError;

/// Parse every string into `nums`; on any error or panic, `nums` is left unchanged.
pub fn parse_all(nums: &mut Vec<u32>, strings: &[&str]) -> Result<(), ParseIntError> {
    let len = nums.len();
    let mut nums = DropGuard::new(nums, move |nums| nums.truncate(len));

    for s in strings {
        nums.push(s.parse()?); // `?` returns: the guard truncates on the way out
    }

    DropGuard::dismiss(nums); // commit: keep the parsed values
    Ok(())
}
```

- **Do not trust safe traits for memory safety:** An unsafe slice/buffer abstraction cannot trust `ExactSizeIterator::len()` or `Ord` consistency for bounds checks — check actual capacity/indices before dereferencing raw pointers. `[NOM]`

## FFI architecture: -sys, -ffi and C/C++ interop

Follow the ecosystem crate split (`M-FFI-NAMING`, `M-FFI-TRANSLATES`): `[MSRG]`

| Crate role | Naming | Responsibility |
|---|---|---|
| Core logic | `foo` | 100% idiomatic, safe, testable Rust; zero FFI types or `#[repr(C)]` leakage |
| C import bindings | `foo-sys` | Minimal raw `unsafe extern "C"` declarations + `build.rs` (`cc` / `pkg-config` / `bindgen`); compiles standalone |
| C export facade | `foo-ffi` | Thin translation layer (`#[unsafe(no_mangle)] pub unsafe extern "C" fn ...`) calling `foo` |

### Critical FFI rules

- **Edition 2024 syntax:** Use `unsafe extern "C" { ... }` for foreign blocks and `#[unsafe(no_mangle)]` / `#[unsafe(export_name = "...")]` for exports. `[EDITION]`
- **Never unwind across `extern "C"`:** Rust 1.81+ aborts the process if a panic reaches an `extern "C"` boundary (`panic in a function that cannot unwind`), and unwinding across the C ABI is UB. Wrap every exported `extern "C"` entry point in `std::panic::catch_unwind(AssertUnwindSafe(|| ...))` and return an error status code (or use `extern "C-unwind"` only when the foreign caller explicitly supports compatible unwinding). `[REF]`
- **Strings and ownership across C:** Use `c"literal"` (`&CStr`, stable Rust 1.77+), `CStr::from_ptr` for borrowed C strings, and `CString::into_raw` paired with an explicit `foo_free_string(ptr: *mut c_char)` calling `CString::from_raw` — **memory allocated by Rust's allocator MUST be freed by Rust**, never by C's `free()`.
- **C variadics (Rust 1.99+):** You can now *define* `extern "C"` / `extern "C-unwind"` variadic functions in Rust: `unsafe extern "C" fn f(mut args: ...)`. The `...` parameter is `std::ffi::VaList` (ABI-compatible with C `va_list`); read arguments with `next_arg::<T>()` only for types implementing `VaArgSafe` (integer/pointer types; no aggregates or floats outside C's default promotions), and record the expected argument types in `// SAFETY:`. Other ABIs still require inline assembly for variadics.
- **Do not round-trip unleak (`Box::leak`):** Rust 1.99 recommends against leaking with `Box::leak` and later reconstructing ownership to deallocate — it interacts badly with compiler optimizations and custom allocators. Use `Box::into_raw` / `Box::into_non_null` when ownership crosses a boundary, pair with the matching `from_raw` / `from_non_null`, and free through the original allocator.
- **Native escape hatches (`M-ESCAPE-HATCHES`):** Safe wrappers around OS/native handles should expose `pub unsafe fn from_native(...)`, `pub fn into_native(self)`, and `pub fn as_native(&self)` so callers can interop without forking the crate. `[MSRG]`
- **Pick established interop tools over hand-rolled FFI:**
  - C → Rust: [`bindgen`](https://docs.rs/bindgen/latest/bindgen/) (generate from C headers in `build.rs` or `xtask`).
  - Rust → C: [`cbindgen`](https://github.com/mozilla/cbindgen) (generate `.h` from `foo-ffi`).
  - Rust ↔ C++: [`cxx`](https://cxx.rs/) (compile-time checked safe bridge — strongly preferred over raw `extern "C"` shims for C++) or `autocxx`.
  - Rust ↔ Python / Node: `pyo3` / `napi-rs`.

## Isolating DLL state across FFI boundaries

When an application loads multiple Rust dynamic libraries (`cdylib` / `.so` / `.dll`), Rust compiles each DLL as an independent world with its own `static` variables, thread-locals, `TypeId`s, allocator instance, and `#[repr(Rust)]` layouts (`M-ISOLATE-DLL-STATE`). `[MSRG]`

- **Allowed across DLL boundaries:** Only portable `#[repr(C)]` types and primitives (`u32`, `*const u8` + `usize`, opaque handles freed by the owning DLL).
- **Forbidden across DLL boundaries:** `String`, `Vec<T>`, `Box<T>`, `#[repr(Rust)]` structs, `TypeId`/`dyn Any`, and runtime handles backed by statics (`tokio` runtime handles, `tracing` dispatchers). Passing them across DLLs corrupts memory or triggers UB.

## Verifying unsafe code: Miri, sanitizers and Kani

Every `unsafe` module must pass automated UB checks before merge — code review alone misses aliasing and provenance bugs. `[MSRG]`

```bash
# 1. Miri with Tree Borrows and strict provenance (catches aliasing, UB, leaks)
MIRIFLAGS="-Zmiri-tree-borrows -Zmiri-strict-provenance" cargo +nightly miri test -p my-unsafe-crate

# 2. AddressSanitizer & ThreadSanitizer (for FFI/C code that Miri cannot interpret)
RUSTFLAGS="-Zsanitizer=address" cargo +nightly test --target x86_64-unknown-linux-gnu
RUSTFLAGS="-Zsanitizer=thread"  cargo +nightly test --target x86_64-unknown-linux-gnu

# 3. cargo-careful (enables extra stdlib UB/alignment checks on nightly)
cargo +nightly careful test
```

- **Miri limitations:** Miri cannot execute foreign C FFI calls (`extern "C"`). Split unsafe pure-Rust data structures away from FFI glue so Miri tests the pure-Rust unsafe code while ASan/TSan/UBSan test the FFI integration tests.
- **Formal verification:** For mission-critical unsafe invariants (parsers, allocators, lock-free queues), add [`kani`](https://model-checking.github.io/kani/) proof harnesses or [`loom`](https://docs.rs/loom/latest/loom/) concurrency tests.
