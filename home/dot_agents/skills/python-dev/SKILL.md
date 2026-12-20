---
name: python-dev
description: "Builds Python a reviewer can check: the type gate before the tests, one owning layer per risk, examples that run. Use when writing or reviewing Python at scale; choosing a type checker (ty, pyright, mypy); setting up ruff, pytest, Hypothesis, testcontainers, LLM replay or mutation testing; building a FastAPI/Django/SQLAlchemy service or a pydantic boundary; shipping a uv library or container; or diagnosing type, asyncio, data, performance or security problems. Not for other toolchains or HTTP contract design (api-design). 中文：写/审 Python 大型工程、类型门禁、pytest、FastAPI/Django、SQLAlchemy、uv 打包。"
license: MIT
metadata:
  version: "2.4.0"
compatibility: "Examples require Python 3.15; the rules follow the project's `requires-python`."
---

# Python Development

Deliver Python a reviewer can check. Baseline 3.15; rules degrade to `requires-python`. Python's risk is
not that the code is untyped — it is that the runtime has already forgotten the annotation when the test
runs. Gate the types first, then spend tests where they can actually fail.

## When to Use

- Writing or reviewing Python source, tests, packaging or CI configuration.
- Choosing a type checker or a data layer; adopting strict typing in an untyped tree.
- Laying out a service that ships as an installable SDK **and** a deployed app.
- Setting up pytest, Hypothesis, testcontainers, mutation testing, ruff or uv.
- Auditing a tree for swallowed errors, injection sinks, leaks or an unenforced gate.

## Workflow

1. **Read the project:** `requires-python`, backend, layout, the gates CI runs. *Exit:* you can name the
   package, floor, and gate commands. → [shipping.md](references/shipping.md)
2. **Install the type gate before the first test:** ruff, one type checker, blocking in CI, a
   non-increasing baseline. *Exit:* the gate fails on a deliberate error and the baseline is recorded.
   → [static-analysis-and-types.md](references/static-analysis-and-types.md)
3. **Fix layering and the error contract:** domain, application, adapters, entrypoints; one exception
   base with stable `code`s. *Exit:* the direction is an import-linter contract.
   → [architecture-and-errors.md](references/architecture-and-errors.md)
4. **Settle the static/runtime boundary:** one validation point per untrusted payload, then a typed
   object. *Exit:* no `dict[str, Any]` crosses a layer. → [patterns.md](references/patterns.md)
5. **Decide the concurrency model before writing `async def`.** *Exit:* the decision-table row is named.
   → [async-and-concurrency.md](references/async-and-concurrency.md)
6. **Write the failing test at the owning layer** — unit, property or integration, not the top.
   *Exit:* the new test fails on old code; quote that failure. → [testing.md](references/testing.md)
7. **Implement, standard library first,** justifying each dependency (Guardrail 8). → [patterns.md](references/patterns.md)
8. **Ship:** `pyproject.toml`, lock, build, image, rollout. *Exit:* every Verification command exits 0.
   → [shipping.md](references/shipping.md)

## Output Contract

| Deliverable | Must contain |
|---|---|
| Source | Files at final paths, the `pyproject.toml` diff with dependency bounds, and `py.typed` wherever the package is distributed. |
| Public API | `Symbol \| Signature \| Purpose` per public change, annotations complete, error `code`s stable. |
| Tests | The new test failing on reverted code, quoted; the property or integration test the risk required. |
| Gate output | Verbatim `ruff check`, checker and `pytest` output with exit status, plus the baseline before and after. |
| Packaging | Wheel and sdist names, `py.typed` in the wheel, image digest for a release change, `uv audit` result. |

## Risk to Gate

