# Go Services and Data Storage

**Load this reference when:** building or reviewing an HTTP/gRPC/Connect service or queue consumer (timeouts, shutdown, routing, middleware, body/header limits, client resilience, health, TLS) or its SQL layer (pgx/sqlc, pool sizing, contexts, transactions, retries, idempotency, outbox, migrations, caching).

## The four timeouts

A server without timeouts is a denial-of-service target: a slow client holds a connection forever, and a handful of connections exhaust the process. Every `http.Server` sets all four. `[SEC]` `[CRC]` `[UBER]`

```go
srv := &http.Server{
	Addr:              ":8080",
	Handler:           mux,
	ReadHeaderTimeout: 5 * time.Second,
	ReadTimeout:       30 * time.Second,
	WriteTimeout:      30 * time.Second,
	IdleTimeout:       120 * time.Second,
}
```

| Field | Covers | Consequence of leaving it zero |
|---|---|---|
| `ReadHeaderTimeout` | request line and headers | a client sending headers one byte at a time holds the connection (Slowloris) |
| `ReadTimeout` | headers plus the whole body | a trickled body never ends |
| `WriteTimeout` | the whole handler, headers included | a slow handler writes forever |
| `IdleTimeout` | a kept-alive connection between requests | if zero, `ReadTimeout` is used; only zero with `ReadTimeout=0` lets idle connections accumulate to the fd limit |

`ReadTimeout` is absolute from connection accept (headers plus body); `WriteTimeout` starts after request headers are read and covers handler execution plus response write. Neither is an idle timeout. A handler that legitimately needs longer moves the deadline onto its own context; a stream (SSE, websocket) cannot rely on `WriteTimeout` at all and owns its own deadline management. `http.ListenAndServe` leaves every timeout at zero — a public service must construct the `Server` explicitly. `[SEC]`

## Graceful shutdown

```go
ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
defer stop()

errCh := make(chan error, 1)
go func() { errCh <- srv.ListenAndServe() }()

select {
case <-ctx.Done():
case err := <-errCh:
	if err != nil && !errors.Is(err, http.ErrServerClosed) {
		return fmt.Errorf("listen: %w", err) // let run() unwind and clean up
	}
}

shutdownCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
defer cancel()
if err := srv.Shutdown(shutdownCtx); err != nil {
	_ = srv.Close() // the grace period expired: drop what is left
}
```

- `Shutdown` stops accepting, waits for active requests, and returns `context.DeadlineExceeded` when the deadline passes — it does not force close. `Close` does, at the cost of aborting them.
- **The drain deadline must be shorter than the pod's `terminationGracePeriodSeconds`**, minus the time the platform needs to stop routing. A drain bound longer than the grace period is a `SIGKILL`.
- A hijacked connection (websocket) is no longer the server's to close: `Shutdown` neither waits for nor closes it. The upgrade path owns that lifetime.
- Order the rest of shutdown: stop the queue consumer, drain HTTP, flush telemetry, close the pool — last. A pool closed while a handler is still finishing turns a clean shutdown into 500s.

## The request context

`r.Context()` is cancelled when the client disconnects or the handler returns. Pass it down; never store it. `[CRC]` `[DOC]`

- **`BaseContext`** is the root of every request — the place for a process-wide logger; **`ConnContext`** attaches per-connection values. Neither replaces `r.Context()` for cancellation.
- **A client disconnect is not an error to log at `Error`**: `errors.Is(err, context.Canceled)` after `r.Context()` is done is normal traffic.
- **Detached work needs `context.WithoutCancel`** (1.21) *and* its own deadline, or it runs forever after the client leaves.

## Routing and middleware

`http.ServeMux` has method and wildcard patterns since 1.22; no third-party router until a measured need. `[DOC]`

```go
mux := http.NewServeMux()
mux.HandleFunc("GET /items/{id}", getItem)
mux.HandleFunc("POST /items", createItem)
mux.HandleFunc("GET /items/{id}/parts/{part}", getPart)
mux.HandleFunc("GET /{$}", root) // exact "/" only; "/" is a prefix match for everything
```

- `r.PathValue("id")` reads a segment; `{rest...}` captures the remainder; `{$}` anchors the end.
- Middleware is `func(http.Handler) http.Handler`. A wrapper around `http.ResponseWriter` **must implement `Unwrap() http.ResponseWriter`**, or `http.ResponseController` can no longer `Flush`/`Hijack` for every handler behind it. `[DOC]`
- **Order matters:** recovery → request id → logging → body limit → coarse rate limit → auth → per-principal quota → authz → handler. Recovery is outermost so a panic in auth is still counted; the body cap and the coarse limiter run before auth, so a flood never pays for token verification. A per-principal quota needs the identity, so it sits after auth.
- A middleware that writes a response must not call `next` afterwards; `http.Error` after a partial write is a superfluous-WriteHeader bug.
- **HTTP/2 priority (1.27):** the server honors RFC 9218 client priority signals; set `Server.DisableClientPriority = true` if strict round-robin serving is preferred (custom write schedulers take precedence either way).

