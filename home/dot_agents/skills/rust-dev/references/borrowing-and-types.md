**Load this reference when:** fighting the borrow checker, designing lifetimes or variance, building graphs or self-referential structures, writing HRTBs/GATs/RPITIT, resolving `dyn`-compatibility errors, or choosing interior mutability primitives.

## Contents

- [Split borrows and disjoint fields](#split-borrows-and-disjoint-fields)
- [NLL and Polonius edge cases](#nll-and-polonius-edge-cases)
- [Self-referential structs and arenas](#self-referential-structs-and-arenas)
- [Graphs, trees and cyclic structures](#graphs-trees-and-cyclic-structures)
- [Variance and subtyping](#variance-and-subtyping)
- [The 'static bound misconception](#the-static-bound-misconception)
- [Higher-rank trait bounds (HRTB)](#higher-rank-trait-bounds-hrtb)
- [GATs, RPITIT and Rust 2024 precise capturing](#gats-rpitit-and-rust-2024-precise-capturing)
- [Trait dyn-compatibility and workarounds](#trait-dyn-compatibility-and-workarounds)
- [Interior mutability and shared ownership matrix](#interior-mutability-and-shared-ownership-matrix)

## Split borrows and disjoint fields

Rust's borrow checker tracks field-level disjointness *inside* a function, never *across* method signatures. Calling `&mut self` borrows the entire struct, blocking access to every other field until the borrow ends. `[NOM]`

| Situation | Fix |
|---|---|
| Two fields of `self` needed concurrently | Pass `&mut self.a` and `&self.b` directly to a free function or helper method on the field's type |
| Repeated partial-borrow groups in a large state struct | Split the struct into sub-structs (`state.cache`, `state.config`) or construct a short-lived view struct |
| Two mutable elements of a slice or `HashMap` | `slice::split_at_mut`, `slice::get_disjoint_mut` (Rust 1.86+), or `HashMap::get_disjoint_mut` (Rust 1.86+) |
| Iterating and mutating sibling data | Partition ownership: `mem::take(&mut self.queue)` to drain without holding `&mut self` |

```rust
struct Engine {
    config: Config,
    cache: Vec<String>,
}

impl Engine {
    fn refresh(&mut self) {
        // Borrow fields disjointly instead of calling `self.helper(&self.config)`.
        refresh_cache(&self.config, &mut self.cache);
    }
}

fn refresh_cache(config: &Config, cache: &mut Vec<String>) {
    cache.push(config.prefix.clone());
}
```

## NLL and Polonius edge cases

Stable non-lexical lifetimes (NLL, through Rust 1.100) reject a classic pattern: returning a mutable borrow from one branch of a match/if while mutating the container in the other branch (e.g., cache lookup-or-insert). Because the returned borrow *could* extend to the end of the function, NLL keeps the container borrowed along the non-returning path too. (Nightly's `-Z polonius=next` borrow checker, default in nightly 1.102, accepts this shape; keep the restructuring idioms below portable to stable MSRVs.)

```rust
use std::collections::HashMap;

// NLL rejects `if let Some(v) = map.get_mut(k) { return v; } map.insert(...);`
// Fix 1: use the Entry API (zero extra lookup).
// Fix 2 (when Entry would force an owned key allocation on hit): contains_key + get_mut,
// or hashbrown::HashMap::entry_ref.
fn get_or_default<'a>(map: &'a mut HashMap<String, Vec<u8>>, key: &str) -> &'a mut Vec<u8> {
    if !map.contains_key(key) {
        map.insert(key.to_owned(), Vec::new());
    }
    map.get_mut(key).expect("key was just inserted")
}
```

Do not reach for `unsafe` raw pointers to bypass NLL — restructure around indices, `Entry`, or `hashbrown`'s `entry_ref`/`raw_entry_mut` where the version you depend on exposes them.

## Self-referential structs and arenas

A struct cannot safely store a value alongside a reference into that same value: moving the struct invalidates the internal pointer, and Rust assumes values are freely movable unless pinned. `[NOM]`

| Need | Idiomatic Rust solution |
|---|---|
| Struct owns a `String`/`Vec<u8>` plus parsed slices into it | Store byte ranges (`Range<usize>`) and slice on access, or keep the backing buffer outside the parsed struct |
| Zero-copy parsed view tied to an owned `Arc`/`Box` | Use [yoke](https://docs.rs/yoke/latest/yoke/) (proven-sound covariant zero-copy attachment) |
| Many short-lived interconnected nodes | Allocate into a bump arena (`bumpalo`) with a single shared lifetime `'arena` |
| Long-lived mutable object graph with add/remove | Store nodes in a generational arena ([slotmap](https://docs.rs/slotmap/latest/slotmap/)) and link via `Copy` keys |
| Async state machine holding borrows across `.await` | Let the compiler generate an `async fn` future and pin it (`tokio::pin!` / `Box::pin`) |

Avoid general-purpose self-referential macro crates (`ouroboros` and similar) unless no index/arena/yoke design fits — subtle aliasing and drop-order soundness bugs recur in self-referential wrappers.

## Graphs, trees and cyclic structures

Ownership in Rust forms a DAG; cyclic pointers fight the borrow checker and leak memory under `Rc`/`Arc` reference cycles.

| Structure | Representation | Trade-off |
|---|---|---|
| Arena-indexed graph / AST / IR | `Vec<Node>` + typed index newtype (`struct NodeId(u32)`) | Cache-friendly, `Copy` handles, trivial serialization; stale indices need discipline if deletions occur |
| Dynamic graph with deletions | `slotmap::SlotMap<NodeKey, Node>` (generational indices) | O(1) insert/delete, detects stale handles safely; slight per-slot generation overhead |
| Parent-pointer tree | Children own subtrees (`Vec<Node>`), parent link is `Weak<T>` or `NodeId` | `Weak` avoids cycles but adds `Rc`/`Arc` + `RefCell`/`Mutex` friction; index handles stay borrow-friendly |
| Bulk entity/component data | Struct of Arrays (SoA) indexed by entity ID | Disjoint mutable borrows per component array; optimal cache locality |

## Variance and subtyping

Lifetime subtyping (`'long: 'short`) propagates through type constructors according to **variance**. Ignoring invariance is the root cause of cryptic "borrowed data escapes outside of function" and lifetime mismatch errors. `[NOM]`

| Type constructor | Variance in `'a` | Variance in `T` | Consequence |
|---|---|---|---|
| `&'a T` | Covariant | Covariant | `&'static str` shrinks to `&'a str` |
| `&'a mut T` | Covariant | **Invariant** | `&'a mut &'static str` **cannot** coerce to `&'a mut &'b str` |
| `Box<T>`, `Vec<T>`, `Arc<T>`, `[T]` | — | Covariant | Owning containers shrink inner lifetimes |
| `UnsafeCell<T>`, `Cell<T>`, `RefCell<T>`, `Mutex<T>` | — | **Invariant** | Interior mutability freezes `T`'s lifetime |
| `fn(T) -> U` | — | Contravariant in `T`, covariant in `U` | Function accepting `&'a str` works where `fn(&'static str)` is needed |
| `*const T` / `*mut T` | — | Covariant / **Invariant** | Raw mut pointers carry no variance relaxation |

**Diagnostic rule:** Writing `fn f<'a>(buf: &'a mut Foo<'a>)` binds the borrow duration to the lifetime stored inside `Foo`. Because `&mut T` is invariant in `T`, callers can never shrink `'a`, locking `Foo` as mutably borrowed for its entire remaining life. Always use **two distinct lifetimes**:

```rust
// Bad: borrows `ctx` for the rest of `'a`, making `ctx` unusable afterward.
fn bad<'a>(ctx: &'a mut Context<'a>) { let _ = ctx; }

// Good: the mutable borrow `'b` ends when the call returns; `'a` stays independent.
fn good<'a, 'b>(ctx: &'b mut Context<'a>) { let _ = ctx; }
```

When defining phantom-typed structs, choose `PhantomData` carefully: `PhantomData<T>` is covariant and signals drop ownership; `PhantomData<fn() -> T>` is covariant without drop-check; `PhantomData<fn(T) -> T>` or `PhantomData<Cell<T>>` makes `T` invariant. `[NOM]`

## The 'static bound misconception

`T: 'static` does **not** mean "the value lives forever", "is immutable", or "was allocated as a `static`". It means **the type `T` contains no non-`'static` borrowed references** — so the receiver may hold it as long as it chooses, and drop it whenever it wants. `[REF]`

- `String`, `Vec<u8>`, `Arc<Config>`, and `i32` all satisfy `T: 'static` because they own their data.
- `&'a str` does **not** satisfy `'static` unless `'a == 'static`.
- `tokio::spawn` and `std::thread::spawn` require `F: 'static` because the spawned task may outlive the caller's stack frame. Fix `'static` errors by moving owned data (`Arc::clone`, owned `String`) into the task, or use `std::thread::scope` for non-`'static` synchronous borrows.

## Higher-rank trait bounds (HRTB)

A regular lifetime parameter `<'a, F: Fn(&'a str)>` lets the *caller* pick one fixed `'a` that outlives the function call. If the function needs to call `F` with a reference to a **local variable created inside the function**, use `for<'a>`:

```rust
/// Applies `f` to an internally constructed temporary string.
pub fn with_temp<F, R>(f: F) -> R
where
    F: for<'a> FnOnce(&'a str) -> R,
{
    let local = String::from("ephemeral");
    f(&local)
}
```

Note that `Fn(&str) -> R` is sugar for `for<'a> Fn(&'a str) -> R`, whereas `Fn(&'a str) -> R` ties it to an outer `'a`. Closures sometimes fail to infer HRTB lifetimes when passed inline; annotate the closure parameter (`|s: &str| ...`) or pass it through a helper expecting `impl for<'a> Fn(&'a str) -> ...`.

## GATs, RPITIT and Rust 2024 precise capturing

**Generic Associated Types (GATs)** let a trait's associated type depend on a lifetime or generic parameter on the method — enabling lending iterators (returning `&'a mut [u8]` backed by an internal buffer) and zero-copy storage traits. `[REF]`

```rust
pub trait LendingStream {
    type Item<'a> where Self: 'a;
    fn next_item(&mut self) -> Option<Self::Item<'_>>;
}
```

**Rust 2024 RPIT precise capturing (`+ use<..>`):** Under edition 2024, `-> impl Trait` captures **all** in-scope generic type and lifetime parameters by default (matching RPITIT). If the returned iterator/future does not borrow one of the input parameters, narrow the capture list explicitly with `+ use<...>` so callers can drop or mutate the uncaptured argument while using the return value: `[EDITION]`

```rust
/// Captures only `T` and `'a`, NOT `'unused`, so callers may drop the second borrow.
pub fn filter_owned<'a, 'unused, T>(
    items: &'a [T],
    _tag: &'unused str,
) -> impl Iterator<Item = &'a T> + use<'a, T> {
    items.iter()
}
```

## Trait dyn-compatibility and workarounds

A trait can be used as `dyn Trait` (`dyn`-compatible, formerly "object-safe") only if the compiler can build a vtable for every dispatchable method. `[REF]`

| Disqualifying feature | Why it breaks `dyn` | Idiomatic workaround |
|---|---|---|
| `Self: Sized` supertrait | `dyn Trait` is `!Sized` | Move `Sized` onto specific methods (`where Self: Sized`) |
| Generic method `fn f<T>(&self, x: T)` | Unbounded monomorphizations cannot fit in a vtable | Take `&dyn Arg`, use an enum of concrete args, or split into a `where Self: Sized` helper |
| Returns `Self` | Vtable cannot know the concrete return type/size | Return `Box<dyn Trait>`, add `fn clone_box(&self) -> Box<dyn Trait>` |
| Takes `self` by value | Trait stays dyn-compatible, but the method cannot be called on `dyn Trait` (unsized move) | Declare `where Self: Sized` on the method or use `self: Box<Self>` |
| `async fn` / `-> impl Trait` method | Concrete return type varies per impl | Use `Pin<Box<dyn Future<Output = T> + Send + '_>>` (or `async-trait`) only where `dyn` is mandatory |
| `dyn Subtrait` → `dyn Supertrait` conversion | Previously needed manual `as_super(&self)` | Native **trait upcasting** since Rust 1.86: `let s: &dyn Super = sub;` |

For closed sets of implementations inside a workspace, prefer **enum dispatch** (zero vtable, inlines, supports `async fn` and generics natively) over `dyn Trait`. `[MSRG]`

## Interior mutability and shared ownership matrix

Choose the narrowest primitive that satisfies aliasing and thread-safety requirements: `[REF]`

| Primitive | Threads | Runtime cost | Panics / deadlocks? | Use when |
|---|---|---|---|---|
| `Cell<T>` | Single (`!Sync`) | Zero (copy/swap) | Neither | Small `Copy` counters, flags, or `Option<T>::take` in one thread |
| `RefCell<T>` | Single (`!Sync`) | Borrow counter | Panics on overlapping `borrow_mut` | Single-threaded graph/mock mutation; keep borrows short |
| `OnceLock<T>` / `LazyLock<T>` | Multi (`Sync`) | Atomic load after init | Blocks concurrent first init | Process-wide read-only lazy init (replaces `once_cell`/`lazy_static`; stable Rust 1.70/1.80) |
| `std::sync::Mutex<T>` | Multi (`Sync`) | Futex on contention | Deadlocks on lock cycles; poisons on panic | Short synchronous critical sections (also preferred in async when not held across `.await`) |
| `std::sync::RwLock<T>` | Multi (`Sync`) | Futex / reader count | Deadlocks on recursive read→write upgrade | Read-heavy sync state with non-trivial critical sections |
| `parking_lot::{Mutex, RwLock}` | Multi (`Sync`) | Smaller, non-poisoning, fair | Deadlocks on cycles | Hot locks where non-poisoning and compact footprint matter |
| `tokio::sync::{Mutex, RwLock}` | Multi (async) | Heap/waiter queue | Deadlocks / futurelock | **Only** when the guard must cross `.await` |
| `arc_swap::ArcSwap<T>` | Multi (`Sync`) | Lock-free atomic pointer load | Never blocks readers | Read-mostly snapshots (live config, routing tables, TLS certs) |
| `Atomic*` | Multi (`Sync`) | Single CPU instruction | Never blocks | Counters, flags, sequence numbers (see [async-and-concurrency.md](async-and-concurrency.md#atomics-and-memory-orderings)) |

Recovering from a poisoned `std::sync::Mutex` (`lock().unwrap_or_else(|e| e.into_inner())`) is only safe when the guarded invariant cannot be left torn (e.g., an isolated counter); otherwise propagate the panic rather than observing broken state. `[MSRG]`