| Risk | Owning layer | Gate |
|---|---|---|
| A function's type changed under its callers | Type checker | Blocking CI, baseline ratchet |
| A boundary payload violates its schema | pydantic at the edge | Validate once, 422 with field paths |
| A query, constraint or transaction is wrong | Integration test | Real Postgres, migrations not `create_all` |
| A parser, serializer or money rule has an edge | Hypothesis | Invariant + shrunk counterexample |
| The suite passes but asserts nothing | Mutation testing | Budgeted survivors on core modules |
| An async path blocks or leaks a task | Review + timeout test | `py-spy`, `asyncio.timeout`, `TaskGroup` |
| A dependency sinks the fleet | `uv audit` + egress policy | PR gate on the lock |
| The image is root or unpinned | Dockerfile review | Digest tag, non-root, base minor |

## Guardrails

1. The type gate is **blocking**, one checker, a non-increasing baseline. An advisory job is not a gate:
   `continue-on-error`, `|| true` and a bare `# type: ignore` all remove the signal. `[TY]`
2. Validate untrusted values once, at the process boundary (pydantic or `ValueError`); the interior takes
   frozen dataclasses. `[PYD]`
3. Translate once, always `raise X from exc`. Never bare `except:` or `except BaseException`;
   `except Exception` only at a boundary. `[PEP8]`
4. Annotate every public signature (`-> None` explicit) with `X | None`, builtin generics and
   `collections.abc`; no `typing.Optional|Union|List|Callable` in new code. `[PEP604]`
5. All time is `datetime.now(UTC)`; transport is UTC ISO 8601 or epoch, with no lint exemption. `[DTZ]`
6. Nothing blocks the loop: blocking calls go to `asyncio.to_thread`, CPU work to
   `ProcessPoolExecutor`; every await is cancellable, cleanup in `finally`, fan-out bounded. `[ASYN]`
7. Module import has no side effects: no env read, connection, thread or logging setup; config is read
   at the composition root. `[12F]`
8. Dependency admission: stdlib first; an application uses `>=x,<y` and commits `uv.lock`; a published
   library declares a lower bound only and tracks latest in CI. `[PEP621]`
9. Every new test fails on reverted code; an invariant gets a property test; the core
   modules get a mutation budget. Coverage alone is not evidence. `[MUT]`
10. Containers: non-root, never `latest`, base minor = the newest supported (the checker targets the
    floor), `PYTHONUNBUFFERED=1`, no runtime toolchain. `[UV]`

## Review Mode

| Check | How to verify | Source |
|---|---|---|
| Gate actually blocks | `grep -n "continue-on-error\|\|\| true" .github/workflows/*.yml` — none | `[TY]` |
| Suppression budget | `rg -o "type: ignore\|# noqa" src \| wc -l` — not higher than the baseline | `[RUFF]` |
| No swallowed error | `ruff check --select BLE,TRY,EM,LOG,G .` | `[PEP8]` |
| Fully annotated | Zero diagnostics, or a baseline that did not rise | `[TY]` `[PYRIGHT]` |
| Aware datetimes | `ruff check --select DTZ .` | `[DTZ]` |
| No blocking call in `async` | `rg -n "time\.sleep\|requests\.\|open\(" src` — inspect callers | `[ASYN]` |
| Injection sinks | `ruff check --select S .`; SQL is bound, sort keys are mapped | `[OWASP]` |
| Boundary is typed | `rg -n "dict\[str, Any\]" src` — only in an adapter's parse | `[PYD]` |
| Lock current | `uv sync --locked` exits 0 | `[UV]` |
| Tests have teeth | `mutator src/<core>/` — survivors within budget; `mutmut` for statement-level mutants | `[MUT]` |
| Property layer exists | `rg -l "hypothesis" tests/` covers parsers and money | `[HYP]` |
| `py.typed` shipped | `unzip -l dist/*.whl \| grep py.typed` | `[PYPA]` |

## References

