**Load this reference when:** writing or reviewing the SQL layer — driver choice, `sqlc`/hand-written queries, transactions, pool sizing, context and statement timeouts, retryable errors, idempotency, migrations, or caching next to the database.

## Driver and query layer

| Need | Choice | Why |
|---|---|---|
| Postgres, full control, best performance | `pgx/v5` with a `pgxpool.Pool` | Native protocol, binary types, `CopyFrom`, `LISTEN/NOTIFY`, no `database/sql` indirection |
| Postgres/MySQL/SQLite behind one interface | `database/sql` + driver | Portability and a stable, boring API |
| Generated, type-checked queries | `sqlc` | SQL in `.sql`, Go structs out; the compiler catches a column change |
| Simple CRUD, team already fluent | hand-written `database/sql` with `QueryContext`/`ExecContext` | No generator, no abstraction to debug |
| Arbitrary ORM with relations and hooks | `gorm`/`ent` | Only when the query surface is genuinely CRUD; an ORM makes the generated SQL invisible, which is the wrong default for a hot path |

An ORM is a dependency you cannot see through: it owns transaction boundaries, laziness (N+1), and the SQL that hits the database. Use one only with a team rule that every query is `EXPLAIN`ed before it ships.

## The pool is a scarce resource

`database/sql` and `pgxpool` both open connections lazily and keep them. The defaults are wrong for a service behind a database with a connection limit.

```go
db.SetMaxOpenConns(10)                  // hard cap on concurrent queries
db.SetMaxIdleConns(10)                  // match MaxOpen, or connections churn
db.SetConnMaxLifetime(30 * time.Minute) // survive a failover / proxy restart
db.SetConnMaxIdleTime(5 * time.Minute)  // release idle connections
```

- **Size from the database's limit:** `replicas × MaxOpenConns` must stay below `max_connections` minus the superuser reserve. Twelve replicas × the default unlimited pool is how one deploy exhausts Postgres connections for every service.
- **Behind a pooler, keep the app pool small** (≈5–10) and let PgBouncer multiplex. In transaction-pooling mode, protocol-level prepared statements do not survive across statements: either use session pooling, enable `max_prepared_statements`, or disable the driver's statement cache — and test that choice against your driver version, because cache-disabled paths have had regressions.
- **`SetMaxIdleConns` below `MaxOpen`** makes every burst open new connections and close them later; matching them is the usual correct setting.
- **A leaked row or `Rows` without `Close`** holds a connection until the context is cancelled. `defer rows.Close()` and check `rows.Err()` after the loop.

## Context, deadlines and cancellation

Every query takes a `ctx`, and every service boundary gives it a deadline. A query without a deadline outlives the request that needed it and keeps a pool slot busy.

```go
ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
defer cancel()

rows, err := db.QueryContext(ctx, "SELECT id, name FROM items WHERE tenant_id = $1", tenantID)
```

- **Set a server-side `statement_timeout` too** — via the connection string (`options=-c statement_timeout=5000`) or a `SET` on connect. A client deadline cancels the wait, not necessarily the work; the server-side limit is what stops a runaway query from pinning a backend.
- **Cancellation is best-effort:** `database/sql` sends a cancel request; if the connection is wedged, the query keeps running on the server. The server-side timeout is the backstop.
- **Never derive a query context from `context.Background()`** inside a request path — that detaches the work from the client and hides a slow query from every timeout above it.

## Transactions

```go
tx, err := db.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelReadCommitted})
if err != nil {
	return err
}
defer func() { _ = tx.Rollback() }() // no-op after Commit; the safety net for every early return

if _, err := tx.ExecContext(ctx, `UPDATE accounts SET balance = balance - $1 WHERE id = $2`, cents, from); err != nil {
	return fmt.Errorf("debit %s: %w", from, err)
}
if _, err := tx.ExecContext(ctx, `UPDATE accounts SET balance = balance + $1 WHERE id = $2`, cents, to); err != nil {
	return fmt.Errorf("credit %s: %w", to, err)
}
return tx.Commit()
```

- **Keep a transaction short.** No HTTP calls, no queue publishes, no sleeps inside it; a transaction holding row locks while waiting on a webhook is an outage waiting for load.
- **Never `defer tx.Commit()`** — a failed commit becomes a swallowed error. Defer a rollback and `return tx.Commit()` explicitly; the deferred rollback after a successful commit returns `sql.ErrTxDone`, so discard that one error **explicitly** (`_ = tx.Rollback()`) rather than leaving a bare `defer tx.Rollback()` for `errcheck` to flag.
- **Retry only what the database calls retryable.** Under `SERIALIZABLE`/`REPEATABLE READ`, a conflict is SQLSTATE `40001`; wrap the whole transaction in a bounded retry with jittered backoff, and make the work idempotent so a client retry cannot double-apply.
- **`pgx` gives the same shape** with `pgx.BeginFunc(ctx, pool, func(tx pgx.Tx) error { … })`, which rolls back on a returned error and commits on nil.