## Body limits and load shedding

- **`http.MaxBytesReader(w, r.Body, limit)`** on every path that reads a body; it tells the server to close the connection instead of reading the rest and returns `*http.MaxBytesError` on overrun. The handler must check `r.ContentLength > limit` (when non-negative) and map `*http.MaxBytesError` to `413` — wrapping the reader does not write the response itself.
- **Bound headers too:** `Server.MaxHeaderBytes` (default 1 MiB) and Go 1.27 `Server.MaxHeaderValueCount` (default 500).
- **Concurrency limit:** a buffered channel or `golang.org/x/sync/semaphore` around the handler; when full, answer `503` with `Retry-After` instead of queueing until the latency SLO collapses. Load shedding is a feature.
- **Queue depth is a limit too:** an unbounded worker queue converts a spike into an OOM. Bound it and shed at the enqueue site.

## gRPC and Connect

- **Connect for a new service:** it speaks gRPC, gRPC-Web and plain JSON over the same handler, runs on `net/http`, and needs no separate server stack. Connect v2 (`connectrpc.com/connect/v2`, Go 1.26+ floor) is transport-agnostic: mount with `connecthttp.Mount(mux, server)`, pass interceptors to `connect.NewServer(...)`/`connect.NewClient(...)`; v1 (`connectrpc.com/connect`) remains for Go 1.24/1.25 floors. Use `grpc-go` when you need advanced LB policies or xDS.
- **Set message-size limits explicitly:** receive/read limits default to 4 MiB, but **send limits are unlimited** (grpc-go `math.MaxInt32`, Connect `0`). Use gRPC `grpc.MaxRecvMsgSize`/`grpc.MaxSendMsgSize`, or Connect v2 `connecthttp.WithReadMaxBytes`/`connecthttp.WithSendMaxBytes` (v1: `connect.WithReadMaxBytes`/`WithSendMaxBytes`). A size limit is not a memory guarantee for compressed/aggregate streams.
- **Deadlines are mandatory:** a client that sets none gets none. On the server, derive from the incoming deadline and *shorten* it for downstream calls; never extend it.
- **Interceptor order mirrors HTTP middleware** (`grpc.ChainUnaryInterceptor`, or Connect v2 interceptors passed to `connect.NewServer`/`connect.NewClient`; v1 `connect.WithInterceptors`): recovery (turn a panic into `codes.Internal`), then metrics/logging, then coarse rate limit, then auth, then the per-principal quota.
- **Status codes are the contract:** `NotFound`, `InvalidArgument`, `PermissionDenied`, `Unauthenticated`, `ResourceExhausted`, `Unavailable`. Returning `Unknown` for everything makes the client's retry policy impossible to write.
- **Keepalive and connection reuse:** set server `KeepaliveParams` and client `keepalive` so an idle load balancer does not silently drop a connection mid-call.

## Queue consumers

