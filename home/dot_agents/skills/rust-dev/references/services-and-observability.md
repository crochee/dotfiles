**Load this reference when:** building production Rust HTTP/gRPC services (`axum`, `tonic`, `tower`), wiring databases (`sqlx`), setting timeouts/load-shedding/graceful shutdown, reusing HTTP clients, or configuring `tracing` and OpenTelemetry.

## Contents

- [Production service stack](#production-service-stack)
- [Hardening Axum and Tower HTTP servers](#hardening-axum-and-tower-http-servers)
- [Graceful shutdown and connection draining](#graceful-shutdown-and-connection-draining)
- [Outbound clients and resilience](#outbound-clients-and-resilience)
- [Database layer with SQLx](#database-layer-with-sqlx)
- [Structured telemetry: tracing, OpenTelemetry and metrics](#structured-telemetry-tracing-opentelemetry-and-metrics)
- [Configuration and health probes](#configuration-and-health-probes)
- [SLOs, alerts and observability acceptance](#slos-alerts-and-observability-acceptance)

## Production service stack

Standard Tokio-native production stack (pure-Rust TLS via `rustls` avoids OpenSSL cross-compile and ABI pain):

| Role | Default crate | Why |
|---|---|---|
| HTTP server & routing | `axum` 0.8 + `hyper` 1.x | Macro-free extractors, native `tower::Service` composition |
| Middleware | `tower` + `tower-http` | Shared across `axum` and `tonic`: timeouts, tracing, compression, limits |
| gRPC | `tonic` 0.14 + `tonic-prost` + `prost` (build: `tonic-prost-build`) | Shares `hyper`/`tower`/`tokio` with `axum`; tonic 0.14 has no built-in prost codec |
| Outbound HTTP | `reqwest` 0.13 (`default-tls` = rustls + aws-lc-rs, no OpenSSL by default; 0.12: `rustls-tls`) | Pooled HTTP/1.1 + HTTP/2 client |
| Async SQL | `sqlx` (or `diesel` / `diesel-async`) | Compile-time query verification + offline `.sqlx/` cache |
| Retries | `backon` | Composable exponential backoff with jitter |
| Observability | `tracing` + `tracing-subscriber` + `opentelemetry` + `metrics` | Async-aware spans, structured JSON logs, OTLP traces/metrics |

## Hardening Axum and Tower HTTP servers

Bare `axum` defaults are prototype defaults, not production defaults:

| Layer | Bare default | Production baseline | What breaks if omitted |
|---|---|---|---|
| **Request body limit** | 2 MiB on `Json`/`Bytes`; **unbounded** on `Request::into_body()` or `Body::poll_frame` | Global `tower_http::limit::RequestBodyLimitLayer::new(256 * 1024)` for every consumer + per-route `DefaultBodyLimit::max(...)` (e.g., 16 KiB on `/login`), explicit higher cap only on uploads | Single `POST` exhausts RAM |
| **Keep-alive / header timeout** | No timer installed by `axum::serve`; hyper's 30s `header_read_timeout` is disabled (warns and returns `None`) | Run `hyper_util::server::conn::auto::Builder` with `.http1().timer(TokioTimer::new()).header_read_timeout(...)`, or rely on proxy/LB idle timeouts; set reverse-proxy keep-alive **strictly shorter** than the configured timeout | Idle connection reuse `502`s or Slowloris exposure |
| **Per-request deadline** | None | `tower_http::timeout::TimeoutLayer` on normal API router (covers response future/headers, not body transfer); use `RequestBodyTimeoutLayer`/`RequestBodyDeadlineLayer` and `ResponseBodyTimeoutLayer`/`ResponseBodyDeadlineLayer` for streaming bodies. Keep SSE/WebSocket routes **outside** `TimeoutLayer` | Hung upstream pins slots forever, or SSE streams die at 15s |
| **Overload admission** | Unbounded task spawn | Bounded `Arc<tokio::sync::Semaphore>` returning `503` + `Retry-After` on `try_acquire_owned()` miss | Latency collapse / OOM kill under burst |
| **Error responses** | Plain-text rejections (`JsonRejection`) | Unified `AppError` implementing `IntoResponse` with structured JSON envelope; log internal error, return sanitized message | Internal SQL/stack traces leak on `500` |
| **Shared state** | — | Single cheaply `Clone` `AppState(Arc<Inner>)` via `State<AppState>` (`M-SERVICES-CLONE`) `[MSRG]` | Infectious `Arc<...>` everywhere |

**Tower layer ordering trap:** On `axum::Router`, multiple `.layer(A).layer(B)` calls wrap **bottom-to-top** (`B` runs *before* `A` on incoming requests). Always stack middleware inside `tower::ServiceBuilder::new().layer(outer).layer(inner)`, which runs **top-to-bottom** on requests and bottom-to-top on responses:

```rust
use std::{sync::Arc, time::Duration};
use axum::{extract::DefaultBodyLimit, http::StatusCode, routing::get, Router};
use tokio::sync::Semaphore;
use tower::ServiceBuilder;
use tower_http::{limit::RequestBodyLimitLayer, timeout::TimeoutLayer, trace::TraceLayer};

#[derive(Clone)]
pub struct AppState {
    pub admission: Arc<Semaphore>,
}

pub fn build_router(state: AppState) -> Router {
    let api = Router::new()
        .route("/api/v1/items", get(list_items))
        .layer(
            ServiceBuilder::new()
                .layer(TraceLayer::new_for_http())
                .layer(TimeoutLayer::with_status_code(
                    StatusCode::GATEWAY_TIMEOUT,
                    Duration::from_secs(15),
                ))
                .layer(RequestBodyLimitLayer::new(256 * 1024))
                .layer(DefaultBodyLimit::max(256 * 1024)),
        );

    Router::new()
        .route("/livez", get(|| async { StatusCode::OK }))
        .merge(api)
        .with_state(state)
}
# async fn list_items() -> StatusCode { StatusCode::OK }
```

**Load shedding with RAII permits:** Because `OwnedSemaphorePermit` releases on `Drop`, a client disconnect or timeout immediately returns capacity without manual bookkeeping:

```rust
use axum::{http::{header, StatusCode}, response::{IntoResponse, Response}};

pub async fn guarded_handler(state: AppState) -> Response {
    let Ok(_permit) = state.admission.clone().try_acquire_owned() else {
        return (StatusCode::SERVICE_UNAVAILABLE, [(header::RETRY_AFTER, "1")]).into_response();
    };
    StatusCode::OK.into_response()
}
```

## Graceful shutdown and connection draining

`axum::serve(listener, app).with_graceful_shutdown(signal)` stops accepting new connections and waits for all active responses to complete. **Trap:** open SSE, WebSocket, or long-polling handlers never complete on their own, causing `with_graceful_shutdown` to hang until the orchestrator sends `SIGKILL`.

Wire a single shutdown sequence with a bounded ceiling:

1. **Detect** both `SIGINT` (`tokio::signal::ctrl_c()`) and Unix `SIGTERM` (`SignalKind::terminate()`).
2. **Broadcast** `shutdown_token.cancel()` so SSE/WebSocket streams and background workers break out of their loops immediately.
3. **Drain HTTP** via `with_graceful_shutdown(...)` and **drain background workers** via `tracker.close(); timeout(DRAIN_LIMIT, tracker.wait()).await` (see [async-and-concurrency.md](async-and-concurrency.md#structured-concurrency-joinset-vs-tasktracker)).
4. **Flush telemetry** (`tracer_provider.shutdown()`, `meter_provider.shutdown()`) and **close pools** (`pool.close().await`) before returning from `main`.

## Outbound clients and resilience

- **Construct one `reqwest::Client` per service and clone it via `AppState`:** `reqwest::Client` wraps an `Arc` around its connection pool and TLS session cache. Creating `Client::new()` per request disables keep-alive, exhausts ephemeral ports, and triggers a full TLS handshake on every call.
- **Set explicit timeouts on every client:**
  ```rust
  let http = reqwest::Client::builder()
      .connect_timeout(Duration::from_secs(3))
      .timeout(Duration::from_secs(10))
      .pool_idle_timeout(Duration::from_secs(60))
      .build()?;
  ```
- **Retry only transient, idempotent operations:** Use exponential backoff **with jitter** (`backon::ExponentialBuilder::default().with_jitter()`) and a retry budget/max-attempt cap. Never retry `4xx` client errors or non-idempotent mutations without an idempotency key.
- **Bound blocking work behind a semaphore:** CPU-heavy handlers (Argon2/bcrypt, compression, PDF rendering) go to `tokio::task::spawn_blocking` gated by a dedicated `Semaphore` so a burst cannot saturate the blocking thread pool. For bulk CPU parallelism across many items — not one request's unit of work — hand the batch to a dedicated `rayon` pool and await the result instead (see [async-and-concurrency.md](async-and-concurrency.md#never-block-the-executor-and-cooperative-yielding)).

## Database layer with SQLx

- **Configure every pool bound explicitly:**
  ```rust
  let pool = sqlx::postgres::PgPoolOptions::new()
      .max_connections(20)
      .min_connections(2)
      .acquire_timeout(Duration::from_secs(3))
      .idle_timeout(Duration::from_secs(300))
      .max_lifetime(Duration::from_secs(1800))
      .connect(&cfg.database_url)
      .await?;
  ```
- **Behind PgBouncer in transaction mode, protocol-level prepared statements break:** sqlx caches statements per connection (`statement_cache_capacity`), but a transaction-pooled session is a different backend on the next statement. Choose deliberately: session pooling, PgBouncer `max_prepared_statements`, or a disabled statement cache — and test the choice against your sqlx version, because cache-disabled paths have had both correctness and server-memory regressions.
- **Set server-side timeouts as well as client ones:** `PgConnectOptions::new().options([("statement_timeout", "5000"), ("idle_in_transaction_session_timeout", "10000")])` (typed builder from sqlx-postgres; URL-encode if using a DSN) stops a runaway query or leaked transaction pinning a pool slot forever.
- **Retry only what the database says is retryable:** under `SERIALIZABLE`/`REPEATABLE READ`, a conflict returns SQLSTATE `40001`; wrap that transaction in a bounded retry loop with backoff, and make the work idempotent so a client retry cannot double-apply it.
- **Size the pool from the database's limit:** `replicas × max_connections` must stay below Postgres `max_connections` minus the superuser reserve; behind an external pooler keep the app pool small (≈5–10) and let the pooler multiplex.
- **Compile-time checked queries + offline CI:** Prefer `sqlx::query_as!` for static queries and commit `.sqlx/` via `cargo sqlx prepare --workspace` so CI builds with `SQLX_OFFLINE=true` without needing a live database at compile time. For dynamic predicates/filters, use `sqlx::QueryBuilder` with bound parameters — never `format!` SQL strings.
- **Never hold a DB connection or transaction across external network I/O:** An open transaction waiting on a slow webhook or third-party HTTP call starves the connection pool and holds row locks. Commit the domain mutation + an outbox event row in one short transaction, and dispatch the external call asynchronously from an outbox worker.
- **SQLx cancellation safety:** Dropping a future holding an uncommitted `sqlx::Transaction` rolls it back lazily on the pool's background cleanup — avoid cancelling transactions mid-flight inside `select!`.
- **`PgListener::try_recv().await` over `recv()`:** When Postgres drops an idle `LISTEN` connection, `sqlx` reconnects transparently (`eager_reconnect` defaults to true) and `recv()` can hide the disconnect, silently dropping `NOTIFY` events emitted during the gap. Use `try_recv().await?` (`Ok(None)` signals a reconnect gap) and reconcile state on reconnect.
- **Read-through cache `.await` races:** Because an async handler can suspend across `.await`, a stale cache-miss fetch can resume *after* a concurrent invalidation/revocation and re-populate stale data. Stamp cache entries with a monotonic epoch/generation counter or version and refuse to write older generations.
- **Migrations:** Keep migrations forward-only and expand-and-contract for zero-downtime deploys; test migrations on a real database using `#[sqlx::test]` or `testcontainers`.

## Structured telemetry: tracing, OpenTelemetry and metrics

- **Libraries emit events; only the binary installs the subscriber.** Never call `tracing_subscriber::fmt::init()` in a library crate. `[MSRG]`
- **Structured fields, never string interpolation:** Use `tracing::info!(order_id = %id, latency_ms, "order accepted")` so log pipelines index fields without regex parsing and avoid allocating on disabled levels. `[MSRG]`
- **Propagate spans across `tokio::spawn` explicitly:** tracing's current-span context is thread-local, NOT inherited automatically across `tokio::spawn`. Attach the current span with `.instrument(tracing::Span::current())` (or `.in_current_span()`):

```rust
use tracing::Instrument;

let span = tracing::info_span!("sync_job", job_id = %id);
tokio::spawn(run_job(id).instrument(span));
```

- **Disciplined `#[instrument]`:** Skip large, non-`Debug`, or sensitive arguments: `#[instrument(skip(pool, secret_key), fields(user_id = %req.user_id), err(Debug))]`. Never log tokens, passwords, or PII; verify redaction in `Debug` impls (`M-PUBLIC-DEBUG`). `[MSRG]`
- **Hot-path telemetry (`M-LOG-OVERHEAD`):** Do not emit per-item `debug!`/`trace!` inside tight loops; emit one summary event per batch or increment an atomic counter/metric.
- **Continuous profiling for anything with an SLO:** a sampling profiler (Pyroscope/Parca with the `pprof` crate, or an eBPF agent) attributes a live latency regression to a function without reproducing it locally; sample around 100 Hz and keep labels bounded. `[MSRG]`
- **Flush OpenTelemetry providers on shutdown:** OTLP batch exporters buffer spans/metrics in memory; call `tracer_provider.shutdown()` and `meter_provider.shutdown()` during graceful shutdown or the last batch is lost on exit.
- **Compose subscriber layers cleanly:** Stack `tracing_subscriber::registry()` with `EnvFilter` (`RUST_LOG`), a JSON fmt layer in production (compact pretty layer in dev), and `tracing_opentelemetry::layer().with_tracer(tracer)` for distributed traces — a bare `layer()` wraps a `NoopTracer`. Name `opentelemetry_sdk` and `opentelemetry-otlp`; call `SdkTracerProvider::shutdown()` and `SdkMeterProvider::shutdown()` during graceful shutdown and handle errors.

## Configuration and health probes

- **Validate once at startup into typed config structs** (e.g., `figment` or `config` layered from defaults → config file → env vars, with `#[serde(deny_unknown_fields)]` and `TryFrom` invariants). Pass config explicitly via constructors or `AppState`; avoid global `static` config (`M-AVOID-STATICS`) so tests run concurrently in one process without env clashes. `[MSRG]`
- **Separate `/livez` and `/readyz`:**
  - `/livez` (liveness): returns `200 OK` if the event loop is responsive — **never** checks downstream DBs/queues (or a transient DB hiccup causes orchestrators to restart-loop healthy pods).
  - `/readyz` (readiness): checks whether the service can serve traffic (pool healthy, startup warmed, `shutdown_token` not cancelled — flip to `503` immediately on `SIGTERM` before draining).

## SLOs, alerts and observability acceptance

Telemetry that nobody has verified is decoration. Instrument the signals below, then **prove they fire** with fault injection before trusting them in an incident.

**Signals to emit (per service and per dependency):**

| Signal | Metric shape | Why |
|---|---|---|
| Request rate / errors / duration | Counter + histogram labelled by route *template*, method, status class | RED method: the three numbers that define user-facing health |
| Saturation | Gauge: in-flight requests, pool in-use/total, queue depth, `Semaphore` permits free, thread/task counts | The leading indicator of collapse, visible before errors rise |
| Dependency health | Counter/histogram per outbound client (DB, cache, HTTP) with the dependency name as a label | Tells you *which* dependency is failing without reading logs |
| Runtime health | `tokio_metrics` / `tokio-console` task counts, poll times, blocking-pool queue depth | Distinguishes "slow code" from "starved executor" |
| Resource use | Process RSS, open FDs, CPU throttling | Leak and limit diagnosis (see soak testing in [testing.md](testing.md#load-stress-and-soak-testing)) |

**Label discipline (cardinality is a production incident waiting to happen):** never label with user IDs, request IDs, raw URL paths, email addresses, or unbounded error messages. Use route templates (`/users/{id}` in axum 0.8; axum rejects `:id`) and error *classes*, and keep traces/logs as the unbounded channel instead.

**SLOs and alerting:**

- Define an SLO per user-facing journey (availability and latency), not per host: e.g. "99.9% of `POST /checkout` succeed within 500 ms over 28 days".
- Alert on **error-budget burn**, multi-window: a fast window pages (14.4× burn over 1h **and** 5m confirmation) and a slow window files a ticket (6× over 6h **and** 30m) rather than instantaneous thresholds, which either page on noise or miss slow bleeds.
- Page only on **symptoms users feel** (SLO burn, smoke probe failing); file tickets for causes (high CPU, a saturated pool, a noisy dependency).
- Every alert rule ships with a **runbook link** and an owner. An alert without a runbook is a page to nobody.
- Keep rules and dashboards in version control (Prometheus rule files, provisioned dashboard JSON/Jsonnet), reviewed like code.

**Observability acceptance — the test that most teams skip.** Before the first production deploy of a new service or a new critical path, inject each failure in staging and assert the *whole chain* responds:

| Inject (tool) | Assert |
|---|---|
| Kill / refuse the DB (Toxiproxy `enabled=false`, or stop the container) | `/readyz` flips to `503`, `db_unavailable` alert fires within the MTTD target, the request log carries `error.kind=db`, the trace shows the failing span, and the client sees `503` (not a hang) |
| Add 2 s latency to a dependency (`toxiproxy` latency toxic) | p99 histogram crosses the SLO threshold; the timeout path fires; no worker thread is blocked (task count steady) |
| Force a code-level failure (`fail::cfg("storage_write_error", "return")`) | Rollback path runs, no partial state is committed, the error metric increments once |
| Trigger a panic in a handler | Under `panic = "unwind"` the request fails and the process keeps serving; under `panic = "abort"` the pod restarts and recovers — either way the error is counted once and the alert fires |

Automate what you can: query the alerting API in CI (`ALERTS{alertname="DbUnavailable"}` reaches `firing` within N seconds), and fetch the trace from the collector to assert it has spans for HTTP → handler → DB with the same trace ID.

**Synthetic probes.** Run an external blackbox check that performs a real authenticated read (and a scratch write) against `/readyz` and the critical journey from *outside* the cluster, on a schedule. It is the only signal that survives a broken load balancer, DNS, or TLS chain — and it is the smoke suite of [testing.md](testing.md#regression-and-smoke-testing) running continuously.

**Trace acceptance.** One request must yield a complete span tree across every hop: inbound `traceparent` honoured, outbound headers injected, context carried across `tokio::spawn` and across queue boundaries (in the message envelope, not task-locals).
