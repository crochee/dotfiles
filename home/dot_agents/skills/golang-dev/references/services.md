**Load this reference when:** the change touches a server or a client: timeouts, shutdown, routing, middleware, body limits, gRPC/Connect, queue consumption, retries, health endpoints, or the listener address.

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
| `IdleTimeout` | a kept-alive connection between requests | idle connections accumulate to the fd limit |

`ReadTimeout` and `WriteTimeout` are absolute from the start of the request, not idle deadlines. A handler that legitimately needs longer moves the deadline onto its own context; a stream (SSE, websocket) cannot rely on `WriteTimeout` at all and owns its own deadline management. `http.ListenAndServe` leaves every timeout at zero — a public service must construct the `Server` explicitly. `[SEC]`

## Graceful shutdown

```go
ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
defer stop()

go func() {
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatalf("listen: %v", err)
	}
}()

<-ctx.Done()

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
mux.HandleFunc("/", root) // {$} anchors to "/" only
```

- `r.PathValue("id")` reads a segment; `{rest...}` captures the remainder; `{$}` anchors the end.
- Middleware is `func(http.Handler) http.Handler`. A wrapper around `http.ResponseWriter` **must implement `Unwrap() http.ResponseWriter`**, or `http.ResponseController` can no longer `Flush`/`Hijack` for every handler behind it. `[DOC]`
- **Order matters:** recovery → request id → logging → body limit → coarse rate limit → auth → per-principal quota → authz → handler. Recovery is outermost so a panic in auth is still counted; the body cap and the coarse limiter run before auth, so a flood never pays for token verification. A per-principal quota needs the identity, so it sits after auth.
- A middleware that writes a response must not call `next` afterwards; `http.Error` after a partial write is a superfluous-WriteHeader bug.

## Body limits and load shedding

- **`http.MaxBytesReader(w, r.Body, limit)`** on every path that reads a body; it also tells the server to close the connection instead of reading the rest.
- **Reject early and cheaply:** `Content-Length` above the limit is a `413` before any read.
- **Concurrency limit:** a buffered channel or `golang.org/x/sync/semaphore` around the handler; when full, answer `503` with `Retry-After` instead of queueing until the latency SLO collapses. Load shedding is a feature.
- **Queue depth is a limit too:** an unbounded worker queue converts a spike into an OOM. Bound it and shed at the enqueue site.

## gRPC and Connect

- **Connect for a new service:** it speaks gRPC, gRPC-Web and plain JSON over the same handler, runs on `net/http`, and needs no separate server stack. Use `grpc-go` when you need its exact features (advanced LB policies, xDS).
- **Set the message-size limits explicitly:** gRPC `grpc.MaxRecvMsgSize`/`MaxSendMsgSize` (default 4 MiB), Connect `connect.WithReadMaxBytes`/`WithSendMaxBytes`. The default is a limit, not a guarantee — a client can send a bomb below it.
- **Deadlines are mandatory:** a client that sets none gets none. On the server, derive from the incoming deadline and *shorten* it for downstream calls; never extend it.
- **Interceptor order mirrors HTTP middleware** (`grpc.ChainUnaryInterceptor` or `connect.WithInterceptors`): recovery (turn a panic into `codes.Internal`), then metrics/logging, then coarse rate limit, then auth, then the per-principal quota.
- **Status codes are the contract:** `NotFound`, `InvalidArgument`, `PermissionDenied`, `Unauthenticated`, `ResourceExhausted`, `Unavailable`. Returning `Unknown` for everything makes the client's retry policy impossible to write.
- **Keepalive and connection reuse:** set server `KeepaliveParams` and client `keepalive` so an idle load balancer does not silently drop a connection mid-call.

## Queue consumers

- **At-least-once delivery is the only assumption.** Every handler is idempotent by message id (see [data-and-storage.md](data-and-storage.md#writes-that-survive-retries)).
- **Acknowledge after the side effect commits**, not before; an ack before the write loses the message on a crash.
- **Bound the in-flight count** (`MaxNumMessages`/prefetch) to what the downstream can absorb; a large prefetch is a memory leak with extra steps.
- **Poison messages:** count attempts, then move to a dead-letter queue with the original payload and the last error. An infinite retry loop blocks the partition behind it.
- **Stop on `SIGTERM`:** stop fetching, drain in-flight, return unacked messages. A consumer that exits with in-flight work forces a redelivery storm.
- **Visibility timeout must exceed the handler's worst case**, or the message is redelivered while the first attempt is still running.

## Outbound clients and resilience

- **One client per downstream, created once**, with `Timeout` set. A client per request never reuses a connection and re-handshakes TLS every time.
- **Tune the transport**: `MaxIdleConnsPerHost` (default 2 is too low), `IdleConnTimeout` below the upstream's keep-alive, `ForceAttemptHTTP2` where it helps.
- **Retry only idempotent operations**, only on transport failures and `429`/`502`/`503`/`504`, with a budget, jittered exponential backoff, and the caller's deadline as the ceiling. A retry that ignores the deadline turns one slow call into a timeout cascade.
- **Circuit breaker** per downstream to stop hammering a failing dependency; open on error rate, half-open with a single probe.
- **Cap the response:** `io.LimitReader` on the body, and never `json.NewDecoder(resp.Body)` without closing it — a leaked body keeps the connection.
- **Propagate the deadline** downstream: `context.WithTimeout(ctx, remaining/2)` when a call fans out, so the parent still has budget to handle the failure.

## Health endpoints

- **`/livez`** — the process is alive and the event loop is running. No dependency checks: a liveness probe that pings Postgres restarts every pod during a database incident.
- **`/readyz`** — the process can take traffic: config loaded, listener bound, and (at most) one bounded ping to a hard dependency. Return `503` with a body naming the failing check.
- Both endpoints are cheap, unauthenticated, and excluded from metrics/logging noise; a probe every second per pod must not become the top log source.

## The listener address

`net.JoinHostPort(host, strconv.Itoa(port))` — never `fmt.Sprintf("%s:%d", …)`, which produces `::1:8080` for an IPv6 literal. Since 1.25, `go vet`'s `hostport` analyzer reports it. `[CRC]`

## TLS

TLS is the server's job, not the handler's: `srv.TLSConfig` carries the minimum version and cipher policy, `ListenAndServeTLS` loads the certificate. Policy, rotation, and the trust boundary are in [security.md](security.md#tls-and-the-web-surface); the backend hop behind a TLS-terminating proxy still needs the four timeouts and the shutdown path.

## Sources

| Tag | Source |
|---|---|
| `[CRC]` | Go Code Review Comments — https://go.dev/wiki/CodeReviewComments |
| `[DOC]` | Standard library docs (`net/http`, `net`) — https://pkg.go.dev/ |
| `[REL]` | Go release notes — https://go.dev/doc/devel/release |
| `[SEC]` | Go Security Best Practices — https://go.dev/doc/security/best-practices |
| `[UBER]` | Uber Go Style Guide — https://github.com/uber-go/guide/blob/master/style.md |