- **At-least-once delivery is the only assumption.** Every handler is idempotent by message id (see [services.md](services.md#writes-that-survive-retries)).
- **Acknowledge after the side effect commits**, not before; an ack before the write loses the message on a crash.
- **Bound the in-flight count** (`MaxNumMessages`/prefetch) to what the downstream can absorb; a large prefetch is a memory leak with extra steps.
- **Poison messages:** count attempts, then move to a dead-letter queue with the original payload and the last error. An infinite retry loop blocks the partition behind it.
- **Stop on `SIGTERM`:** stop fetching, drain in-flight, return unacked messages. A consumer that exits with in-flight work forces a redelivery storm.
- **Visibility timeout:** it must exceed normal processing time or the message is redelivered while the first attempt is still running. For long handlers, extend visibility with heartbeats (SQS `ChangeMessageVisibility` — max 12 hours; Kafka `max.poll.interval.ms`/poll heartbeats) rather than sizing for the worst-case outlier.

## Outbound clients and resilience

- **One client per downstream, created once**, with `Timeout` set. A client per request never reuses a connection and re-handshakes TLS every time.
- **Tune the transport**: `MaxIdleConnsPerHost` (default 2 is too low), `IdleConnTimeout` below the upstream's keep-alive, `ForceAttemptHTTP2` where it helps.
- **Retry only idempotent operations**, only on transport failures and `429`/`502`/`503`/`504`, with a budget, jittered exponential backoff, and the caller's deadline as the ceiling. A retry that ignores the deadline turns one slow call into a timeout cascade.
- **Circuit breaker** per downstream to stop hammering a failing dependency; open on error rate, half-open with a single probe.
- **Cap the response:** read at most `n+1` bytes (`io.LimitReader(body, n+1)`) and reject if more than `n` arrived — `LimitReader(body, n)` returns `EOF` at exactly `n` and cannot distinguish truncation. Always `Close` the body. Go 1.27 drains at most 256 KiB / 50 ms of unread HTTP/1 body on `Close` in the background to reuse the connection; that is not a substitute for closing, and it races with an immediate next request (draining yourself to EOF returns the connection synchronously). If you set `MaxIdleConns: 0`, build a client per request, or know a stream is endless, cancel the request context or set `DisableKeepAlives: true` instead.
- **Propagate the deadline** downstream: `context.WithTimeout(ctx, remaining/2)` when a call fans out, so the parent still has budget to handle the failure.

## Health endpoints

- **`/livez`** — the process is alive and the event loop is running. No dependency checks: a liveness probe that pings Postgres restarts every pod during a database incident.
- **`/readyz`** — the process can take traffic: config loaded, listener bound, and (at most) one bounded ping to a hard dependency. Return `503` with a body naming the failing check.
- Both endpoints are cheap, unauthenticated, and excluded from metrics/logging noise; a probe every second per pod must not become the top log source.

## The listener address

`net.JoinHostPort(host, strconv.Itoa(port))` — never `fmt.Sprintf("%s:%d", …)`, which produces `::1:8080` for an IPv6 literal. Since 1.25, `go vet`'s `hostport` analyzer reports it. `[CRC]`

## TLS

TLS is the server's job, not the handler's: `srv.TLSConfig` carries the minimum version and cipher policy, `ListenAndServeTLS` loads the certificate. Policy, rotation, and the trust boundary are in [security.md](security.md#tls-and-the-web-surface); the backend hop behind a TLS-terminating proxy still needs the four timeouts and the shutdown path.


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

`database/sql` and `pgxpool` both open connections lazily and keep them. Their defaults differ: `database/sql` has unlimited `MaxOpenConns=0` and `MaxIdleConns=2`; `pgxpool` defaults `MaxConns` to `max(4, runtime.NumCPU())`. Neither knows your server's `max_connections`.

```go
db.SetMaxOpenConns(10)                  // hard cap on concurrent queries
db.SetMaxIdleConns(10)                  // match MaxOpen, or connections churn
db.SetConnMaxLifetime(30 * time.Minute) // survive a failover / proxy restart
db.SetConnMaxIdleTime(5 * time.Minute)  // release idle connections

cfg, _ := pgxpool.ParseConfig(dsn)
cfg.MaxConns = 10
cfg.MinConns = 2
cfg.MaxConnLifetime = 30 * time.Minute
cfg.MaxConnIdleTime = 5 * time.Minute
pool, err := pgxpool.NewWithConfig(ctx, cfg)
```

- **Size from the database's limit:** `replicas × connections-per-pod` must stay below `max_connections` minus the superuser reserve. Twelve replicas × an unlimited (or `NumCPU`-sized) pool is how one deploy exhausts Postgres connections for every service.
- **Behind a pooler, keep the app pool small** (≈5–10) and let PgBouncer multiplex. In transaction-pooling mode, protocol-level prepared statements do not survive across statements: use session pooling, PgBouncer ≥1.21 with `max_prepared_statements`, or set pgx v5 `DefaultQueryExecMode` to `pgx.QueryExecModeExec` (or `QueryExecModeCacheDescribe`/`SimpleProtocol`); never use `QueryExecModeDescribeExec` with transaction pooling because describe and execute can land on different server connections. Test against your driver/pooler versions.
- **`SetMaxIdleConns` below `MaxOpen`** makes every burst open new connections and close them later; matching them is the usual correct setting.
- **A leaked row or `Rows` without `Close`** holds a connection until the context is cancelled. `defer rows.Close()` and check `rows.Err()` after the loop.

## Context, deadlines and cancellation

Every query takes a `ctx`, and every service boundary gives it a deadline. A query without a deadline outlives the request that needed it and keeps a pool slot busy.

```go
ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
defer cancel()

rows, err := db.QueryContext(ctx, "SELECT id, name FROM items WHERE tenant_id = $1", tenantID)
```

- **Set a server-side `statement_timeout` too** — via the connection string (`options=-c statement_timeout=5000`), pgx `cfg.ConnConfig.RuntimeParams["statement_timeout"] = "5000"` (or DSN runtime param), or a `SET` on connect (session state can leak through a pooler). A client deadline cancels the wait, not necessarily the work; the server-side limit stops a runaway query pinning a backend.
- **Cancellation is best-effort:** `database/sql` sends a cancel request; if the connection is wedged, the query keeps running on the server. The server-side timeout is the backstop.
- **Never derive a query context from `context.Background()`** inside a request path — that detaches the work from the client and hides a slow query from every timeout above it.

## Transactions

```go
tx, err := db.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelReadCommitted})
if err != nil {
	return err
}
defer func() { _ = tx.Rollback() }() // no-op after Commit; the safety net for every early return

res, err := tx.ExecContext(ctx, `UPDATE accounts SET balance = balance - $1 WHERE id = $2 AND balance >= $1`, cents, from)
if err != nil {
	return fmt.Errorf("debit %s: %w", from, err)
}
if n, err := res.RowsAffected(); err != nil {
	return fmt.Errorf("debit %s rows affected: %w", from, err)
} else if n != 1 {
	return fmt.Errorf("debit %s: insufficient funds or missing account", from)
}
if _, err := tx.ExecContext(ctx, `UPDATE accounts SET balance = balance + $1 WHERE id = $2`, cents, to); err != nil {
	return fmt.Errorf("credit %s: %w", to, err)
}
return tx.Commit()
```

- **Keep a transaction short.** No HTTP calls, no queue publishes, no sleeps inside it; a transaction holding row locks while waiting on a webhook is an outage waiting for load.
- **Never `defer tx.Commit()`** — a failed commit becomes a swallowed error. Defer a rollback and `return tx.Commit()` explicitly; the deferred rollback after a successful commit returns `sql.ErrTxDone`, so discard that one error **explicitly** (`_ = tx.Rollback()`) rather than leaving a bare `defer tx.Rollback()` for `errcheck` to flag.
- **Retry only what the database calls retryable.** SQLSTATE `40001` (serialization failure under `SERIALIZABLE`/`REPEATABLE READ`) and `40P01` (deadlock, possible in any isolation level) are retryable; inspect `*pgconn.PgError.Code` / `errors.As`. Lock rows in deterministic order (`SELECT ... WHERE id = ANY($1) ORDER BY id FOR UPDATE`) to avoid A→B/B→A deadlocks; wrap the transaction in a bounded jittered retry and make the work idempotent so a client retry cannot double-apply.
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

`DO NOTHING ... RETURNING id` returns **no row** on conflict (it inserted nothing); handle zero rows and select the existing id, or use PG 18+ `ON CONFLICT (idempotency_key) DO SELECT RETURNING id`, or the portable no-op upsert `ON CONFLICT (idempotency_key) DO UPDATE SET idempotency_key = EXCLUDED.idempotency_key RETURNING id`. A retry that creates a second payment is a data bug, and no amount of test coverage on the happy path catches it.

## Outbox, not dual writes

Writing the database and publishing to a queue in the same handler is two systems and no atomicity: one succeeds, the other fails, and the message is lost or duplicated.

1. In one transaction, write the domain row **and** an `outbox` row (`id`, `topic`, `payload`, `created_at`, `published_at NULL`).
2. A relay goroutine (or Debezium/CDC) claims unpublished rows in batches with `SELECT ... WHERE published_at IS NULL ORDER BY id LIMIT n FOR UPDATE SKIP LOCKED`, publishes, then marks them published; multiple relay instances then cannot double-claim, and a crash between publish and mark may duplicate (keep consumers idempotent by event id).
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
- **Stampede control:** a hot key expiring under load sends every request to the database. Wrap the loader in `singleflight.Group` and use `DoChan` with a `select` on `ctx.Done()` so a cancelled caller does not block behind another caller's slow load; add TTL jitter.
- **Never cache an authorization decision** as the only source of truth; permissions change, and a stale "allowed" is a breach. Re-check authorization against the authoritative store on every request (or a short-TTL cache with explicit revocation/invalidation and documented max staleness), and always enforce object ownership/tenant scope in the query — see [security.md](security.md#authentication-authorization-and-tokens).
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
| `[CRC]` | Go Code Review Comments — https://go.dev/wiki/CodeReviewComments |
| `[DOC]` | Standard library docs (`net/http`, `net`) — https://pkg.go.dev/ ; Standard library docs (`database/sql`) — https://pkg.go.dev/database/sql |
| `[REL]` | Go release notes — https://go.dev/doc/devel/release |
| `[SEC]` | Go Security Best Practices — https://go.dev/doc/security/best-practices |
| `[UBER]` | Uber Go Style Guide — https://github.com/uber-go/guide/blob/master/style.md |
| `[PGX]` | pgx documentation — https://pkg.go.dev/github.com/jackc/pgx/v5 |
| `[SQL]` | PostgreSQL INSERT (`ON CONFLICT`, `RETURNING`), transaction isolation and locking — https://www.postgresql.org/docs/current/sql-insert.html |
| `[MOD]` | Go Modules Reference — https://go.dev/ref/mod |
| `[PGC]` | PostgreSQL docs: transactions, isolation, `statement_timeout` — https://www.postgresql.org/docs/current/ |
