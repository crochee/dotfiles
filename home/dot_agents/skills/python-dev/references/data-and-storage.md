# Python Data and Storage Reference

**Load this reference when:** modelling with SQLAlchemy 2.1, defining a unit of work, writing or
reviewing an Alembic migration, sizing a connection pool, choosing an isolation level, adding retries,
idempotency, an outbox or a cache. A data layer fails in production, not in review.

## Contents

- [SQLAlchemy 2.1 typed style](#sqlalchemy-21-typed-style) · [Unit of work](#unit-of-work) · [Transactions and isolation](#transactions-and-isolation)
- [Alembic and zero-downtime](#alembic-and-zero-downtime) · [Pooling](#pooling) · [Queries that scale](#queries-that-scale)
- [Resilience](#resilience) · [Idempotency and outbox](#idempotency-and-outbox) · [Caching](#caching)
- [Redis and locks](#redis-and-locks) · [Test isolation](#test-isolation)

## SQLAlchemy 2.1 typed style

SQLAlchemy 2.x is typed end to end: a `DeclarativeBase` subclass, `Mapped[T]` annotations and
`mapped_column()`. The annotation is the type; the column carries the DDL. `Mapped[str]` is
non-nullable, `Mapped[str | None]` is nullable — no `nullable=True` needed, and a type checker catches
a `None` that a query can return.

```python
# src/myapp/adapters/db/models.py — requires sqlalchemy >= 2.1
from datetime import datetime

from sqlalchemy import DateTime, ForeignKey, String, func
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column


class Base(DeclarativeBase):
    pass


class UserRow(Base):
    __tablename__ = "users"

    id: Mapped[int] = mapped_column(primary_key=True)
    email: Mapped[str] = mapped_column(String(320), unique=True, index=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())


class OrderRow(Base):
    __tablename__ = "orders"

    id: Mapped[int] = mapped_column(primary_key=True)
    user_id: Mapped[int] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
```

- `DateTime(timezone=True)` stores an aware timestamp; the column then round-trips UTC instead of
  silently becoming naive.
- `server_default=func.now()` keeps the clock server-side, so replicas and application hosts cannot
  disagree about "now".
- Never annotate a column with a domain dataclass: rows are the adapter's type. Convert in the
  repository (see [architecture-and-errors.md](architecture-and-errors.md#boundary-mapping)).
- Give every constraint an explicit name (`naming_convention` in `MetaData`) before the first
  migration: autogenerate cannot name an unnamed constraint, and a later `DROP` needs the name.

```python
# src/myapp/adapters/db/models.py — the naming convention, set once
from sqlalchemy import MetaData
from sqlalchemy.orm import DeclarativeBase

NAMING = {
    "ix": "ix_%(column_0_label)s",
    "uq": "uq_%(table_name)s_%(column_0_name)s",
    "ck": "ck_%(table_name)s_%(constraint_name)s",
    "fk": "fk_%(table_name)s_%(column_0_name)s_%(referred_table_name)s",
    "pk": "pk_%(table_name)s",
}


class Base(DeclarativeBase):
    metadata = MetaData(naming_convention=NAMING)
```

## Unit of work

One session per request or per job, never one module-level session: an `AsyncSession` is not
thread-safe and its identity map grows for as long as it lives. A session is also not a connection —
it checks one out lazily and returns it on commit or close.

```python
# src/myapp/adapters/db/session.py — requires sqlalchemy >= 2.1
from collections.abc import AsyncIterator

from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker, create_async_engine


def make_session_factory(dsn: str) -> async_sessionmaker[AsyncSession]:
    engine = create_async_engine(dsn, pool_pre_ping=True)
    # expire_on_commit=False: attribute access after commit must not emit IO;
    # in async code an expired attribute raises MissingGreenlet instead.
    return async_sessionmaker(engine, expire_on_commit=False)


async def unit_of_work(factory: async_sessionmaker[AsyncSession]) -> AsyncIterator[AsyncSession]:
    """Commit on success, roll back on any exception, always close."""
    async with factory() as session, session.begin():
        yield session
```

`async with session.begin():` commits when the block exits normally and rolls back when it raises, so
the use case never calls `commit()` — a use case that commits mid-way cannot be composed. The tradeoff
of `expire_on_commit=False` is staleness: an object read before the commit still holds pre-commit
values, so re-read what you return.

In a web framework, bind this to a **transaction middleware**, not a yield dependency: FastAPI's
dependency teardown runs after the response is sent, so a commit there cannot change the status. The
middleware wraps the endpoint, commits before the response starts, and maps a commit failure to a 5xx
(see [services.md](services.md#dependencies)).

Two rules that prevent most async ORM bugs:

- **Never share a session across tasks.** `asyncio.gather` with one `AsyncSession` interleaves
  statements on one connection and raises or corrupts state. One session per task.
- **Never lazy-load by attribute access.** A relationship touched after the session closed raises
  `MissingGreenlet`. Load eagerly at the query (`selectinload`, `joinedload`) — and be explicit about
  which.

## Transactions and isolation

| Isolation | Anomaly it prevents | Use |
|---|---|---|
| `READ COMMITTED` (Postgres default) | Dirty reads | The default for ordinary OLTP |
| `REPEATABLE READ` | Non-repeatable reads, lost updates | Money, inventory, any read-modify-write |
| `SERIALIZABLE` | Write skew, phantoms | A short critical invariant; expect retries |

Postgres implements `REPEATABLE READ` as snapshot isolation: lost updates raise
`serialization_failure` rather than silently overwriting. That error is **retryable** — the whole
transaction, not the statement.

```python
# src/myapp/adapters/db/retry.py — requires sqlalchemy >= 2.1
import asyncio
from collections.abc import Awaitable, Callable
from typing import TypeVar

from sqlalchemy.exc import DBAPIError

T = TypeVar("T")

SERIALIZATION_FAILURE = "40001"
DEADLOCK = "40P01"


async def retry_serializable(operation: Callable[[], Awaitable[T]], attempts: int = 3) -> T:
    """Retry the whole transaction on a serialization failure or deadlock."""
    for attempt in range(attempts):
        try:
            return await operation()
        except DBAPIError as exc:
            retryable = exc.orig is not None and getattr(exc.orig, "sqlstate", None) in {
                SERIALIZATION_FAILURE,
                DEADLOCK,
            }
            if not retryable or attempt == attempts - 1:
                raise
            await asyncio.sleep(0.01 * 2**attempt)
    raise AssertionError("unreachable")
```

- Retry the **transaction**, not the failing statement: the snapshot is what failed.
- Keep the transaction short. A transaction that awaits an HTTP call holds locks and a connection for
  the duration of somebody else's outage — call the remote service before opening it, or after
  committing, and make the operation idempotent.
- `SELECT ... FOR UPDATE` (or `with_for_update()`) is the explicit lock; it is not free. Use it only
  where the read and the write must be atomic, and lock rows in a deterministic order to avoid
  deadlocks.
- Never use `autocommit`: SQLAlchemy 2.x removed it. An explicit `session.begin()` is the boundary.

## Alembic and zero-downtime

```bash
alembic init -t async migrations      # async template; a sync template against an async engine hangs
alembic revision --autogenerate -m "add orders"
alembic upgrade head
```

- **Autogenerate is a draft.** It misses server defaults, type changes (`compare_type=True`), enum and
  constraint renames, and data migrations. Read every generated file before committing it.
- **Migrations reference `sa.table` / `sa.column`, never the ORM model.** A migration that imports
  `UserRow` breaks the day a column is renamed in the model; the migration must describe the schema at
  its own point in time.

```python
# migrations/versions/0002_backfill_emails.py
import sqlalchemy as sa
from alembic import op

revision = "0002"
down_revision = "0001"


def upgrade() -> None:
    users = sa.table("users", sa.column("id", sa.Integer), sa.column("email", sa.String))
    op.execute(users.update().where(users.c.email.is_(None)).values(email="unknown@example.invalid"))


def downgrade() -> None:
    pass  # data backfills are not reversible; document that instead of pretending
```

**Expand, migrate, contract.** A deploy runs old and new application versions at once, so every
migration must be compatible with both:

1. **Expand** — add the nullable column, the new table, the dual-write code. Deploy.
2. **Backfill** — a batched migration (`WHERE id > :last LIMIT 1000`), not one `UPDATE` over the
   table: a long transaction blocks vacuum and every writer behind it.
3. **Switch reads** to the new column, deploy, and verify.
4. **Contract** — drop the old column in a later release, after the old version is gone.

A migration that is not backward-compatible (dropping a column the running version still writes, adding
a `NOT NULL` without a default) fails the rollout, not the migration job.

- Migrations run as their own deployment step, before the new application version starts.
- `render_as_batch=True` is required for SQLite: it cannot `ALTER COLUMN`, so Alembic rebuilds the
  table.
- Add an index concurrently in Postgres: `op.create_index(..., postgresql_concurrently=True)` outside
  a transaction block (`op.get_context().autocommit_block()`), or the table is locked for the build.

## Pooling

| Setting | Meaning | Default | Set it when |
|---|---|---|---|
| `pool_size` | Persistent connections per process | 5 | The sum across processes must stay under the database's `max_connections` |
| `max_overflow` | Burst connections above `pool_size` | 10 | Bursts are real; remember they count against the server too |
| `pool_pre_ping` | Test a connection before handing it out | `False` | Always, for anything behind a load balancer or a proxy |
| `pool_recycle` | Recycle a connection after N seconds | -1 | Any idle timeout exists (MySQL `wait_timeout`, a proxy's TTL) |
| `pool_timeout` | Seconds to wait for a free connection | 30 | Fail fast when the pool is saturated instead of queueing |

Budget it: `processes × (pool_size + max_overflow)` must fit the server's connection limit. With four
ASGI workers and the defaults that is already 60 connections. Under Kubernetes, multiply by replicas —
and set the server's limit from that product, not from a guess.

**PgBouncer in transaction mode** breaks server-side prepared statements: a session's statements land
on different backends. Disable the statement cache (`statement_cache_size=0` for `asyncpg`,
`prepare_threshold=None` for `psycopg`) and avoid session-scoped features — advisory locks,
`LISTEN`/`NOTIFY`, temp tables, `SET` without `LOCAL`.

SQLite is a test and embedded database, not a production multi-writer one: one writer at a time, no
`ON CONFLICT` coverage of the Postgres dialect, no `jsonb`, no window function parity. Use it for unit
tests only where the query is simple; otherwise a real Postgres (testcontainers) is the honest test.

## Queries that scale

| Symptom | Cause | Fix |
|---|---|---|
| One query per row in a list | Lazy relationship access | `selectinload`/`joinedload` at the query; assert the count with an event listener in tests |
| `SELECT *` over a wide table | ORM loads every column | `load_only(...)` for list endpoints |
| Slow `COUNT(*)` on a large table | Full scan | An approximate counter, or an index-only path |
| Growing memory in a batch job | `session.execute(select(...))` materialises rows | `yield_per(...)` / server-side cursor, and `expunge_all()` between batches |
| Deadlocks between two updates | Inconsistent lock order | One canonical order (by id), or a single statement |
| Read replica returning stale data | Replication lag | Read-your-writes from the primary after a write; pin the session for the request |

```python
# src/myapp/adapters/db/orders.py — requires sqlalchemy >= 2.1
from collections import defaultdict
from collections.abc import Sequence

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from myapp.adapters.db.models import OrderRow


async def orders_by_user(session: AsyncSession, user_ids: Sequence[int]) -> dict[int, list[OrderRow]]:
    """One query for the users, one for the orders: no N+1."""
    statement = (
        select(OrderRow)
        .where(OrderRow.user_id.in_(user_ids))
        .order_by(OrderRow.id)
    )
    grouped: dict[int, list[OrderRow]] = defaultdict(list)
    for row in await session.scalars(statement):
        grouped[row.user_id].append(row)
    return grouped
```

When the relationship is declared (`relationship("OrderRow", back_populates="user")`), `selectinload`
issues a second query with `IN (...)` and `joinedload` joins — which can duplicate the parent rows. For
a collection, `selectinload` is usually the one that keeps the row count honest.

## Resilience

Every call that leaves the process needs a timeout, a bounded retry policy, and a decision about
idempotency. Without all three, one slow dependency becomes an outage of everything that calls it.

```python
import asyncio
import random


class PermanentError(Exception):
    """Retrying cannot help: the server rejected the request itself."""


async def call_once(attempt: int) -> str:
    if attempt < 2:
        raise TimeoutError("upstream slow")
    return "ok"


async def with_retry(attempts: int = 4, base: float = 0.1) -> str:
    """Exponential backoff with full jitter; never retry a 4xx."""
    for attempt in range(attempts):
        try:
            return await asyncio.wait_for(call_once(attempt), timeout=2.0)
        except PermanentError:
            raise
        except (TimeoutError, OSError):
            if attempt == attempts - 1:
                raise
            await asyncio.sleep(random.uniform(0, base * 2**attempt))
    raise AssertionError("unreachable")
```

- **Retry only idempotent operations.** A `POST` that creates a row is not idempotent unless it carries
  an idempotency key the server de-duplicates. Retrying a payment without one is a double charge.
- **Never retry 4xx.** A 400 or 422 reproduces on every attempt; 429 is the exception — honour
  `Retry-After`.
- **Always jitter**, or every client in a fleet retries at the same instant (thundering herd).
- **Cap total attempts and total time**, including the time spent sleeping.
- **Circuit breakers are not a default.** Add one only after observing that fast failure is needed;
  they hide the timeout bug that caused the outage. Timeouts and bounded concurrency usually suffice.
- Log the attempt number, the backoff and the final cause once per operation — not once per attempt.

## Idempotency and outbox

A write that spans the database and a side effect (a charge, a publish, an email) has two failure
points. The outbox pattern makes the database the source of truth and the side effect a consumer of it:

```python
# src/myapp/adapters/db/outbox.py — requires sqlalchemy >= 2.1
import uuid
from datetime import UTC, datetime

from sqlalchemy import JSON, DateTime, String, func
from sqlalchemy.orm import Mapped, mapped_column

from myapp.adapters.db.models import Base


class OutboxRow(Base):
    """Written in the same transaction as the business row; published exactly once."""

    __tablename__ = "outbox"

    id: Mapped[uuid.UUID] = mapped_column(primary_key=True, default=uuid.uuid4)
    topic: Mapped[str] = mapped_column(String(120), index=True)
    payload: Mapped[dict[str, object]] = mapped_column(JSON)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())
    published_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), index=True)
```

- **Idempotency key**: the client sends `Idempotency-Key`; the server stores it with the response and
  returns the stored response on a replay. The unique index on the key is what makes the retry safe.
- **Outbox**: the business change and the outbox row commit together; a relay publishes unsent rows and
  marks them. At-least-once delivery plus a deduplicating consumer is the contract.
- **Never** publish inside the transaction by awaiting the broker: the broker is outside the database
  and the transaction can still roll back after the publish.

## Caching

| Cache | Survives | Invalidated by | Use when |
|---|---|---|---|
| `functools.lru_cache` | Process lifetime | Nothing — no TTL, no size by time | Pure functions of hashable arguments, small argument domain |
| `cachetools.TTLCache` | Process lifetime | TTL | Bounded, time-based staleness is acceptable |
| Redis / Memcached | Process restart | Delete on write, or TTL | Shared across replicas |

- `lru_cache` keys keep their arguments alive for as long as the entry lives and never expire: a cache
  keyed on request objects is a memory leak with a hit rate.
- Cache-aside order is write the database, then delete the key. Deleting first lets a reader refill the
  stale value and leave it there for a full TTL.
- Include the schema version in the key (`v2:user:42`), so a deploy invalidates what it should.
- A cache failure must degrade to the source, not to an error: wrap the cache access, log, continue.
- **Stampede**: a hot key expiring sends every replica to the database at once. Add jitter to the TTL,
  or a per-key lock (`SET key value NX PX 5000`) and let the loser serve stale data.

## Redis and locks

- Use a client with async support and a pool (`redis.asyncio`), one client per process, built in the
  lifespan — not per call.
- **Redlock is not a strong lock.** For a correctness-critical mutual exclusion use the database (a
  row lock, a unique constraint) or a system with a lease/ fencing token. Redis locks are fine for
  best-effort work: cache refresh, rate limiting, debouncing.
- A lock needs a TTL and a unique token; release with a Lua compare-and-delete, never a bare `DEL` —
  otherwise a slow holder deletes the next holder's lock.
- Pipelining (`async with client.pipeline() as pipe`) is the batch primitive: 100 `SET`s in one round
  trip, not 100 awaits.

## Test isolation

The in-memory SQLite fixture needs `StaticPool` plus `create_all`, and a schema built by Alembic in
production but by `create_all` in tests drifts silently — both points are covered in
[testing.md](testing.md#database-fixture). Use a real Postgres (testcontainers) when the query under
test relies on anything SQLite does not implement: `ON CONFLICT`, `RETURNING`, window functions,
`jsonb`, transactional DDL.
