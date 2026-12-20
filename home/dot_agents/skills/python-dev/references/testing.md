# Python Testing Reference

**Load this reference when:** building or repairing a pytest suite — its configuration, layer
allocation, fixtures, property tests, containers, mutation, coverage, parallelism and CI tiers. The
type gate catches the shape of a value; the tests catch its behaviour. Neither substitutes for the
other, and a test that cannot fail is decoration.

## Contents

- [Risk to layer](#risk-to-layer) · [Configuration](#configuration) · [Cases](#cases) · [Fixtures](#fixtures) · [Fakes over mocks](#fakes-over-mocks)
- [Property tests](#property-tests) · [Integration with containers](#integration-with-containers) · [Database fixture](#database-fixture)
- [Async tests](#async-tests) · [API and contract tests](#api-and-contract-tests) · [External APIs you cannot run](#external-apis-you-cannot-run) · [LLM APIs](#llm-apis-non-deterministic-output) · [E2E](#e2e)
- [Mutation testing](#mutation-testing) · [Coverage](#coverage) · [Parallel and fast](#parallel-and-fast)
- [CI tiers](#ci-tiers) · [Flakes](#flakes) · [What a good suite contains](#what-a-good-suite-contains)

## Risk to layer

Python makes it cheap to write a test that exercises the code and asserts nothing about the risk. The
allocation below is the defence: name the risk, then pick the cheapest layer that can observe it.

| Risk | Owning layer | Why not lower |
|---|---|---|
| A business rule, a boundary, a money calculation | Unit test on a pure function | — |
| A parser, serializer, normalizer, or a round-trip | Hypothesis property test | Examples cover the cases you thought of |
| SQL dialect, constraint, transaction, ORM mapping | Integration test on a real Postgres (testcontainers) | SQLite accepts and rejects a different subset |
| A response shape, status code, auth rule | API test through the ASGI app + `httpx` | A unit test on the handler skips middleware and serialization |
| A queue message / event schema | Contract test against the consumer's parser | The producer and consumer drift independently |
| Another team's HTTP API | Pact (consumer-driven) or a schema test | Mocking the client proves only that the mock works |
| A third-party API with no sandbox | Stub at the HTTP boundary + a nightly probe | The PR must stay offline; only real calls see provider drift |
| An LLM output whose wording or shape moved | Recorded replay + invariant checks | A fixed-value assertion is a false red and, once relaxed, a false green |
| Login, checkout, payment | One E2E per money path (Playwright) | Everything else is cheaper below |
| Test quality itself | Mutation testing on the core modules | Coverage cannot tell an assertion from a call |

The order of defence is the type gate, then the cheapest test layer that can fail for the risk, then
the next layer only where the lower one is blind. A defect that a unit test can catch but is left to
E2E is a defect that will be diagnosed from a screenshot.

## Configuration

pytest 9 reads TOML natively under `[tool.pytest]` (an INI-typed `[tool.pytest.ini_options]` table also
still works, but never both). `[PYTEST]` `strict = true` turns on the strict flags as a group — markers, config,
parametrization ids and xfail — so a typo in a marker is an error, not a silently skipped test.

```toml
# pyproject.toml — requires pytest >= 9.2
[dependency-groups]
dev = [
    "pytest>=9.2,<10",
    "pytest-asyncio>=1.4,<2",
    "pytest-cov>=7.1,<8",
    "pytest-xdist>=3.6,<4",
    "hypothesis>=6.170,<7",
    "testcontainers>=4.15,<5",
]

[tool.pytest]
minversion = "9.2"
testpaths = ["tests"]
addopts = ["-ra"]
strict = true                       # strict_config + strict_markers + strict_parametrization_ids + strict_xfail
asyncio_mode = "strict"
asyncio_default_fixture_loop_scope = "function"
timeout = "60"                      # pytest-timeout: a hung test fails the run, not the CI job
markers = [
    "slow: long-running test; deselected in the local loop",
    "integration: needs Docker or a real service; runs in the PR/nightly jobs",
    "e2e: browser-driven; runs on the money paths only",
    "probe: calls the real external API; nightly only, never a PR gate",
]
filterwarnings = ["error"]
```

- `filterwarnings = ["error"]` turns a deprecation into a failing test at the moment its cause is
  upgraded — the only cheap time to fix it. Add a narrow `ignore` with a reason and an upstream link
  when a dependency emits one you cannot fix.
- **`xfail(strict=True)` is for a known bug with a link** — it fails the suite if the bug is fixed
  without removing the marker. `skip` is for a platform that cannot run the test; a skip that hides a
  broken feature is a deletion with better manners.
- `timeout` needs `pytest-timeout`; without it one deadlock holds the whole `-n auto` job.
- `asyncio_mode = "strict"` requires `@pytest.mark.asyncio` on every async test; `auto` collects them
  without the marker — pick one for the whole suite, never per file.
- **Tests are inside the type gate**: `include = ["src", "tests"]`. A fixture annotated `Iterator[T]`
  that yields a `Session`, or a factory whose return type drifted, is a bug the checker catches for
  free. Type-checking tests is also what keeps a fake honest against its protocol.
- `asyncio_default_fixture_loop_scope` is pinned deliberately: the plugin derives it from fixture
  scope, and a future default change would silently alter what a session fixture shares.

## Cases

A table of cases with named ids beats a loop: the failure output says which input broke.

```python
# tests/test_text.py — requires pytest >= 9.2
import pytest

from mypkg.text import slugify


@pytest.mark.parametrize(
    ("value", "expected"),
    [("Hello World", "hello-world"), ("  Trim  Me  ", "trim-me"), ("UPPER", "upper")],
    ids=["spaces", "padded", "uppercase"],
)
def test_slugify(value: str, expected: str) -> None:
    assert slugify(value) == expected
```

- **One axis per `parametrize`**; a cross-product is intended only when both axes matter, and
  `pytest.param(..., marks=pytest.mark.slow)` tags a single case.
- **pytest 9 subtests** cover a loop whose cases are known only at runtime (`with subtests.test(...)`);
  each failure is reported separately instead of stopping at the first assert.
- **Floats compare with `pytest.approx`**, never `==`: `assert total == pytest.approx(0.3)`.
- A case that once failed stays in the table: the parametrized case is the regression test, with no
  second test to drift.

## Fixtures

A fixture is a generator with `yield`: setup before, teardown after, and teardown runs even when the
test raises. Reach for the built-ins before writing one: `tmp_path`, `monkeypatch`, `capsys`,
`caplog`, `request`, `tmp_path_factory`.

| Scope | Use for | Danger |
|---|---|---|
| `function` | A client, a session, a temporary database row | The default; costs setup per test |
| `class` / `module` | An expensive read-only resource | State leaks between tests in the scope |
| `session` | A container, an event loop-bound engine, a schema | Teardown runs once; a failure poisons every later test |
| `package` | A package-level service | Rarely worth the loss of isolation |

```python
# tests/conftest.py — requires Python >= 3.15
from collections.abc import Iterator
from pathlib import Path

import pytest


@pytest.fixture
def workspace(tmp_path: Path) -> Iterator[Path]:
    """A scratch directory; teardown runs even when the test raises."""
    target = tmp_path / "workspace"
    target.mkdir()
    yield target
```

A **factory fixture** beats a fixture per object: the test asks for what it needs, with sensible
defaults and no hidden ordering.

```python
# tests/conftest.py — requires pytest >= 9.2
from collections.abc import Callable

import pytest


class User:
    def __init__(self, user_id: str, email: str) -> None:
        self.id = user_id
        self.email = email


@pytest.fixture
def make_user() -> Callable[..., User]:
    counter = 0

    def factory(*, email: str | None = None) -> User:
        nonlocal counter
        counter += 1
        return User(f"u{counter}", email or f"u{counter}@example.test")

    return factory


def test_factory_produces_unique_ids(make_user: Callable[..., User]) -> None:
    assert make_user().id != make_user().id
```

**Environment isolation.** Python's globals — `os.environ`, module caches, logging configuration,
singletons — leak between tests. An `autouse` fixture that snapshots and restores `os.environ` is
cheaper than diagnosing a test that passes only in one order. Pair it with `pytest-randomly`: the seed
is printed in the header, so a failure reproduces with `-p randomly --randomly-seed=<seed>`.

## Fakes over mocks

A **fake** implements the protocol with real behaviour (an in-memory repo, a clock you advance); a
**mock** records calls and returns canned answers. Prefer fakes for your own collaborators: they are
reusable, they cannot drift from the interface without a type error, and the test asserts on state
rather than on wiring.

Reserve `patch` for third-party call sites, and patch **where the name is looked up**.

```python
# tests/test_client.py — requires Python >= 3.15
from unittest.mock import patch

from mypkg.client import fetch_status


def test_fetch_status_returns_the_status_code() -> None:
    # `urlopen` is looked up in `mypkg.client`'s globals, so that is the name to patch.
    with patch("mypkg.client.urlopen", autospec=True) as urlopen_mock:
        urlopen_mock.return_value.__enter__.return_value.status = 200
        assert fetch_status("https://example.test/health") == 200

    urlopen_mock.assert_called_once_with("https://example.test/health", timeout=5)
```

| Need | Use |
|---|---|
| Replace a function or object | `unittest.mock.patch(..., autospec=True)` |
| Replace an `async def` target | `patch(..., new_callable=AsyncMock)` |
| Replace an env var, an attribute or `sys.path` | the `monkeypatch` fixture |
| Fake an HTTP service | `respx` (httpx) or `responses` (requests) — never patch `urlopen`/`requests.get` |
| A protocol-shaped collaborator (clock, repo, client) | a hand-written fake class; no mocking library needed |
| A database in a unit test | a repository fake, not a mocked `Session` |

- `@patch("mypkg.client")` replaces the module object; the code under test then calls
  `mypkg.client.urlopen(...)` on a mock and gets a child mock, so configuring the module mock changes
  nothing observable. Patch the symbol that is called, in the namespace where it is looked up.
- `autospec=True` makes the mock enforce the real signature; `AsyncMock` is required for `async def`
  targets — a `MagicMock` returns a non-awaitable.
- Never patch `datetime.now`, `time.time` or `uuid.uuid4`: inject a `Clock`/`IdFactory` protocol and
  advance a fake. Patching a C-level builtin leaks into other modules and threads.

## Property tests

Hypothesis generates inputs a hand-written table never covers. Use it where an invariant is cheaper to
state than the cases: parsers, serializers, normalizers, money arithmetic, state machines, encoders.

```python
# tests/test_slug.py — requires hypothesis >= 6.170
from hypothesis import example, given, settings
from hypothesis import strategies as st

from mypkg.text import slugify


@settings(max_examples=200, deadline=None)
@given(st.text())
@example("  --Hello--  ")
def test_slug_is_idempotent_and_safe(value: str) -> None:
    slug = slugify(value)
    assert slugify(slug) == slug
    assert all(char.isalnum() or char == "-" for char in slug)
```

- **State the invariant**, not "does not raise": `decode(encode(x)) == x`, monotonicity, idempotence,
  conservation (`sum(parts) == total`), `sorted(xs) == sorted(permutation(xs))`.
- `@example(...)` keeps a case that once broke the code as a regression test. Hypothesis also
  **shrinks** a failing input to the smallest one that still fails — read the shrunk value, not the
  first traceback.
- `deadline=None` suits slow-but-finite work; never raise the deadline to hide a performance
  regression, and keep `HealthCheck.too_slow` enabled elsewhere.
- `st.from_type(T)` derives a strategy from annotations, `st.builds(...)` covers a dataclass,
  `st.composite` composes related values (a valid interval, a matching id pair).
- `RuleBasedStateMachine` is for bugs that depend on a **sequence** — a cache, a queue, a ledger. It
  runs the same operations in generated orders and shrinks to the shortest failing sequence.
- **Profiles**: a default CI profile (`max_examples=100`, database on) and a nightly exhaustive one
  (`max_examples=2000`, `derandomize=False`) selected through `settings.register_profile` and
  `HYPOTHESIS_PROFILE`. Persist the example database (`.hypothesis/`) in CI so a failure reproduces.

## Integration with containers

testcontainers-python starts a real service in Docker: Postgres, MySQL, MongoDB, Kafka, RabbitMQ,
Redis, LocalStack. `[TC]` It catches what a mock cannot — SQL dialect differences, driver behaviour,
connection-pool limits, serialization compatibility, broker semantics.

```python
# tests/conftest.py — requires testcontainers >= 4.15
from collections.abc import Iterator

import pytest
from testcontainers.community.postgres import PostgresContainer


@pytest.fixture(scope="session")
def postgres() -> Iterator[PostgresContainer]:
    """One container per session: start cost is paid once, not per test.

    `start()` waits for the exposed port by default; add an explicit
    `waiting_for(LogMessageWaitStrategy(...))` when the port opens before
    the service is usable.
    """
    with PostgresContainer("postgres:17-alpine", driver="asyncpg") as container:
        yield container
```

| Rule | Why |
|---|---|
| Session-scoped container, function-scoped schema or transaction | Starting Postgres per test is minutes; truncating tables is milliseconds |
| Wait on a log line or a port, never `sleep` | `container.waiting_for(LogMessageWaitStrategy(...))` and `HttpWaitStrategy` are conditions; a sleep is a race |
| Pin the image tag (`postgres:17-alpine`) | `latest` changes under the suite and the failure looks like code |
| Give each xdist worker its own database (`CREATE DATABASE test_<worker_id>`) | Workers sharing one database corrupt each other's data and deadlock |
| Migrations, not `create_all`, build the schema | A model change with no migration must fail the suite |
| Mark the tests `integration` | The default loop stays Docker-free and fast |

Django projects can let the container infer services from settings (`django-testcontainers-plus`);
Flask/FastAPI projects usually need only Postgres and Redis. Kafka and a broker are worth a container
only when the consumer code is under test — a `respx` fake covers the producer's HTTP shape.

## Database fixture

Two traps decide this section. **In-memory SQLite is per-connection**: with the dialect's default
`SingletonThreadPool`, a second thread or a `-n auto` worker gets a *different, empty* database.
**Nothing creates the schema** unless the fixture does, and a schema from `create_all` is not the schema
Alembic builds.

```python
# tests/conftest.py — requires sqlalchemy >= 2.1
from collections.abc import Iterator

import pytest
from sqlalchemy import Engine, create_engine
from sqlalchemy.orm import Session, sessionmaker
from sqlalchemy.pool import StaticPool

from myapp.adapters.db.models import Base


@pytest.fixture(scope="session")
def engine() -> Iterator[Engine]:
    """One shared in-memory database for the whole session.

    `StaticPool` keeps a single connection alive, so every session and every
    thread sees the same database; `check_same_thread=False` allows that one
    connection to be used from the test thread.
    """
    test_engine = create_engine(
        "sqlite+pysqlite:///:memory:",
        poolclass=StaticPool,
        connect_args={"check_same_thread": False},
    )
    Base.metadata.create_all(test_engine)
    try:
        yield test_engine
    finally:
        test_engine.dispose()


@pytest.fixture
def db_session(engine: Engine) -> Iterator[Session]:
    """A session that never commits: the transaction is discarded on the way out."""
    with sessionmaker(bind=engine)() as session:
        yield session
        session.rollback()
```

- Use a real Postgres (testcontainers) once the query needs `ON CONFLICT`, `RETURNING`, `jsonb`, window
  functions or transactional DDL — SQLite accepts some and rejects others, so a green suite proves
  nothing about production.
- An async session fixture needs the same `StaticPool` treatment via `create_async_engine`; without it
  each `AsyncSession` opens a fresh empty memory database.
- With a container, run `alembic upgrade head` once per session and give each test a transaction that
  rolls back. A test that needs to commit (`transaction=True` in pytest-django) gets its own truncated
  database instead.

## Async tests

Every async test needs the plugin installed and `asyncio_mode` configured; under `strict`, the marker
too.

```python
# tests/test_async_client.py — requires pytest-asyncio >= 1.4
import pytest

from mypkg.async_client import fetch_all


@pytest.mark.asyncio
async def test_fetch_all_returns_one_result_per_key() -> None:
    results = await fetch_all(["a", "b"])
    assert [result["key"] for result in results] == ["a", "b"]
```

Test the cancellation and timeout paths too: `asyncio.timeout` around a deliberately slow fake, asserting
the timeout surfaces instead of hanging the suite. A test that awaits a never-completing coroutine
without `timeout` is a hung CI job, not a test.

`anyio` has its own pytest plugin (`pytest-anyio`, `anyio_mode`) — do not install both `pytest-asyncio`
and the anyio plugin for the same tests; pick the backend the application uses.

## API and contract tests

Test the ASGI app through its real stack — middleware, validation, serialization, error mapping — with
`httpx.ASGITransport` or `TestClient`. A unit test on the route function skips every layer that maps an
`AppError` to a status.

```python
# tests/test_api.py — requires httpx >= 0.28
import httpx
from fastapi import FastAPI

from myapp.entrypoints.http import create_app


def test_create_order_rejects_unknown_field() -> None:
    app: FastAPI = create_app()
    transport = httpx.ASGITransport(app=app)
    client = httpx.Client(transport=transport, base_url="http://test")
    response = client.post(
        "/orders",
        json={"sku": "A-1", "quantity": 1, "price_cents": 100, "extra": True},
    )
    assert response.status_code == 422
```

- **Contract with another service**: `pact-python` (consumer-driven) or a JSON-schema/OpenAPI check.
  Pact proves the provider returns what the consumer expects; a schema check proves the document is
  valid, not that the provider implements it.
- **Property-test the API**: `schemathesis` reads the OpenAPI document and generates requests,
  including invalid ones. Run it on the PR tier for the endpoints that change; it finds the 500s that
  hand-written cases miss.
- **Snapshot the OpenAPI document** (`openapi.json` diff) to make a breaking contract change visible in
  review.
- Assert the error body's `code`, not the English message: messages are copy, codes are an interface.

## External APIs you cannot run

An HTTP dependency with no sandbox and no container you can start splits into three layers; only the
drift probe is non-blocking.

| Layer | Blocks the PR | What it proves | Tool |
|---|---|---|---|
| HTTP stub | Yes | URL building, headers, serialization, status and error mapping, retry; a recorded cassette proves the exact wire shape still parses | `respx` (httpx), `responses` (requests), `pytest-httpx`; VCR.py for recorded replay |
| Consumer contract | Yes | The expectation you recorded still matches what you believe the API does | `pact-python` 4.x; the pact file in VCS |
| Drift probe | No — scheduled | The provider still behaves as expected | `@pytest.mark.probe` on a cron + `openapi-core`/`jsonschema` + `oasdiff` |

- **Stub at the library boundary.** `respx` and `responses` intercept the client library, so the URL
  assembly, headers, serialization and error mapping all execute. Assert the outgoing request and
  script the edges: `429` with `Retry-After`, a `5xx`, a malformed body, a timeout.
- **Never `mocker.patch("requests.get")`** (or `httpx.get`): that replaces the function containing the
  wiring, leaving a test that proves a mock was called.
- **VCR.py records reality once and replays it offline.** It carries the real headers and encoding a
  hand-written stub forgets, but a cassette expires: a scheduled re-record job is mandatory, and
  secrets must be filtered before the cassette is committed.
- **`pact-python` without provider-side verification only pins your own reading of the API**; it
  cannot see the provider change. Commit the pact file and verify on the provider side when you can.
- **The probe is the only layer that sees drift.** Mark it `probe`, exclude it from the default run
  (`-m "not probe"`), and let a nightly job call the real endpoint with a sandbox key: assert the
  status, validate the body against the OpenAPI schema (`openapi-core`) or the pydantic model, and
  alert. `oasdiff breaking` on the spec is cheaper when one exists.
- **The PR suite never calls the real endpoint**: quotas, rate limits and provider flakes would make
  it non-deterministic.

## LLM APIs: non-deterministic output

A model answer is a sample, not a value: `temperature=0` still drifts between model versions. Asserting a literal value misfires on rephrasing, and loosening it to `in body` stops noticing type
drift. Assert the **invariant**; provider failure is its own risk.

| Layer | Blocks the PR | What it proves | Tool |
|---|---|---|---|
| Record/replay | Yes | The real SDK, httpx and streaming path run offline and deterministically | `llm-mock` (`@pytest.mark.llm_replay`), or VCR.py via `pytest-recording` |
| Protocol stub | Yes | Request shape, headers, error branches | `respx`/`responses` with the OpenAI/Anthropic wire format |
| Invariants | Yes | Shape and business rules hold, not wording | pydantic model + explicit checks |
| Resilience | Yes, or a dedicated suite | `429`/`5xx`/timeout/stream cut → retry, bounded backoff, degrade, fail closed | `respx` `side_effect`, a failing `httpx` transport, `agentverify` |
| Drift probe | No — scheduled | The provider still matches the schema | `@pytest.mark.probe`, one or two real calls |

- **Record once, replay forever.** `llm-mock` is a pytest plugin that intercepts the OpenAI/Anthropic
  SDK at the `httpx`/`respx` layer without touching application code: record with `mode="record"`,
  replay with `@pytest.mark.llm_replay(fixture=...)`. Commit the JSON fixtures and re-record on a model
  bump and on a schedule. VCR.py (`pytest-recording`) is the generic alternative.
- **Assert shape and business rules, never the prose.** Validate with the pydantic model, then check
  rule (non-negative amount, conserved total, the action actually invoked); reject system-prompt
  leakage and unknown fields where the contract is closed.
- **Pin the model id** in the fixture; equal input does not imply equal output.
- **Resilience is a separate layer.** `respx` can raise `httpx.TimeoutException` or return `429`/`5xx`
  on a scripted sequence; assert the attempt count and a bounded backoff with a fake clock, and that a
  truncated stream surfaces as an error. `agentverify` packages fault injection, live sampling and
  judge calibration when the agent loop itself is under test.
- **Hypothesis generates the inputs; the invariant is the oracle.**
- **Pin `llm-mock` and `agentverify`**: both are young; `respx` plus VCR.py is the fallback.
- **Only the probe sees drift in the provider**; it alerts and never blocks a merge.

## E2E

E2E is the expensive layer and the only one that proves the browser + backend + database work
together. Keep it to the money paths: login, checkout, payment, the one workflow a customer cannot
work around.

```python
# tests/e2e/test_checkout.py — requires pytest-playwright >= 0.7
from playwright.sync_api import Page, expect


def test_checkout_completes(page: Page, live_server_url: str) -> None:
    page.goto(f"{live_server_url}/cart")
    page.get_by_role("button", name="Checkout").click()
    expect(page.get_by_role("heading", name="Order confirmed")).to_be_visible()
```

- **Semantic locators**: `get_by_role`, `get_by_label`, `get_by_text`. A CSS/XPath selector couples
  the test to the markup; the accessibility tree is the contract the user also sees.
- **Auto-waiting**: `expect(...)` retries; a `time.sleep` is a bet on the machine's speed. Never sleep.
- **Isolation**: one `browser_context` per test (or per worker), a database seeded through the API,
  and no dependence on another test's state.
- **Path-triggered CI**: run the E2E job only when the frontend, the API contract or the routes change.
  A full E2E on every PR is minutes of feedback for a docs-only change.
- **Trace on failure**: `--tracing=retain-on-failure` turns a flake into a replayable artefact.

## Mutation testing

Coverage proves a line ran; mutation testing proves a test would notice if it were wrong. A mutant is a
small semantic change — `>` to `>=`, `+` to `-`, a deleted statement — and the suite "kills" it if some
test fails. Survivors are assertions you did not write.

| Tool | Model | Strength | Limit |
|---|---|---|---|
| `mutmut` (3.8+) | In-place, function-level mutants; incremental cache | Fast, a browser UI, good default operators | Cannot mutate inside or remove a decorated function — blind to decorators and whole-function deletion |
| `mutator` (with `crapper`/`dryer`) | Operator and literal mutants in symlink overlays; per-file snapshot in `.metrics/mutate` | One runner across Python, Go, Rust and TypeScript; `--changed` scopes to the diff; reruns are incremental | No statement deletion or return-value mutants; a mutant that hangs or breaks an import counts as killed |
| `cosmic-ray` | Operator-based, separate execution session; distributed workers | More operators, class/module level | An in-place runner killed by a timeout can leave the mutated source on disk — run it in a disposable checkout |
| `mutmut` with `process_isolation` | Mutants run in parallel; `forkserver` per worker | A large module finishes in CI time | Adding xdist inside a mutant multiplies processes for one test run; the parallelism belongs to mutmut |

```toml
# pyproject.toml — mutmut 3 reads the paths from here, not from the command line
[tool.mutmut]
source_paths = ["src/"]
pytest_add_cli_args_test_selection = ["tests/", "-m", "not integration and not e2e and not probe"]
# A fork-unsafe test setup (gevent, grpc, torch) needs a clean server per worker.
process_isolation = "forkserver"
# Only mutate lines a test actually ran: unreachable-code mutants are noise.
mutate_only_covered_lines = true
```

```bash
mutmut run "pricing*"                # one module or function by wildcard
mutmut results                       # survived mutants, with line numbers
mutmut browse                        # inspect a survivor, retest it, write it to disk
mutmut tests-for-mutant <name>       # the tests this mutant gets, and why
```

`mutator` (installed beside `crapper` and `dryer`) rewrites operators and literals in place and runs the suite once per mutant in a symlink overlay, leaving the working tree untouched:

```bash
mutator --scan src/pricing/                  # sites per function, no test runs
mutator --changed                            # only files git reports as added or modified
mutator src/pricing/ --lines 42,43           # one function's sites
mutator --changed --test-command "uv run pytest -q -m 'not integration and not e2e and not probe'"
```

- **Exit codes:** `2` the baseline suite failed and nothing was recorded, `3` at least one mutant survived, `0` every executed mutant died *or nothing ran*.
- **The baseline runs in the project root** with the project interpreter (`.venv`, else the runner's own): `-m pytest` when the project declares pytest, otherwise `-m unittest discover`. An uninstalled `src/` layout fails it with exit `2` until the command puts `src` on the path — `--test-command "PYTHONPATH=src …"` does.
- **A kill is a failed test command, not an assertion.** A mutant that raises on import, or that hangs past the timeout (10× the baseline, minimum 2 s), is recorded `killed`; a suite that sleeps or retries its way to green kills mutants by accident.
- **Uncovered sites never run** and stay out of the score; coverage is coverage.py LCOV unless `--reuse-coverage` reads a report already on disk. A run whose coverage command collected nothing reports every site uncovered and still exits `0`.
- **What it mutates:** `and`/`or`, arithmetic and comparison swaps, `not` and unary `-` removal, `True`/`False`, `0`/`1`. It never deletes a statement or replaces a return value, so a whole missing branch survives it — that is what `mutmut` adds.
- **Survivors are the work:** write the test that fails on that mutant and re-run `--lines`, or record it as equivalent. `.metrics/mutate` keeps killed outcomes for unchanged functions, so a rerun costs only survivors plus rewritten functions.

- **Scope, not threshold**: mutate the domain core, money arithmetic, permission checks and parsers.
  A repo-wide 80% target is a slow suite with a lot of equivalent mutants; an 80% score on the pricing
  module is a statement about the code that charges people. Start a core module at **80%**, and treat
  a drop as a missing assertion in the change that caused it.
- **Budget the survivors** like a coverage floor: record the count, fail when it rises. A new survivor
  is an assertion the change failed to add.
- **Nightly, not PR**: a mutation run is 10–100× the suite's cost. The PR tier gets the type gate and
  the fast tests; the nightly tier gets the mutation audit.
- **Equivalent mutants exist**: a mutation that preserves behaviour (a log string, a redundant check)
  cannot be killed. Mark it and move on; do not contort the code to kill it.
- **Mutate the tests, not the framework**: exclude migrations, generated code and `Protocol` stubs
  from the mutation paths.

## Coverage

```toml
# pyproject.toml
[tool.coverage.run]
branch = true          # a line covered is not a branch covered
relative_files = true  # paths in CI match paths locally
source = ["src"]

[tool.coverage.report]
skip_covered = true
show_missing = true
```

```bash
pytest --cov --cov-report=term-missing
```

- `--cov` with no value reads `source`; naming a package by hand (`--cov=pkg` under a `src/` layout)
  usually reports 0%, because the importable name is the directory under `src/`.
- **A single global number hides the package that matters**: one well-tested utility can hold the total
  at 80% while the pricing module sits at 20%. Gate the unit that matters — per file/package, or per
  diff — and keep the global `--cov-fail-under` only as a backstop that ratchets upward. Coverage is a
  search tool, never a target.
- **Per-file gate without another service**: `coverage json -q`, then fail on any file below the floor
  (start at 70 and ratchet). Raise it when the number rises; never lower it in the same commit that
  removes tests.
- **Diff coverage** binds the change: the lines a PR adds are covered, while legacy debt is left alone.
  Whatever the tool, the question is "did this change ship untested lines", not "is the number high".
- A branch that cannot be reached is better deleted than covered.

## Parallel and fast

| Command | Purpose |
|---|---|
| `pytest -x` | Stop at the first failure |
| `pytest -k "name"` | Run tests whose name matches |
| `pytest -m "not slow and not integration and not e2e and not probe"` | The local loop |
| `pytest --lf` | Re-run only the tests that failed last time |
| `pytest -n auto --dist worksteal` | Parallel across processes; work-stealing rebalances the tail |
| `pytest --durations=10` | The ten slowest tests |
| `pytest -p randomly --randomly-seed=last` | Reproduce an order-dependent failure |

`-n auto` requires independence: no shared mutable state, no ordering assumption, each test creating its
own data and its own database or schema. A serial 4-minute suite does not become 30 seconds from
parallelism alone — the tail dominates. `worksteal` assigns the next test to whichever worker is free,
which is why it beats static chunking on a suite where a few tests are 50× the median.

Other levers, in order of return: mark the slow tests and deselect them locally; make the container
session-scoped; replace a per-test schema build with a per-test transaction; cache the Hypothesis
database; and delete tests that assert framework behaviour.

## CI tiers

| Tier | Runs | Budget |
|---|---|---|
| **pre-commit / local** | `ruff check` + `ruff format --check`; type check on changed packages; `pytest -n auto -m "not slow and not integration and not e2e and not probe"` | < 60 s for the loop |
| **PR** | Full ruff + full type check; unit + property tests; fast integration (Postgres, Redis containers); per-file coverage and diff coverage; `uv audit`; `ruff --select S`; never `probe` | < 10 min |
| **nightly** | Full testcontainers matrix (Postgres/Kafka/Redis); Hypothesis exhaustive profile; `mutmut` on core modules; `schemathesis` on changed endpoints; `pytest -m probe` against the real API with a sandbox key | minutes, not blocking a merge |
| **release** | E2E money paths; Pact verification; install the built wheel in a clean environment and run the smoke command; `py.typed` in the wheel; dependency licence check | minutes |

The PR tier must not depend on the nightly tier being green: a red nightly is a backlog item, a red PR
blocks the merge. The release tier runs the artefact that will actually be published, not the source
tree.

## Flakes

- **Quarantine, do not retry.** A flaky test moves to a quarantine marker/file with an owner and an
  issue; it still runs nightly but does not block the PR. Fix within the sprint — a quarantine without
  a deadline is a deletion with extra steps.
- **Never retry the gate.** `pytest-rerunfailures` on the whole suite teaches the team that red is
  noise. Retry only a named external dependency with a linked issue, and count the retries as a defect.
- **Find the cause**: order dependence (`pytest-randomly` seed), shared state (module cache, env),
  time (`datetime.now` patched?), network (`respx` missing a route), or a real race the parallel run
  exposed. `-n auto` failing where serial passes usually means a module-level cache.
- A flake that survives one sprint of investigation is a design signal: the test is asserting an
  implementation detail, or the code has a real race.

## What a good suite contains

- A test that fails when the implementation is reverted — run it, quote the failure.
- One behaviour per test, named for the behaviour (`test_user_rejects_invalid_email`), not for the
  function (`test_user_2`).
- Failure output that contains the input: parametrized `ids`, or `assert result == expected, payload`.
- Error paths, not only the happy path: exception type, `code`, and the state left behind.
- No shared mutable state, no dependence on another test's side effect or execution order; the same
  results under `-n auto` as serially; injected time, randomness and identifiers.
- A property test where an invariant exists, and an integration test where the database is the
  behaviour under test.
- For the core modules, a mutation score with a budget: the assertion that would have caught the bug
  that motivated the test.
