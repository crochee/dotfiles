# Python Services Reference

**Load this reference when:** building or reviewing an HTTP service — framework choice, application
lifecycle, middleware, dependency injection, error mapping, authentication, background work, streaming,
pagination, health endpoints, server workers or graceful shutdown. The framework is the smallest
decision here; the boundaries are the ones that fail.

## Contents

- [Framework choice](#framework-choice) · [Application lifecycle](#application-lifecycle) · [Middleware](#middleware)
- [Dependencies](#dependencies) · [Error mapping](#error-mapping) · [Authentication and sessions](#authentication-and-sessions)
- [Background work](#background-work) · [Streaming and WebSockets](#streaming-and-websockets) · [API shape](#api-shape)
- [Timeouts and load shedding](#timeouts-and-load-shedding) · [Health and shutdown](#health-and-shutdown)
- [Servers and workers](#servers-and-workers) · [Django specifics](#django-specifics) · [Anti-patterns](#anti-patterns)

## Framework choice

Pick by the shape of the application, not by benchmark charts. A framework you can debug at 3 a.m. beats
one that wins a synthetic requests-per-second test.

| Framework | Model | Choose when | Cost |
|---|---|---|---|
| **FastAPI** (0.167) | ASGI, pydantic models, `Depends` | A typed JSON API is the product; OpenAPI matters | Its DI is a small DSL; keep the graph in plain functions too |
| **Django** (6.1) | Full stack, ORM, admin, templates | You need auth, admin, sessions, migrations and an ORM out of the box | The ORM is sync-first; async views need care; the upgrade cadence is annual |
| **Starlette** | ASGI primitives, no validation | A small service or a library that wants no framework opinion | You write validation and OpenAPI yourself |
| **Litestar** | ASGI, typed handlers, DI, plugins | FastAPI's model minus the pydantic coupling | Smaller ecosystem |
| **Flask** | WSGI, minimal | An existing app, or a synchronous internal tool | No async; needs Gunicorn + threads |

The rest of this reference is ASGI-shaped. Where Django differs enough to break a rule, the
[Django specifics](#django-specifics) section says so.

## Application lifecycle

Resources that outlive a request — a connection pool, an HTTP client, a cache, a thread pool — are
created once and closed once. The lifespan hook is that place; module-level construction is not.

```python
# src/myapp/entrypoints/http.py — requires fastapi >= 0.167, httpx >= 0.28
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager

import httpx
from fastapi import FastAPI


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncIterator[None]:
    """Own the graph: build on entry, close on exit, in reverse order."""
    app.state.http = httpx.AsyncClient(timeout=httpx.Timeout(2.0, connect=1.0))
    try:
        yield
    finally:
        await app.state.http.aclose()


def create_app() -> FastAPI:
    """The app factory: tests and the server call the same function."""
    app = FastAPI(lifespan=lifespan, title="orders", version="1.0.0")
    return app
```

- **One client per process, not per request.** A new `httpx.AsyncClient` per call creates a new
  connection pool and TLS handshake; a per-request client is the standard way to add 100 ms to a 10 ms
  call.
- **Close in reverse order** of construction, and make `close` idempotent: a shutdown can be called
  twice by a supervisor.
- **The factory is the CI seam.** Tests import `create_app()` with overridden dependencies; there is no
  module-level `app` that has already opened sockets on import.
- **Config is read once** in the composition root, not inside handlers. A handler that reads
  `os.environ` is untestable and cannot be validated at startup.

## Middleware

Middleware runs around *every* request, including the ones that fail before routing. Order is the
design: the outermost layer sees the raw request and the final response.

| Order (outer → inner) | Middleware | Why there |
|---|---|---|
| 1 | Trusted proxy / forwarded headers | Everything downstream needs the real scheme, host and client IP |
| 2 | Request id + access log | Every later layer's log line and error should carry the id |
| 3 | CORS | A browser preflight must succeed before auth rejects it |
| 4 | Security headers (HSTS, nosniff, frame options) | Applied even to 4xx/5xx responses |
| 5 | Body size / rate limit | Reject cheaply, before parsing or hashing a token |
| 6 | Authentication | Establishes the principal before authorization |
| 7 | Authorization / tenant resolution | Route-level checks, per-object checks in the use case |
| 8 | Exception handling (framework-level) | Turns an `AppError` into `{code, message}` |
| 9 | Router | The handler |

- **The cheap gates go before authentication** (body cap, coarse IP/connection limit), so a
  credential-stuffing flood is rejected without a password hash or a token verification; a
  **per-principal quota needs the identity**, so it sits after authn and before the handler.
- A middleware that raises before the exception handler is installed produces a bare 500 with a
  traceback; install the error handler (or use the framework's) at the framework level.
- A middleware that buffers the body breaks streaming uploads and SSE; check `Content-Type` before
  reading.
- `BaseHTTPMiddleware` in Starlette spawns a task per request and can interact badly with context
  variables; prefer a pure ASGI middleware or a dependency for request-scoped work.

```python
# src/myapp/entrypoints/middleware.py — requires starlette >= 0.40
from uuid import uuid4

from starlette.types import ASGIApp, Message, Receive, Scope, Send

from myapp.observability.logging_setup import request_id as request_id_var

REQUEST_ID = b"x-request-id"


class RequestIdMiddleware:
    """Pure ASGI: set the id before routing, echo it on the response."""

    def __init__(self, app: ASGIApp) -> None:
        self.app = app

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        headers = dict(scope["headers"])
        request_id = headers.get(REQUEST_ID, uuid4().hex.encode()).decode()
        scope.setdefault("state", {})["request_id"] = request_id
        token = request_id_var.set(request_id)   # logging and tracing read this

        async def send_with_id(message: Message) -> None:
            if message["type"] == "http.response.start":
                message.setdefault("headers", []).append((REQUEST_ID, request_id.encode()))
            await send(message)

        try:
            await self.app(scope, receive, send_with_id)
        finally:
            request_id_var.reset(token)
```

The id belongs in a `ContextVar` as well as the scope, so logging and tracing pick it up without
threading it through every function (see [observability.md](observability.md#correlation)).

## Dependencies

FastAPI's `Depends` is a composition mechanism; use it for request-scoped resources and for policy
(auth, tenant, feature flag), not for business logic.

```python
# src/myapp/entrypoints/deps.py — requires fastapi >= 0.167
from collections.abc import AsyncIterator
from typing import Annotated

from fastapi import Depends, Request
from sqlalchemy.ext.asyncio import AsyncSession


async def get_session(request: Request) -> AsyncIterator[AsyncSession]:
    """Read-only dependency: the session closes with the request.

    For writes this is the wrong seam: the dependency's exit runs after the
    response has been sent, so `session.begin()`'s commit can no longer change
    the status. Commit in the endpoint, or use a transaction middleware.
    """
    factory = request.app.state.session_factory
    async with factory() as session:
        yield session


CurrentSession = Annotated[AsyncSession, Depends(get_session)]
```

- **`Annotated` aliases** keep handlers readable and make the dependency reusable.
- **A yield dependency's cleanup runs after the response is sent** — do not close a resource the
  response body still streams, and **do not commit a write there**: the client already has the 200, so
  a failed commit is invisible to it. Commit inside the endpoint before returning, or wrap the endpoint
  in a transaction middleware that commits before the response starts. A read-only handler may keep
  the policy in the dependency; a write belongs to the unit of work.
- **Override in tests** with `app.dependency_overrides[get_session] = fake_session`: the override is
  the seam, and it exercises the real routing and serialization.
- **Never build the graph inside `Depends`**: a dependency that constructs a client per request is
  the per-request-client bug with extra indirection.

## Error mapping

One handler per `AppError` base class maps `code` to a status, logs the cause once, and returns a fixed
body. The handler is the only place that knows both the domain and HTTP.

```python
# src/myapp/entrypoints/errors.py — requires fastapi >= 0.167
import logging

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

from myapp.domain.errors import AppError

STATUS = {
    "invalid-input": 400,
    "unauthorized": 401,
    "forbidden": 403,
    "not-found": 404,
    "conflict": 409,
    "unprocessable": 422,
    "rate-limited": 429,
    "unavailable": 503,
    "internal": 500,
}

logger = logging.getLogger(__name__)


def install_error_handlers(app: FastAPI) -> None:
    @app.exception_handler(AppError)
    async def handle_app_error(request: Request, exc: AppError) -> JSONResponse:
        status = STATUS.get(exc.code, 500)
        if status == 500:
            logger.exception("unhandled app error", extra={"code": exc.code})
        elif status >= 500:
            logger.warning("dependency unavailable", extra={"code": exc.code})
        return JSONResponse(
            status_code=status,
            content={"code": exc.code, "message": str(exc) if status < 500 else "internal error"},
        )
```

- `pydantic.ValidationError` becomes 422 with field paths — FastAPI does this, but a custom validation
  layer must too.
- **Never return `str(exc)` for a 5xx**: it leaks paths, SQL and library versions. Log the exception
  with the traceback; return a fixed body.
- **Never catch `Exception` in a route** to "return 500": the framework already does, and a route-level
  catch hides the traceback from the handler.
- Error bodies are an interface: `{code, message, details?}`, with `code` stable across releases. The
  message is for humans and may change; clients branch on the code.

## Authentication and sessions

| Client | Mechanism | Rule |
|---|---|---|
| Machine-to-machine | OAuth2 client credentials → JWT | Validate signature, `alg`, `iss`, `aud`, `exp`, `nbf`; key rotation via JWKS cache (see [security.md](security.md#tokens-and-sessions)) |
| SPA / mobile | Bearer token held by the client | Short-lived access token + refresh; never a long-lived token in `localStorage` without a rotation story |
| Browser app | Server-side session cookie | `HttpOnly`, `Secure`, `SameSite=Lax`; CSRF token for state-changing requests |

- **Authorize per object, in the query**: `WHERE tenant_id = $1 AND id = $2`. A route-level check that
  the user is logged in says nothing about *which* rows they may read.
- **A missing or invisible resource returns 404**, not 403, when the caller may not know it exists.
- **Do not write an auth framework.** Use a maintained library (`authlib`, `pyjwt`, Django's auth,
  FastAPI's security utilities) and pin it; the failure mode of hand-rolled token validation is an
  algorithm-confusion bug.
- **Sessions are a store**: cookies carry an opaque id, the session lives server-side (Redis or the
  database) with an expiry; a signed cookie carrying claims is a JWT with extra steps and no
  revocation.

## Background work

| Need | Mechanism | Reliability |
|---|---|---|
| Send an email after the response, best effort | FastAPI `BackgroundTasks` / `add_task` | Dies with the process; no retry |
| Work that must survive a restart | A queue: `arq`, `dramatiq`, `celery`, `rq` | Retries and a dead-letter path, if configured |
| A domain event that must not be lost | The outbox pattern ([data-and-storage.md](data-and-storage.md#idempotency-and-outbox)) | Exactly the database's guarantees |
| Scheduled work | Cron / Kubernetes CronJob, or the queue's scheduler | One runner, with a lock |

- **Never do slow work inline in a request.** The client times out, the load balancer retries, and the
  work runs twice.
- **A background task is not a job queue.** In-process tasks are lost on deploy, have no retry, no
  visibility and no concurrency limit. Use them for a log line, not for a charge.
- **The outbox is the default for a side effect that must happen once.** Enqueue inside the
  transaction; a relay publishes and marks; the consumer deduplicates by event id.
- **Idempotency key on the write endpoint**: `Idempotency-Key` header, a unique index, the stored
  response replayed. This is what makes a client retry safe.

## Streaming and WebSockets

- **SSE** is the simplest server-push: `StreamingResponse` with `text/event-stream`, a heartbeat
  comment every 15 s, and a client reconnect. Do not hold a database transaction open for the stream's
  lifetime.
- **Disconnect detection**: check `await request.is_disconnected()` or write failures; a stream whose
  consumer left still consumes a worker slot and a database connection.
- **Backpressure**: `StreamingResponse` from a generator is pull-based; a producer that outruns the
  client buffers in memory. Bound the buffer or drop.
- **WebSockets** need auth at handshake (cookie or a short-lived ticket), a heartbeat, and a
  per-connection state object. Broadcast through a pub/sub layer (Redis) once there is more than one
  process — an in-process registry reaches only the connections on that worker.
- **Timeouts**: a WebSocket has no request timeout; set an idle timeout and close with a code the
  client understands.

## API shape

| Concern | Default | Rule |
|---|---|---|
| Versioning | URL prefix `/v1` | A breaking change gets `/v2`; additive fields do not |
| Pagination | Cursor (`created_at, id`) | Offset drifts on insert and degrades on deep pages; cursor needs a stable sort |
| Page size | `limit` default 50, max 200 | An unbounded `limit` is a DoS vector |
| Filtering | Explicit allowlist of fields | Never pass a client-supplied column name into SQL |
| Idempotent POST | `Idempotency-Key` | Unique index + stored response |
| Deprecation | `Deprecation` + `Sunset` headers, a changelog | Remove after the announced window, not by surprise |
| Errors | `{code, message}` with a stable code | Codes are the interface; prose is not |
| OpenAPI | Generated, snapshotted in CI | A diff is a reviewable contract change |

Serialise with the response model, not the ORM row: a row exposes every column, including the ones
added next month. `response_model` (FastAPI) or an explicit DTO is the boundary.

## Timeouts and load shedding

A service without timeouts converts one slow dependency into a total outage; a service without load
shedding converts a traffic spike into an OOM.

| Layer | Setting | Value |
|---|---|---|
| Client → service | Proxy/ingress timeout | Slightly above the service's own budget |
| Service → dependency | Per-call timeout | 2 s for a database, 3 s for an HTTP peer; always smaller than the request budget |
| Database | `statement_timeout` (Postgres) | Set per session or per statement; a runaway query must die, not pin a connection |
| Handler | Total budget | Middleware that cancels at the deadline and returns 504 |
| Body | Max size | Reverse proxy **and** application; a proxy-only limit disappears when the service is called directly |

```python
# src/myapp/entrypoints/limits.py — requires-python >= 3.11
import asyncio

# One gate per process, sized from the dependency's own connection limit.
UPSTREAM_GATE = asyncio.Semaphore(32)


async def call_upstream() -> str:
    async with UPSTREAM_GATE:      # queue here, fail at the timeout above, never buffer
        return "ok"
```

- **Load shedding**: when the queue is full, return 503 with `Retry-After`, fast. Queueing unboundedly
  turns a latency problem into a memory problem.
- **Graceful degradation**: a cache or a recommendation service that fails should fall back to the
  database or to an empty list — decide per dependency, and test the degraded path.
- Retries belong at one layer only. If the proxy retries and the client library retries, one request
  becomes nine.

## Health and shutdown

| Endpoint | Answers | Checks |
|---|---|---|
| `/livez` | Is the process alive? | Nothing external; a liveness probe that pings Postgres restarts every pod during a database incident |
| `/readyz` | Can it take traffic? | Its own state plus at most one bounded dependency ping |
| `/startupz` (optional) | Has the first initialisation finished? | Migrations/warm-up; use when startup is slow and liveness would otherwise kill it |

Shutdown is a sequence, not a hook: stop accepting, finish in-flight work, close resources.

- Uvicorn drains for `--timeout-graceful-shutdown` seconds after `SIGTERM`; the orchestrator's
  `terminationGracePeriodSeconds` must exceed it.
- The lifespan's `finally` runs after the server stops accepting; close clients and pools there.
- A queue consumer stops polling, waits for the in-flight batch, then exits; a `SIGKILL` before that is
  the orchestrator's escalation, not a bug to swallow.
- Test it: send `SIGTERM` to a running instance with a slow endpoint and assert the response completes.

## Servers and workers

| Server | Protocol | Use for | Note |
|---|---|---|---|
| Granian | ASGI / WSGI / RSGI | Throughput-sensitive ASGI/WSGI | Rust core; check the version's ASGI compatibility |
| Uvicorn | ASGI | The default FastAPI/Starlette server | `--workers` needs `uvicorn[standard]`; run it behind a supervisor or use Granian |
| Gunicorn | WSGI | Django, Flask | For ASGI use `-k uvicorn.workers.UvicornWorker`; unsupported on Windows |
| Hypercorn | ASGI + WSGI | Quart and mixed protocols | One server for both |

Sizing: blocking WSGI starts at `2 × CPU + 1` workers; an ASGI app waiting on I/O usually needs one
worker per CPU, since each multiplexes many connections. `--workers` is a process count, not a
concurrency limit. Always set `--timeout` and `--timeout-graceful-shutdown`, and put the service behind
a proxy that sets the forwarded headers the app is configured to trust.

- **Proxy headers**: configure `--forwarded-allow-ips` (or Django's `USE_X_FORWARDED_HOST` policy) to
  the proxy's range only; trusting `X-Forwarded-For` from the internet lets any client choose its IP.
- **`root_path`** when mounted under a prefix: OpenAPI and redirects depend on it.
- **Python version pin**: the container's minor must equal `requires-python`; a newer patch is fine, a
  newer minor changes the bytecode and the C-API.

## Django specifics

- **Async views** work, but the ORM's async methods are a thin layer over a thread; a view that does
  ten ORM calls under `async` is not faster than a sync view under threads. Use async where the view
  awaits external I/O, and `sync_to_async(..., thread_sensitive=True)` when it must touch the ORM.
- **Django 6.0 ships a Tasks framework** (`@task`, `django.tasks`): a built-in abstraction with a
  configurable backend. It is the right default for a new Django app's deferred work — still verify
  the backend's delivery guarantees before treating a task as exactly-once.
- **`fetch_mode()`** and `only`/`defer` control what a queryset loads; the N+1 fix is
  `select_related`/`prefetch_related`, and the test is `assertNumQueries`.
- **`ATOMIC_REQUESTS`** wraps every request in a transaction but does not roll back after a response
  has started; use explicit `transaction.atomic()` around the write.
- **The admin is an interface**: customise `list_display`, add `readonly_fields`, and never expose a
  raw model with a writable `ForeignKey` to untrusted staff.

## Anti-patterns

| Anti-pattern | Why it fails | Fix |
|---|---|---|
| A new HTTP client / pool per request | New connections and TLS on every call | One client in the lifespan |
| `time.sleep` or sync I/O in an async handler | Blocks the loop for every request | A thread, or an async library |
| A route that catches `Exception` | Hides the traceback and the 500 mapping | Let the framework's handler run |
| `str(exc)` in a 5xx body | Leaks internals | Fixed body + logged cause |
| Authz only at the route | Any row in any tenant is readable | Per-object `WHERE` clause |
| Offset pagination on a large table | Slow deep pages, duplicates on insert | Cursor pagination |
| Unbounded `limit` | Memory and database DoS | A max, validated at the boundary |
| Background task for a payment | Lost on deploy, no retry | Queue or outbox |
| Liveness probe that checks the database | A database incident restarts the fleet | `/livez` checks the process only |
| Trusting `X-Forwarded-For` from anywhere | IP spoofing, rate-limit bypass | Trust only the proxy's range |