## Writes that survive retries

Every write path that can be retried needs an idempotency key: a client-supplied UUID stored in a unique column, or a natural key that the schema enforces.

```sql
CREATE TABLE payments (
	id              uuid PRIMARY KEY,
	idempotency_key text NOT NULL UNIQUE,
	amount_cents    bigint NOT NULL
);
```

`INSERT … ON CONFLICT (idempotency_key) DO NOTHING RETURNING id` returns the existing row on replay. A retry that creates a second payment is a data bug, and no amount of test coverage on the happy path catches it.

## Outbox, not dual writes

Writing the database and publishing to a queue in the same handler is two systems and no atomicity: one succeeds, the other fails, and the message is lost or duplicated.

1. In one transaction, write the domain row **and** an `outbox` row (`id`, `topic`, `payload`, `created_at`, `published_at NULL`).
2. A relay goroutine (or Debezium/CDC) reads unpublished rows, publishes, and marks them published.
3. Consumers are idempotent by event id.

`LISTEN/NOTIFY` is a fast wake-up for the relay, not a queue: notifications are dropped when nobody listens and are not durable.

## Queries that scale

- **No N+1.** A loop that queries per item is a round trip per row; batch with `WHERE id = ANY($1)` or a join. `pgx.CopyFrom` for bulk inserts.
- **Keyset pagination, not `OFFSET`.** `WHERE (created_at, id) < ($1, $2) ORDER BY created_at DESC, id DESC LIMIT $3` uses the index; `OFFSET 100000` scans and discards.
- **`sqlc` catches column drift** at build time; hand-written scans break silently when a column is added in the middle of a `SELECT *`. Never `SELECT *` in application code.
- **`EXPLAIN (ANALYZE, BUFFERS)`** on every new query against production-shaped data; an index added later does not fix a query planned before it existed.

## Null and type mapping

- `sql.Null[T]` (Go 1.22+) or a pointer at the boundary; a zero value that means "missing" is a bug waiting for the first legitimate zero.
- Timestamps: `timestamptz` in the database, `time.Time` in Go, UTC at the boundary. A `timestamp` without a zone is a latent timezone bug.
- JSON columns are for opaque payloads, not for fields you filter on; a JSON field you query belongs in a column with an index.

## Caching next to the database

- **Cache-aside with a TTL** is the default: read the cache, miss, read the database, populate. Invalidate on write by deleting the key, not by writing the new value.
- **Stampede control:** a hot key expiring under load sends every request to the database. Wrap the loader in `singleflight.Group` and add TTL jitter.
- **Never cache an authorization decision** as the only source of truth; permissions change, and a stale "allowed" is a breach. Cache identity and roles with a short TTL, and re-check object ownership in the query.
- **Do not cache errors** without an explicit negative TTL; one transient failure otherwise sticks for the full TTL.

## Migrations

- **Forward-only, numbered, committed.** Never edit a migration that has run anywhere; write the next one.
- **Expand and contract:** add a nullable column/index → ship code that writes both shapes → backfill in batches → switch reads → drop the old shape in a later release. A single release that renames a column cannot be rolled back.
- **Tooling:** `goose`, `golang-migrate`, or `atlas`; run them as a job with an advisory lock so two deploys cannot migrate concurrently.
- **Test the migration against production-shaped data**, not an empty schema: assert query plans, lock duration, and row counts. A backfill that locks a table for ten minutes is a production incident, not a deployment step.
- **No DDL inside a request path.** Migrations run before the new binary takes traffic.

## Testing the data layer

- **A `sqlmock`-style unit test proves the SQL string you wrote, not that it runs.** Use it only to assert error mapping or a rare branch; the real contract belongs in a build-tagged integration test against `testcontainers-go` (see [testing.md](testing.md#integration-tests-behind-build-tags)).
- **One schema per test**, not one shared database; parallel tests otherwise collide on rows.
- **Assert the transaction boundary**, not just the result: a rollback test that checks the row is absent proves more than a happy-path insert.

## Sources

| Tag | Source |
|---|---|
| `[DOC]` | Standard library docs (`database/sql`) — https://pkg.go.dev/database/sql |
| `[PGX]` | pgx documentation — https://pkg.go.dev/github.com/jackc/pgx/v5 |
| `[MOD]` | Go Modules Reference — https://go.dev/ref/mod |
| `[PGC]` | PostgreSQL docs: transactions, isolation, `statement_timeout` — https://www.postgresql.org/docs/current/ |