| File | Load when |
|---|---|
| [architecture-and-errors.md](references/architecture-and-errors.md) | Layers, workspace layout, circular imports, plugins, the SDK/app split, exceptions, boundary mapping. |
| [patterns.md](references/patterns.md) | Version gates, typing depth, containers, enums, stdlib-vs-dependency, dataclasses, generators, paths. |
| [static-analysis-and-types.md](references/static-analysis-and-types.md) | Ruff, the ty/pyright/mypy choice, the adoption ladder and baseline ratchet, suppressions, stubs, `py.typed`. |
| [async-and-concurrency.md](references/async-and-concurrency.md) | asyncio vs threads vs processes; TaskGroup, timeouts, cancellation, queues, shutdown, free-threading. |
| [data-and-storage.md](references/data-and-storage.md) | SQLAlchemy 2.1, unit of work, isolation, Alembic expand/contract, pooling, scaling queries, outbox, caching. |
| [testing.md](references/testing.md) | **The test spine:** risk-to-layer, pytest 9, fixtures, Hypothesis, testcontainers, mutation with `mutator`, coverage, third-party stubs and drift probes, LLM replay with invariant assertions, CI tiers. |
| [services.md](references/services.md) | FastAPI/Django choice, lifespan, middleware, DI, error mapping, auth, background work, health, workers. |
| [observability.md](references/observability.md) | Logging, correlation, metrics, OpenTelemetry, SLO burn-rate alerts, error tracking, production profiling. |
| [performance.md](references/performance.md) | Profiling tools, where Python is slow, batching, memory, startup, the extension ladder, benchmarks, load tests. |
| [security.md](references/security.md) | Threat model, injection, files, SSRF, subprocess, deserialization, secrets, Argon2id, JWT/sessions, authz, supply chain. |
| [cli-and-automation.md](references/cli-and-automation.md) | CLI structure, exit codes, streams, the agent-facing contract, PEP 723 scripts, testing and distribution. |
| [shipping.md](references/shipping.md) | `pyproject.toml`, uv workspaces, lock policy, release, native wheels, CI, container, Kubernetes, rollout. |

## Verification

```console
uv run ruff check .
uv run ruff format --check .
uv run pyright                     # or: uv run ty check (or experimental: uv check) — one blocking checker
uv run pytest -q -m "not integration and not e2e and not probe"
uv build
python3 scripts/check.py
```

- [ ] An LLM path replays a fixture offline and asserts schema plus business invariants, never prose.

## Sources

| Tag | Source |
|---|---|
| `[PEP8]` | https://peps.python.org/pep-0008/ |
| `[PEP604]` | https://peps.python.org/pep-0604/ |
| `[PEP621]` | https://peps.python.org/pep-0621/ |
| `[PEP639]` | https://peps.python.org/pep-0639/ |
| `[PEP723]` | https://peps.python.org/pep-0723/ |
| `[PEP735]` | https://peps.python.org/pep-0735/ |
| `[PEP799]` | https://peps.python.org/pep-0799/ |
| `[PYPA]` | https://packaging.python.org/en/latest/guides/ |
| `[PYD]` | https://docs.pydantic.dev/ |
| `[UV]` | https://docs.astral.sh/uv/ |
| `[RUFF]` | https://docs.astral.sh/ruff/ |
| `[TY]` | https://docs.astral.sh/ty/ |
| `[PYRIGHT]` | https://microsoft.github.io/pyright/ |
| `[MYPY]` | https://mypy.readthedocs.io/ |
| `[PYTEST]` | https://docs.pytest.org/en/stable/ |
| `[HYP]` | https://hypothesis.readthedocs.io/ |
| `[TC]` | https://testcontainers-python.readthedocs.io/ |
| `[MUT]` | mutmut — https://mutmut.readthedocs.io/ · mutator — https://github.com/unclebob/mutator |
| `[OTEL]` | https://opentelemetry.io/docs/languages/python/ |
| `[ASYN]` | https://docs.python.org/3/library/asyncio-task.html |
| `[DTZ]` | https://docs.astral.sh/ruff/rules/#flake8-datetimez-dtz |
| `[OWASP]` | https://owasp.org/www-project-cheat-sheets/ |
| `[12F]` | https://12factor.net/ |
| `[FREE]` | https://py-free-threading.github.io/ |
