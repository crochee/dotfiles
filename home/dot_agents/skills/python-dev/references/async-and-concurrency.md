# Python Async and Concurrency Reference

**Load this reference when:** choosing a concurrency model, writing `async def`, fanning out I/O,
setting timeouts, handling cancellation or shutdown, moving work off the event loop, or deciding
whether the free-threaded build helps. The decision costs one paragraph now and a rewrite later.

## Contents

- [Decision table](#decision-table) · [How the loop runs](#how-the-loop-runs) · [TaskGroup vs gather](#taskgroup-vs-gather)
- [Timeouts and cancellation](#timeouts-and-cancellation) · [Backpressure and batching](#backpressure-and-batching)
- [Queues and workers](#queues-and-workers) · [Shutdown and signals](#shutdown-and-signals)
- [Threads and processes](#threads-and-processes) · [Free-threading](#free-threading) · [asyncio alternatives](#asyncio-alternatives)
- [Pitfalls](#pitfalls)

## Decision table

| Workload | Primitive | Why |
|---|---|---|
| Many concurrent network or database calls | `asyncio` + `TaskGroup` | One thread, thousands of in-flight waits |
| A blocking library inside `async def` | `await asyncio.to_thread(...)` | The call has no async API; the loop must stay free |
| Pure-Python CPU work | `ProcessPoolExecutor` | The GIL serialises threads; processes do not share it |
| CPU work in a C extension that releases the GIL | `ThreadPoolExecutor` | numpy, `hashlib`, `zlib` already release it |
| Fan-out from synchronous code | `concurrent.futures.ThreadPoolExecutor` | No event loop to run, no `async` to leak |
| A few sequential steps, no concurrency | plain functions | Concurrency adds cancellation and ordering bugs for nothing |
| A long CPU task with a free-threaded interpreter | `ThreadPoolExecutor` (3.14+) | Real parallel bytecode, if every extension has an `abi3t` wheel |

Write synchronous code until a profile or a wait shows the need. `async def` everywhere costs
cancellation safety at every call site, and buys nothing when there is no concurrent wait.

## How the loop runs

The event loop is a single-threaded scheduler: a coroutine runs until it awaits something that is not
ready, then the loop runs the next ready callback. Consequences follow directly:

- Any synchronous call inside a coroutine blocks *every* coroutine on that loop. One `time.sleep(1)`
  or one `requests.get` turns the whole process into a queue.
- Concurrency is a property of awaits, not of tasks: ten tasks that each call a blocking function run
  one after another, ten times slower than a single one.
- A task that never awaits never yields; a `while True:` without an await starves the loop.
- The loop is per-thread state. An object created on one loop (a client, a pool, a lock) cannot be
  used on another; `asyncio.run()` creates a fresh loop each time.

`asyncio.run(main())` creates a loop, runs one coroutine, cancels the remaining tasks and closes the
loop. Call it once, at the bottom of an entry point; never inside a library, and never twice in one
test (use `asyncio.Runner` when a loop must be reused).

```python
# requires-python >= 3.11
import asyncio


async def main() -> int:
    """The one place a loop is created."""
    await asyncio.sleep(0)
    return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
```

## TaskGroup vs gather

| | `asyncio.TaskGroup` (3.11+) | `asyncio.gather` |
|---|---|---|
| On first failure | Cancels the remaining tasks, then raises `ExceptionGroup` | Raises the first exception; **siblings keep running** |
| Error shape | `ExceptionGroup` — handle with `except*`, one branch per type | The exception itself, or a list with `return_exceptions=True` |
| Result order | Completion order; collect into a keyed structure | Input order |
| Multiple failures | All of them, nested in the group | Only the first |
| Use when | A unit of work must either finish whole or stop | Order matters, or you are on 3.10 and earlier |

A leaked sibling task after a failed `gather` is the classic production bug: the request returns 500
while the uncancelled tasks keep writing to the database.

```python run
import asyncio


async def fetch(key: str) -> str:
    await asyncio.sleep(0)
    return key.upper()


async def fetch_all(keys: list[str]) -> dict[str, str]:
    """Keyed results: completion order does not matter."""
    results: dict[str, str] = {}

    async def worker(key: str) -> None:
        results[key] = await fetch(key)

    async with asyncio.TaskGroup() as group:
        for key in keys:
            group.create_task(worker(key))
    return results


if __name__ == "__main__":
    assert asyncio.run(fetch_all(["a", "b"])) == {"a": "A", "b": "B"}
```

`except*` on a `TaskGroup` sees one subgroup per exception type, not one per task; when a group mixes
`ValueError` and `TimeoutError`, both branches run. `ExceptionGroup` cannot be raised from inside an
`except*` block without flattening — collect and re-raise after the block.

Task ownership rule: whoever creates a task owns its result and its exception. A bare
`asyncio.create_task(...)` with no reference can be garbage-collected mid-flight, and its exception is
only printed if someone retrieves it. Keep the set, await it, or use a `TaskGroup`.

## Timeouts and cancellation

Every `await` is a cancellation point. `asyncio.timeout()` (3.11+) is the modern form: on expiry it
cancels the enclosed work and raises `TimeoutError`, and the `async with` block exits cleanly.

```python
import asyncio


async def fetch(key: str) -> str:
    await asyncio.sleep(0)
    return key


async def fetch_with_deadline(key: str) -> str | None:
    try:
        async with asyncio.timeout(2.0):
            return await fetch(key)
    except TimeoutError:
        return None
```

Rules that keep cancellation correct:

- Never catch `CancelledError` to "finish up" — cleanup belongs in `finally`, which runs on
  cancellation too. A swallowed `CancelledError` turns a cancelled task into a hung one.
- Do not `await` inside `finally` without a fresh timeout; the task may already be cancelled and the
  cleanup will hang.
- `asyncio.shield()` protects a critical await from cancellation, but the shielded task keeps running
  after the caller returns: use it for a commit, not for a long operation.
- `asyncio.wait_for` predates `asyncio.timeout()`; use `timeout()` for new code and keep `wait_for`
  only where a project already standardised on it.
- Prefer a timeout on every external call over one global timeout: a single outer deadline turns an
  unrelated slow dependency into a total failure with no useful log line.
- Timeouts are budgets: a database call gets 2 s, the request gets 5 s, the queue consumer gets 30 s.
  The inner must be smaller than the outer, or the outer always wins and the log blames the wrong hop.

## Backpressure and batching

An unbounded `create_task` loop or an unbounded queue converts a slow consumer into OOM. Bound both:
`asyncio.Queue(maxsize=...)` blocks producers, `Semaphore` caps in-flight calls.

```python
import asyncio


async def call(i: int) -> int:
    await asyncio.sleep(0)
    return i


async def bounded(items: list[int], limit: int = 4) -> list[int]:
    """At most `limit` calls in flight, whatever the input size."""
    gate = asyncio.Semaphore(limit)
    results: list[int] = []

    async def guarded(item: int) -> None:
        async with gate:
            results.append(await call(item))

    async with asyncio.TaskGroup() as group:
        for item in items:
            group.create_task(guarded(item))
    return results
```

`Semaphore` bounds concurrency, not memory: the results list still grows with input, so cap the batch
size or stream into the consumer.

Batching is the opposite lever and often the bigger win. A database round trip costs ~1 ms of latency
and a batch of 500 costs ~1.5 ms: `WHERE id = ANY($1)` and `executemany` beat 500 `await`s by two
orders of magnitude. Batch at the adapter, not in the use case; the use case stays per-item.

## Queues and workers

| Need | Primitive | Note |
|---|---|---|
| Bounded hand-off inside one process | `asyncio.Queue(maxsize=n)` | `await queue.put()` blocks the producer — that is the backpressure |
| Broadcast to several consumers | one queue per consumer, or a pub/sub client | A single queue load-balances; it does not fan out |
| Graceful drain | `queue.join()` + `task_done()` | The producer waits for the queue to empty before exiting |
| Cross-process or durable | an external broker | In-process queues die with the process; never use them for work that must survive a restart |
| Periodic work | `asyncio` loop with `sleep`, or cron | Jitter the sleep; a fleet restarted together must not poll together |

```python
# requires-python >= 3.11
import asyncio


async def consume(queue: asyncio.Queue[int | None]) -> list[int]:
    """Drain until the producer puts the `None` sentinel."""
    seen: list[int] = []
    while (item := await queue.get()) is not None:
        try:
            seen.append(item)
        finally:
            queue.task_done()
    queue.task_done()
    return seen
```

The sentinel is the exit signal: a queue that is never closed leaves the task waiting forever, which is
fine in a service and a hang in a test. Pair it with `queue.join()` on the producer side so shutdown
waits for the drained queue, not just the last `put`.

## Shutdown and signals

Stop accepting new work first, then let in-flight work finish under a deadline; a `SIGKILL` after the
deadline is the orchestrator's job, not yours.

```python
# requires-python >= 3.11
import asyncio
import signal


async def serve(stop: asyncio.Event) -> None:
    """Stand-in for a server loop that exits when the event is set."""
    await stop.wait()


async def main() -> None:
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, stop.set)
    async with asyncio.TaskGroup() as group:
        group.create_task(serve(stop))


if __name__ == "__main__":
    asyncio.run(main())
```

- Signal handlers are only registrable on the main thread of the main interpreter; in a worker thread
  install them in the sync wrapper and set the event through `loop.call_soon_threadsafe`.
- A web framework's lifespan hook is where this belongs: yield the serving state, then drain on the
  way out. Uvicorn and Granian both send `SIGTERM` and wait `--timeout-graceful-shutdown` seconds; the
  server's drain window must exceed the slowest request.
- `asyncio.run()` cancels remaining tasks on exit; a task that ignores cancellation delays shutdown
  until the interpreter gives up. Test the shutdown path, not just the happy path.

## Threads and processes

```python
import asyncio
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path


def size_of(path: str) -> int:
    """Blocking call: the filesystem has no async API."""
    return Path(path).stat().st_size


async def sizes(paths: list[str]) -> list[int]:
    """Threads keep input order and do not block the loop."""
    return list(await asyncio.gather(*(asyncio.to_thread(size_of, p) for p in paths)))


def total_digits(count: int) -> int:
    """CPU-bound: one process per call, chunked by the executor."""
    return sum(len(str(n)) for n in range(count))


def process_total(counts: list[int]) -> list[int]:
    with ProcessPoolExecutor() as pool:
        return list(pool.map(total_digits, counts, chunksize=8))
```

- `asyncio.to_thread` is not interruptible: cancelling the `await` abandons the thread, which keeps
  running to completion. Bound the pool and the timeout, and make the blocking function itself
  cancellable (a socket timeout, not a loop).
- `contextvars` propagate into `to_thread` and into tasks, not into `ProcessPoolExecutor` jobs:
  re-send correlation data as an argument.
- Default sizes: `ThreadPoolExecutor` uses `min(32, cpu_count + 4)`; `ProcessPoolExecutor` defaults to
  the CPU count. Both are ceilings, not targets — size from measurement.
- Every pool argument must be picklable for processes: no closures, no open handles, no `lambda`.
- Process pools start with `spawn` on Windows and macOS: the entry point needs the
  `if __name__ == "__main__":` guard, and module-level side effects run once per worker.
- A thread pool behind a sync API is the right answer for a small library; a process pool is the right
  answer for a batch job; neither belongs inside a request handler on a shared loop.

## Free-threading

A free-threaded build (PEP 703) runs without the GIL, so threads execute Python bytecode in parallel.
PEP 779 made it **supported** in 3.14; 3.15 adds `abi3t`, a stable ABI for free-threaded builds, so a C
extension can ship one wheel for that ABI instead of rebuilding per version. `[FREE]`

- The build is opt-in (`python3.15t`, or a free-threaded installer); it is not the default interpreter.
- Existing code is not automatically thread-safe: `x += 1` on shared state is still a race, and
  `dict`/`list` operations being individually atomic does not make a read-modify-write atomic. Use
  `threading.Lock` for invariants, and prefer `queue.Queue` or `concurrent.futures` over hand-rolled
  synchronisation.
- C extensions must have a free-threaded wheel. Check `import <ext>` on the `t` build; a wheel built
  for the GIL build cannot be loaded.
- Check `sys._is_gil_enabled()` at runtime rather than assuming which build you are on.
- Decide with a measurement: ThreadPool versus ProcessPool on the real workload, including
  serialisation cost. For pure-Python CPU work that ships data between processes, free-threading
  often wins; for C extensions without an `abi3t` wheel, it is not an option at all.

## asyncio alternatives

| Problem | Library | When |
|---|---|---|
| Cross-backend async (asyncio/trio), cancellation scopes | `anyio` | A library that must run on both, or wants `TaskGroup`/`move_on_after` with one API |
| Structured concurrency as a model, not a feature | `trio` | New code where nursery semantics are worth the dependency; not a drop-in for an asyncio app |
| Pooling, queues, locks | `anyio` primitives | A library that cannot assume asyncio |
| Timeouts with a cause | `asyncio.timeout` + `contextlib` | stdlib, no dependency |

Do not mix backends in one process: a trio nursery cannot await an asyncio socket. Pick one at the
edge (a framework or a CLI entry point) and keep libraries backend-neutral with `anyio` or plain
`async def`.

## Pitfalls

| Pitfall | Why it bites | Fix |
|---|---|---|
| `async def` with no `await` | Runs synchronously; provides nothing | A plain `def` |
| `asyncio.create_task(...)` with no reference | Task can be GC'd; exception is lost | Keep a set, or a `TaskGroup` |
| `requests.get` inside a coroutine | Blocks the entire loop | `httpx.AsyncClient` or `to_thread` |
| `time.sleep` inside a coroutine | Same, and hides from review | `await asyncio.sleep` |
| Awaiting a coroutine in a sync function | `RuntimeWarning: never awaited`, then nothing happened | `asyncio.run` at the entry point only |
| `asyncio.run()` inside a running loop | `RuntimeError: asyncio.run() cannot be called from a running event loop` | Make the caller await, or use `Runner` |
| Sharing a client/pool across loops | Loop-bound objects raise or hang | One per loop, built in the lifespan |
| `gather` on tasks that must be atomic | A failure leaves siblings running | `TaskGroup` |
| Catching `Exception` around an await | Swallows `CancelledError`'s wrapper and breaks shutdown | Catch the specific error; let cancellation propagate |
| Unbounded `create_task` fan-out | OOM under load | `Semaphore` or a bounded queue |
