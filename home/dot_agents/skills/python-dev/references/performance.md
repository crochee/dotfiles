# Python Performance Reference

**Load this reference when:** a service is slow, a batch job does not finish, memory grows, startup
dominates a CLI, or a change needs a benchmark before and after. Python's cost model is not the CPU —
it is the interpreter loop, the allocations and the I/O. Optimise in that order, and only after a
measurement.

## Contents

- [Method](#method) · [Tools](#tools) · [Profiling workflow](#profiling-workflow) · [Where Python is slow](#where-python-is-slow)
- [I/O and batching](#io-and-batching) · [Memory](#memory) · [Startup time](#startup-time)
- [Concurrency and the GIL](#concurrency-and-the-gil) · [Leaving Python](#leaving-python) · [Benchmarks](#benchmarks)
- [Load testing](#load-testing) · [Budgets](#budgets) · [Anti-patterns](#anti-patterns)

## Method

1. **State the budget** before measuring: p99 latency for one endpoint, wall time for a batch, RSS for
   a worker. "Faster" is not a target; a number with a deadline is.
2. **Reproduce the workload** — same data volume, same concurrency, same warm cache. A profiler on ten
   rows finds the wrong bottleneck.
3. **Sample, don't instrument everything.** A statistical profile of a real run points at the hot
   stack; `cProfile` measures every call and distorts the run with its own overhead.
4. **Change one thing, re-measure, keep the number.** A change without a before/after is a guess with
   a diff.
5. **Lock the result with a benchmark** so the next refactor cannot silently undo it.

Latency is a distribution: a mean hides the p99 the user feels. Throughput is a different question —
a batch that is 2× faster per item but serialises 10× more work is slower overall.

## Tools

| Tool | Answers | Cost |
|---|---|---|
| `profiling.sampling` (3.15) | "Which functions dominate a real run?" — statistical, low overhead | Low; attach to a running process `[PEP799]` |
| `profiling.tracing` / `cProfile` | "How many calls, and what did each cost?" — deterministic | High overhead; good for a short workload |
| `py-spy top` / `py-spy dump` | Live or one-shot stack sampling of a running process, including C frames | Negligible; no restart |
| `memray` | "Where is memory allocated, and what leaks?" — allocation flame graphs | Moderate; staging |
| `tracemalloc` | Allocation snapshots by line, in-process | Moderate; a benchmark or test |
| `scalene` | CPU + memory + GPU per line, with a low-overhead sampler | Moderate |
| `timeit` | A micro-benchmark of one expression | Seconds; micro only |
| `pyperf` | Statistically rigorous benchmarks across processes | Minutes; for a library |
| `pytest-benchmark` | A benchmark that lives in the suite and fails on regression | Per-run; the guard |
| `perf` | Kernel-level profile, syscalls, CPU cycles | Linux only; the C-extension view |

A CLI that imports half the world is measured with `python -X importtime -c "import mypkg"`; a batch
job with `time` plus a memory profile; a service with `py-spy` on the live process.

## Profiling workflow

```bash
python -X importtime -c "import myapp" 2>&1 | sort -k2 -n | tail -20
python -m profiling.sampling run script.py
python -m profiling.sampling attach 12345
python -m profiling.sampling dump 12345
py-spy top --pid 12345
py-spy dump --pid 12345
python -X dev -m myapp
```

- **`python -X dev`** turns on extra checks and warnings; it is the mode for a test run that should
  surface a `ResourceWarning` or a deprecated API before production does.
- **Sampling shows the stack that is running**, including `_ssl`, `json`, `psycopg` C frames; that is
  how a "Python is slow" report becomes "the JSON encoder is 40% of the request".
- **`cProfile` sorts by `cumtime`** for "who called it", by `tottime` for "where the time is spent".
  A high `tottime` in a C function is the function to replace; a high `cumtime` with low `tottime` is
  a call tree to flatten.
- **A profile is not a benchmark**: the profiler changes scheduling and cache behaviour. Re-measure
  with the profiler off.

## Where Python is slow

Ordered by return on effort. The first two rows account for most of the wins in real code.

| Cause | Symptom | Fix |
|---|---|---|
| Algorithm and data structure | One nested loop, a linear scan in a loop, an O(n²) dedupe | `set`/`dict`, sort once, index, `bisect`, a heap |
| I/O volume and round trips | 500 queries for a page, one HTTP call per item | Batch, `IN`, `executemany`, a single upstream call |
| Redundant computation | The same function computed per request with the same args | Memoise with a bounded cache; move it to startup |
| Per-item interpreter overhead | A Python loop over millions of numbers | A C-accelerated library (`numpy`, `polars`, `orjson`, `regex`) |
| Serialization | `json.dumps` of large payloads, pydantic model construction per row | `orjson`/`msgspec`, `model_construct` after validation, stream |
| String building | `s +=` in a loop, regex compiled per call | `"".join`, precompiled `re.Pattern` |
| Attribute and call overhead | A hot loop of property calls and `getattr` | Bind the method to a local, `__slots__`, a flat loop |
| GC and allocation churn | Many short-lived objects, pauses | Reuse buffers, generators, `array`, tune thresholds only with evidence |

Micro-optimisations that rarely matter: local variable binding of builtins, `while` instead of `for`,
`map` instead of a comprehension, avoiding `isinstance`. Measure before writing them; a reviewer is
right to reject an unmeasured micro-optimisation.

## I/O and batching

Most "Python is slow" reports are I/O shape, not interpreter speed.

- **One round trip, many rows**: `WHERE id = ANY($1)` / `executemany` / `COPY` for a bulk load. A
  per-row insert is ~100× the round trips.
- **Connection reuse**: one pool per process, keep-alive on, DNS resolved once. A new client per request
  re-establishes TLS for every call.
- **Pipelining** in Redis and HTTP/2 multiplexing in `httpx` turn N waits into one.
- **Compression is CPU for bandwidth**: gzip on a 200-byte JSON response costs more than it saves; a
  large payload is worth it.
- **Concurrency is bounded**: a `Semaphore` of 32 with a 10 ms dependency beats 10 000 tasks fighting
  for the same pool, and it keeps the p99 honest.
- **N+1 is a test, not a hunch**: count the queries in the integration test (`assertNumQueries`,
  SQLAlchemy event listener) so a new lazy load fails CI.

## Memory

| Symptom | Cause | Tool |
|---|---|---|
| RSS climbs between requests | A cache with no bound, a module-level list | `tracemalloc` snapshot diff |
| RSS spikes then settles | Allocation churn, GC | `memray` flame graph |
| A leak that only appears under load | A closure holding a request, a global registry | `tracemalloc` top allocations |
| OOM in a container but not locally | The container limit is lower than the dev machine | Measure RSS under the real limit |

- **`functools.lru_cache(maxsize=...)`** must be bounded; `maxsize=None` is an unbounded dict keyed by
  arguments, and it keeps the arguments alive.
- **`__slots__`** removes the per-instance `__dict__`; it pays for millions of small objects, not for
  ten.
- **Generators and streaming** keep memory flat; a `list(...)` of a cursor is the opposite.
- **`gc.freeze()` after a preload** (Gunicorn `--preload`) moves the startup heap out of the collector's
  scan; it is a fork-time optimisation with a measurable startup win, not a tune-by-feel knob.
- **A memory limit is a config**: `--max-requests` / `max_requests_jitter` recycle a worker whose leak
  is not yet fixed, and the recycle is visible in the logs.

## Startup time

- **`python -X importtime`** ranks imports by cumulative time; the top ten are usually a CLI importing
  its database layer, or a plugin registry importing every driver.
- **Lazy imports** (3.15, PEP 810) defer a module until first use; `TYPE_CHECKING` imports and
  `importlib.util.find_spec` are the pre-3.15 equivalents. A heavy import that only one subcommand
  needs belongs inside that function.
- **Laziness moves failure, it does not remove it**: an `ImportError`, an import-time side effect or a
  registry registration now happens on first use, possibly in a request. Mark leaf dependencies lazy;
  keep the module whose import wires something eager.
- **`python -S`** skips `site`; not a production fix, but it measures how much `site` costs.
- **A server pays startup once**, a CLI pays it on every invocation, a serverless function pays it per
  cold start. The budget differs by an order of magnitude.

## Concurrency and the GIL

| Workload | Choice | Why |
|---|---|---|
| I/O-bound, async stack | `asyncio` + bounded concurrency | One thread multiplexes thousands of waits |
| I/O-bound, sync stack | `ThreadPoolExecutor` | The GIL is released during I/O |
| CPU-bound, pure Python | `ProcessPoolExecutor` | Real parallelism; pay pickling and startup |
| CPU-bound, numpy/polars | Threads, or the library's own pool | The C core releases the GIL |
| CPU-bound, free-threaded 3.14+ | Threads | Real parallel bytecode, if the extensions support `abi3t` |

Process-pool costs are easy to underestimate: each worker imports the module, pickles the arguments and
the result, and holds a copy of the heap. Chunk the work (`chunksize`, `map` over a generator) and avoid
shipping large objects.

## Leaving Python

The ladder, in order. Stop at the first rung that meets the budget.

1. **Pure Python, better algorithm** — the default, and usually enough.
2. **A C-accelerated library** — `numpy`, `polars`, `orjson`, `msgspec`, `regex`, `uvloop`, `httptools`,
   `sqlite3`'s C core. Zero new build machinery.
3. **`mypyc`** — compile a typed module to C; the code stays Python, the build gains a step.
4. **Cython** — for a loop with C types, or binding a C library.
5. **Rust via PyO3/`maturin`** — for a hot kernel with a clean boundary; ship `abi3` wheels.
6. **Move the boundary** — the hot path becomes a separate service or a native batch tool, and Python
   orchestrates it.

Rung 5 is the one teams reach for too early. A Rust extension costs a build matrix, a wheel per platform,
a second language in review, and a GIL-boundary design — all for a kernel that rung 2 often covers.

## Benchmarks

```python
# tests/benchmarks/test_pricing.py — requires pytest-benchmark >= 5
from mypkg.pricing import total_cents


def test_total_cents_benchmark(benchmark: object) -> None:
    rows = [{"price_cents": 100, "quantity": 2}] * 1_000
    result = benchmark(total_cents, rows)  # type: ignore[operator]
    assert result == 200_000
```

- `pytest-benchmark` records rounds and fails a regression against a saved baseline; commit the
  baseline and update it deliberately, in its own commit.
- **Warm up**: the first call pays imports, caches and JIT-less interpretation; a benchmark that
  includes it measures startup.
- **Pin the measurement**: same machine class, same Python build, no other load. A laptop benchmark
  compared to CI is noise.
- **Benchmark the shape you ship**: a function-level benchmark of a serializer is fine; a service
  benchmark must go through HTTP and the database.

## Load testing

- **k6** for HTTP load with thresholds in code (`http_req_duration: p(99)<300`); **locust** when the
  scenario needs Python logic and per-user state.
- **Open model** (arrival rate) exposes queueing and saturation; closed model (fixed users) measures
  the latency of a fixed concurrency. A service that is fine closed is often bad open.
- **Soak** for an hour at production-like rate to find the leak and the pool exhaustion that a
  30-second run never shows.
- **Test the degraded path**: a dependency at 2 s should produce a fast 503, not a queue that grows
  until OOM.

## Budgets

| Surface | Budget | Measured by |
|---|---|---|
| API p99 | 200–300 ms for a JSON read; 500 ms for a write | Load test and production histogram |
| CLI startup | < 300 ms for a small command | `time python -m mypkg --help` |
| Worker RSS | Under the container limit with headroom | `docker stats` / `memray` |
| Batch | The cron interval, with margin | Wall clock and rows/second |
| Import time | < 200 ms for a library consumer | `-X importtime` |

## Anti-patterns

| Anti-pattern | Why it fails | Fix |
|---|---|---|
| Optimising without a profile | The slow line is rarely where intuition points | Sample first |
| `cProfile` on production code | 2–10× slowdown changes the workload | `py-spy` / sampling |
| Unbounded cache | Leak with a hit rate | `maxsize`, TTL |
| A thread per request | Context switching, memory, no backpressure | A bounded pool or async |
| Process pool for small tasks | Pickling and startup exceed the work | Batch, or stay in-process |
| `sleep` in a benchmark | Measures the scheduler | Time the operation |
| A benchmark on the dev machine only | CI hardware differs by 2× | Pin a CI runner class, compare on it |
| Copying a micro-optimisation from a blog | Different interpreter and workload | Measure on your code |
