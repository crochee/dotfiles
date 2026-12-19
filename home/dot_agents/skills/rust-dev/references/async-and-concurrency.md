**Load this reference when:** writing or reviewing sync/async Rust concurrency, choosing a runtime, handling `Send`/`Pin`/cancellation safety/futurelock, structuring `JoinSet`/`TaskTracker`/actors/streams, diagnosing executor starvation or deadlocks, or using atomics.

## Contents

- [Sync first and concurrency model selection](#sync-first-and-concurrency-model-selection)
- [Runtime and feature selection](#runtime-and-feature-selection)
- [Send and Sync across .await](#send-and-sync-across-await)
- [Structured concurrency: JoinSet vs TaskTracker](#structured-concurrency-joinset-vs-tasktracker)
- [Cancellation model and CancellationToken](#cancellation-model-and-cancellationtoken)
- [Cancel safety, cancel correctness and select!](#cancel-safety-cancel-correctness-and-select)
- [Futurelock (single-task self-deadlock)](#futurelock-single-task-self-deadlock)
- [Pin, Unpin and pin_project_lite](#pin-unpin-and-pin_project_lite)
- [Streams and bounded concurrency](#streams-and-bounded-concurrency)
- [Actors vs shared state vs DashMap traps](#actors-vs-shared-state-vs-dashmap-traps)
- [Never block the executor and cooperative yielding](#never-block-the-executor-and-cooperative-yielding)
- [Channels and back-pressure](#channels-and-back-pressure)
- [Mutex in async code and deadlock prevention](#mutex-in-async-code-and-deadlock-prevention)
- [async fn in traits and async closures](#async-fn-in-traits-and-async-closures)
- [Atomics and memory orderings](#atomics-and-memory-orderings)

## Sync first and concurrency model selection

Async is a cost: a state machine instead of a stack frame, a runtime to own, cancellation hazards at every `.await`, and color propagation. Pay it only when the workload is genuinely I/O-bound **and** concurrent. `[ASYNC]`

| Workload | Use | Why |
|---|---|---|
| Sequential request/response, CLI, local file transform | Synchronous code | Simpler, zero runtime overhead, often faster |
| High-concurrency network I/O (HTTP, gRPC, proxies, DB) | Async on Tokio | Scales to tens of thousands of waiting connections per thread |
| Scoped OS-thread fan-out with borrowed stack data | `std::thread::scope` | Joins automatically; threads can borrow non-`'static` stack references |
| Data-parallel CPU computation | `rayon` (in a dedicated `ThreadPool`, never global inside Tokio workers) | Work-stealing parallelism isolated from the async I/O runtime |
| Blocking call inside an async task | `tokio::task::spawn_blocking` (bounded by a `Semaphore`) | Keeps Tokio worker threads responsive |

## Runtime and feature selection

Tokio is the default for network services; declare `tokio = { version = "1", default-features = false }` in `[workspace.dependencies]` and enable only the features each crate uses: `[TOKIO]`

| Feature | Required for |
|---|---|
| `rt` / `rt-multi-thread` | `tokio::spawn` / multi-thread work-stealing scheduler |
| `macros` | `#[tokio::main]`, `#[tokio::test]`, `select!` |
| `sync` | `mpsc`, `oneshot`, `broadcast`, `watch`, `Mutex`, `RwLock`, `Semaphore`, `Notify` |
| `time` | `timeout`, `sleep`, `interval` |
| `net` / `signal` | TCP/UDP/Unix sockets / `ctrl_c`, Unix `SIGTERM` |
| `test-util` | `start_paused = true` deterministic time in tests (dev-dependency only) |

## Send and Sync across .await

`tokio::spawn` requires `Future: Send + 'static` because a task may migrate across worker threads at any `.await`. Every value live across an `.await` must be `Send`. `[TOKIO]`

| Type | `Send` | Held across `.await`? |
|---|---|---|
| `Rc<T>`, `RefCell<T>` | No | Never (use `Arc<T>` or drop before `.await`) |
| `std::sync::MutexGuard<T>` | No | **Never** — breaks `Send` and stalls the worker thread |
| `parking_lot::MutexGuard<T>` | No (by default) | **Never** across `.await` |
| `tokio::sync::MutexGuard<T>` | Yes (if `T: Send`) | Allowed, but see [Futurelock](#futurelock-single-task-self-deadlock) |

**Lock down public futures with compile-time `Send` assertions (`M-TYPES-SEND`):** `[MSRG]`

```rust
const fn assert_send<T: Send>() {}
const _: () = assert_send::<MyPublicFuture>();

fn assert_future_send<T: std::future::Future + Send>(_: &T) {}
```

## Structured concurrency: JoinSet vs TaskTracker

Dropping a `tokio::task::JoinHandle` does **not** cancel the task — it detaches it. Always own spawned tasks in a structured container chosen by its drop semantics: `[TOKIO]` `[OXIDE]`

| | `tokio::task::JoinSet` | `tokio_util::task::TaskTracker` |
|---|---|---|
| Collects return values | Yes (`join_next()`) | No (tasks removed immediately on exit — lower memory) |
| **Drop semantics** | **Immediately aborts all remaining tasks** | **Does NOT abort tasks on drop** |
| Wait for completion | Loop `join_next().await` until `None` | `tracker.close(); tracker.wait().await;` |
| Force-cancel all | `set.shutdown().await` (aborts **and** awaits exit; `abort_all()` only requests) | Pair with `CancellationToken` |
| Best for | Bounded scatter/gather fan-out owned by a request | Graceful shutdown draining of long-lived background workers |

```rust
use tokio::task::JoinSet;

/// Fetch concurrently; abort and wait for every sibling on first failure.
pub async fn fetch_all(urls: Vec<String>) -> Result<Vec<String>, String> {
    let mut set = JoinSet::new();
    for url in urls {
        set.spawn(async move { Ok::<_, String>(url) });
    }
    let mut out = Vec::new();
    while let Some(res) = set.join_next().await {
        match res {
            Ok(Ok(v)) => out.push(v),
            Ok(Err(e)) => { set.shutdown().await; return Err(e); }
            Err(join_err) => { set.shutdown().await; return Err(join_err.to_string()); }
        }
    }
    Ok(out)
}
```

## Cancellation model and CancellationToken

In Rust, **cancelling a future means dropping it at an `.await` point** — synchronous `Drop` runs, and there is no `async Drop`. Cancellation therefore looks like an externally injected unwind at every `.await`. `[OXIDE]`

Use `tokio_util::sync::CancellationToken` as the explicit, level-triggered shutdown carrier (never a `bool`/`AtomicBool`, which cannot wake a task parked on I/O): [tokio-util](https://docs.rs/tokio-util/latest/tokio_util/)

- `token.child_token()`: parent cancellation cascades down to children; cancelling a child leaves the parent running (subsystem trees).
- `token.drop_guard()` / `drop_guard_ref()`: RAII guard that cancels the token on drop unless `disarm()` is called (returns the token / reference).
- `token.cancelled()` / `token.cancelled_owned()`: cancel-safe future ideal for `select!`.
- **Canonical graceful shutdown:** (1) Detect `ctrl_c()` and Unix `SIGTERM` → (2) `token.cancel()` → (3) `tracker.close()` + `tokio::time::timeout(DRAIN_LIMIT, tracker.wait()).await` (always bound the drain!).

## Cancel safety, cancel correctness and select!

`tokio::select!` polls multiple branches and **drops every losing branch**; `tokio::time::timeout` also cancels by dropping the inner future on expiry. `[TOKIO]` `[OXIDE]`

- **Deadlines read the monotonic clock; timestamps write the wall clock.** Every timeout, sleep, retry budget and latency measurement uses `Instant`; `SystemTime` can step backwards under NTP or a VM clock jump and turn a bounded wait into an unbounded one. Emit `SystemTime` only as a log/span field, paired with a monotonic duration.

- **Cancel safety (local):** Dropping an incomplete future loses no data and leaves no half-done side effects.
- **Cancel correctness (global, Oxide RFD 400):** A bug occurs only when (a) a future is cancel-unsafe, (b) it is actually cancelled, and (c) that breaks a system invariant. `[OXIDE]`

| Cancel-safe (safe in `select!`) | NOT cancel-safe (data-loss / corruption risk) |
|---|---|
| `mpsc::Receiver::recv`, `broadcast::Receiver::recv`, `watch::Receiver::changed` | `AsyncReadExt::read_exact`, `read_to_end`, `read_to_string` |
| `AsyncReadExt::read`, `AsyncReadExt::read_buf` (progress in caller buffer) | `AsyncWriteExt::write_all` (progress inside dropped future) |
| `AsyncWriteExt::write`, `write_buf`, `write_all_buf` | `mpsc::Sender::send` (use `reserve().await` permit + sync `permit.send(v)`) |
| `TcpListener::accept`, `CancellationToken::cancelled`, `Signal::recv` | Multi-step async state machines / uncommitted DB transactions |

Note: `Mutex::lock`, `Semaphore::acquire`, and `Notify::notified` lose no data when dropped, but lose their **FIFO fairness queue position**.

**How to make a `select!` loop cancel-correct:**
1. Prefer cancel-safe APIs (`read_buf`/`write_all_buf`, `Sender::reserve()` → non-cancellable `permit.send()`).
2. Move cancel-unsafe multi-step work into a **spawned task** and `select!` on its `JoinHandle` or a cancel-safe channel — the spawned work runs to completion even if the caller stops waiting.
3. Only if neither fits, pin the future outside the loop (`tokio::pin!(fut);`) and poll `&mut fut` — while guarding against **futurelock** below.
4. Remember `select!` chooses a **random** ready branch unless prefixed with `biased;` (which checks top-to-bottom and requires you to manage fairness).

## Futurelock (single-task self-deadlock)

**Futurelock (Oxide RFD 609, 2025)** occurs when a single async task owns two futures (e.g., via `select!` on a pinned `&mut fut_a`, or `FuturesUnordered`): Future A acquired a shared resource (a `tokio::sync::Mutex` guard, `Semaphore` permit, or channel slot) and is now **parked (not being polled)** because another branch won and is currently `.await`ing that same resource inside the branch body. Because the owning task is stuck waiting on Future B, Future A will **never be polled again to release the resource**. `[OXIDE]`

**Mitigations:**
- **Never `.await` a resource lock/send inside a `select!` branch handler** while sibling `&mut` futures remain alive and unpolled.
- **Spawn independent work as separate tasks** (`JoinSet` / `tokio::spawn`) rather than multiplexing stateful resource-holding futures inside one task's `select!` or `FuturesUnordered`.
- **Avoid holding `tokio::sync::Mutex` guards across `.await` inside `select!`.**
- Never "fix" futurelock by enlarging channel buffers — that only delays the trigger.

## Pin, Unpin and pin_project_lite

Self-referential compiler-generated `async fn` futures are `!Unpin`: once polled, their address must not move in memory (`Pin<&mut F>` enforces this). `[REF]`

- **Stack pinning:** `tokio::pin!(fut);` or `std::pin::pin!(fut)` (stable stdlib) pins a `!Unpin` future to the current stack frame so you can pass `&mut fut` into `select!` across loop iterations.
- **Heap pinning:** `Box::pin(fut)` yields `Pin<Box<F>>` (which *is* `Unpin` because moving the `Box` pointer does not move the heap allocation) — useful for recursive async fns, `dyn Future`, or shrinking hot future frames (`M-ASYNC-STACK-SIZE`).
- **Manual `Future`/`Stream` structs:** Never write hand-rolled `unsafe` pin projections; use [`pin-project-lite`](https://docs.rs/pin-project-lite/latest/pin_project_lite/) (zero proc-macro overhead!) to project `Pin<&mut Self>` safely onto pinned fields.

## Streams and bounded concurrency

Use `futures::StreamExt` / `tokio_stream` for async sequences. **Never fan out unboundedly** (`futures::future::join_all(huge_vec.into_iter().map(fetch))` opens 10,000 sockets/queries at once and OOMs). Bound concurrency explicitly:

```rust
use futures::{stream, StreamExt};

/// Process up to 16 items concurrently with automatic back-pressure.
let results: Vec<_> = stream::iter(urls)
    .map(|url| async move { fetch_one(url).await })
    .buffer_unordered(16) // use `.buffered(16)` if output order must match input order
    .collect()
    .await;
```

## Actors vs shared state vs DashMap traps

| Pattern | Use when | Watch out for |
|---|---|---|
| **Tokio Actor** (Alice Ryhl pattern: cheap `Clone` Handle → bounded `mpsc` + `oneshot` reply → single owning task) | State owns I/O resources (TCP socket, file, stateful protocol) or requires serialized async transitions without `tokio::sync::Mutex` | Bound the mailbox (`mpsc::channel(64)`); actor exits cleanly when all handles drop (`rx.recv()` returns `None`) |
| **`Arc<std::sync::Mutex<T>>` / `parking_lot::Mutex<T>`** | Fast in-memory state with short, non-awaiting critical sections | Lock must never cross `.await`; maintain consistent lock ordering across multiple locks |
| **`arc_swap::ArcSwap<T>`** | Read-heavy snapshots (config, auth keys, routing tables) | Writers clone-modify-swap; readers are lock-free |
| **`DashMap<K, V>`** | High-contention concurrent key-value map with sync ops | **Deadlock trap:** `DashMap` holds shard read/write locks inside `Ref`/`RefMut` guards! Never hold a `DashMap` guard across `.await`, and never access a second key on the same map while holding a guard (same-shard hash collision = instant self-deadlock!). |

## Never block the executor and cooperative yielding

Tokio worker threads run tasks cooperatively; a blocking call or tight CPU loop stalls every other task scheduled on that worker. `[TOKIO]`

| Situation | Fix |
|---|---|
| Library offers async API | Use it |
| Sync file I/O, sync DB driver, crypto/compression, FFI | `tokio::task::spawn_blocking(move || ...)` — **gate heavy bursts with a `Semaphore`** so callers cannot spawn 512 concurrent Argon2 threads (note: started `spawn_blocking` tasks cannot be cancelled) |
| Heavy data-parallel compute inside an async service | Offload to a dedicated `rayon::ThreadPool` and await a `tokio::sync::oneshot` reply |
| Multi-thread runtime needing inline sync call | `tokio::task::block_in_place` (multi-thread flavor only; panics on `current_thread`) |
| Long-running CPU loop inside an `async fn` (`M-YIELD-POINTS`) | Call `tokio::task::yield_now().await` or check `tokio::task::coop::has_budget_remaining()` every ~10–100µs of CPU work `[MSRG]` |

## Channels and back-pressure

| Channel | Sync / Async | Bounded? | Behavior when full / use case |
|---|---|---|---|
| `std::sync::mpsc::sync_channel(n)` | Sync | Yes (`n=0` rendezvous) | Blocks OS thread on `send` (`SyncSender` is `Clone`) |
| `crossbeam_channel::bounded(n)` | Sync | Yes | Multi-producer, multi-consumer, `select!` for sync threads |
| `tokio::sync::mpsc::channel(n)` | Async | Yes | `.await`s on `send` (back-pressure); prefer over `unbounded_channel` (OOM risk) |
| `tokio::sync::oneshot` | Async | 1 item | Request/reply pair for actors and `rayon` offload |
| `tokio::sync::broadcast(n)` | Async | Yes | Fan-out every event to all receivers (lagged receivers get `RecvError::Lagged`) |
| `tokio::sync::watch` | Async | Latest only | Config reload, live state snapshots, status propagation |

`Receiver::recv` returns `None` only after **every** `Sender` clone is dropped — a leaked sender stored inside an active struct hangs shutdown forever.

## Mutex in async code and deadlock prevention

| | `std::sync::Mutex` / `parking_lot::Mutex` | `tokio::sync::Mutex` |
|---|---|---|
| Lock mechanism | Blocks OS thread (nanoseconds if uncontended) | `.lock().await` suspends task (allocates/queues waiters) |
| Hold across `.await`? | **Never** | Yes (when guarding an async I/O resource, though an actor is often cleaner) |
| Default choice in async | **Yes** for plain data mutations inside a sync block `{ let mut g = m.lock()?; ... }` | Only when the guard genuinely must span `.await` |

**Deadlock prevention rules:** (1) Acquire multiple locks in a globally documented total order; (2) never invoke arbitrary callbacks/closures while holding a lock; (3) drop every sync lock guard before any `.await` or channel send.

## async fn in traits and async closures

- **Public trait with async method:** Bare `async fn` in a public trait emits `async_fn_in_trait` because it hides whether the returned future is `Send`. Desugar public traits to `fn fetch(&self) -> impl Future<Output = Result<T, E>> + Send;` (or use [`trait-variant`](https://docs.rs/trait-variant/latest/trait_variant/) when both `Send` and local variants are needed). `[REF]`
- **Dynamic dispatch:** A trait with `async fn` or `-> impl Future` is **never** `dyn`-compatible. Use `async-trait` (boxes every call) or return `Pin<Box<dyn Future<...> + Send + '_>>` only when runtime polymorphism is strictly required.
- **`async` closures (Rust 1.85+):** Prefer `async || { ... }` (`AsyncFn` / `AsyncFnMut` / `AsyncFnOnce`) over `|| async move { ... }` when closures need to borrow captured environment across `.await` points cleanly. `[EDITION]`

## Atomics and memory orderings

Prefer locks or channels over raw atomics unless profiling proves lock contention. When using `std::sync::atomic`: `[REF]`

| Ordering | Guarantee | Typical use |
|---|---|---|
| `Relaxed` | Atomicity + single-variable modification order only; **no** cross-variable happens-before | Independent metrics/telemetry counters, stats |
| `Release` (store) / `Acquire` (load) | All writes *before* the `Release` store become visible to any thread observing that value via an `Acquire` load | Publishing initialized data, lock release/acquire, ready flags, `Arc` drop synchronization |
| `AcqRel` | Both `Acquire` and `Release` on read-modify-write (`fetch_add`, `compare_exchange`) | Lock-free state transitions, reference counts |
| `SeqCst` | Total global order across all `SeqCst` operations | Default when unsure or when multiple atomics must agree on a single global order (e.g., Dekker-style protocols) |

Always verify custom atomic algorithms with [`loom`](https://docs.rs/loom/latest/loom/) (exhaustive interleaving exploration) — human reasoning misses weak memory-model reorderings on ARM64!
