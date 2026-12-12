# Python Observability Reference

**Load this reference when:** adding logging, traces or metrics; defining an SLO or an alert; exposing
profiling in production; or proving that the instrumentation works before an incident does. A service
you cannot see is a service you debug by redeploying.

## Contents

- [Logging](#logging) · [Correlation](#correlation) · [Metrics](#metrics) · [Tracing](#tracing)
- [SLOs and alerts](#slos-and-alerts) · [Error tracking](#error-tracking) · [Production profiling](#production-profiling)
- [Testing instrumentation](#testing-instrumentation) · [Anti-patterns](#anti-patterns)

## Logging

Library code logs through `logging.getLogger(__name__)` and configures nothing: no handler, no level,
no `basicConfig`. Configuration happens once, in the entry point, so the host application keeps control.

```python
# src/myapp/observability/logging_setup.py — requires Python >= 3.15
import json
import logging
from contextvars import ContextVar

request_id: ContextVar[str] = ContextVar("request_id", default="-")


class JsonFormatter(logging.Formatter):
    """One JSON object per line: what a log shipper can index."""

    def format(self, record: logging.LogRecord) -> str:
        payload: dict[str, object] = {
            "level": record.levelname,
            "logger": record.name,
            "message": record.getMessage(),
            "request_id": request_id.get(),
        }
        payload.update(getattr(record, "extra_fields", {}))
        if record.exc_info:
            payload["exc"] = self.formatException(record.exc_info)
        return json.dumps(payload, ensure_ascii=False)


def configure(level: int = logging.INFO) -> None:
    """Called once from main(); never at import time."""
    handler = logging.StreamHandler()
    handler.setFormatter(JsonFormatter())
    logging.basicConfig(level=level, handlers=[handler])
```

- `logger.info("parsed %d rows", count)` formats lazily; an f-string is built even when the level is
  off, and the `LOG`/`G` ruff families flag it.
- **Levels mean something**: `ERROR` is a broken invariant or a failed operation that needs a human;
  `WARNING` is a degraded path the system handled; `INFO` is a state change worth one line per
  request; `DEBUG` is off in production and may contain detail. A `INFO` line per database query is a
  bill, not observability.
- **Structured extras** go through `extra=`: `logger.info("charged", extra={"extra_fields":
  {"amount": 5}})` — the formatter merges them into the JSON object.
- **Never log secrets, tokens, full request bodies or PII**; log an id and hold credentials in
  `SecretStr`. A redaction filter on the handler is a second line of defence, not the first.
- **`logger.exception(...)` inside `except`** includes the traceback; `logger.error` with the exception
  formatted by hand loses frames. Log each failure once, at the layer that decides to stop handling
  it — not at every layer on the way up.
- **Audit events are not application logs**: who changed what, from where, with which request id, and
  the before/after values. They have their own retention and access rules.

`structlog` is a reasonable choice when the team wants context binding as a first-class API
(`log.bind(order_id=...)`) and a processor pipeline. It is a wrapper over `logging`; do not run both
configurations. The rule is the same: configured once, JSON out, no secrets.

## Correlation

Every log line, span and metric exemplar from one request should carry the same id. The mechanism is
`contextvars`, which propagate into tasks, `to_thread` and most async frameworks, and which the
middleware sets once.

```python
# src/myapp/entrypoints/middleware.py
from uuid import uuid4

from myapp.observability.logging_setup import request_id


def begin_request(incoming: str | None) -> str:
    """Trust an inbound id only from a known proxy; otherwise mint one."""
    value = incoming or uuid4().hex
    request_id.set(value)
    return value
```

- **Propagate, do not regenerate**: a new id at each hop breaks the trace. Accept an inbound
  `x-request-id`/`traceparent` from trusted infrastructure, then reuse it.
- **Threads and processes**: `contextvars` reach `asyncio.to_thread`; a `ProcessPoolExecutor` job does
  not inherit them — pass the id as an argument and set it inside the worker.
- **Queues**: put the trace context in the message headers; the consumer restores it before handling.

## Metrics

`prometheus_client` is the default. Export one registry, one `/metrics` endpoint, and name things in
the unit the dashboard needs.

| Type | Use | Note |
|---|---|---|
| `Counter` | Requests, errors, bytes, jobs completed | Only increases; use `_total` suffix |
| `Gauge` | In-flight requests, queue depth, pool size | Can go up and down; read it at scrape time |
| `Histogram` | Latency, payload size | Buckets are the design; the default `le` set is rarely right |
| `Summary` | Client-side quantiles | Cannot be aggregated across replicas; prefer histograms |

```python
# src/myapp/observability/metrics.py — requires prometheus-client >= 0.21
from prometheus_client import Counter, Histogram

REQUESTS = Counter(
    "http_requests_total",
    "HTTP requests",
    ["method", "route", "status"],
)
LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency",
    ["route"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0),
)


def observe(method: str, route: str, status: int, seconds: float) -> None:
    REQUESTS.labels(method=method, route=route, status=str(status)).inc()
    LATENCY.labels(route=route).observe(seconds)
```

- **Label cardinality is the bill.** `route` is the template (`/orders/{id}`), never the raw path;
  `user_id`, `email` and raw URLs are unbounded and will take down Prometheus. `status` is a class
  (`2xx`, `4xx`) or the code; both is fine, a raw error message is not.
- **Multiprocess mode**: with `--workers N`, every process has its own registry. Set
  `PROMETHEUS_MULTIPROC_DIR` to a writable directory and use `prometheus_client.multiprocess` — otherwise
  scrape sees one worker's counters and silently under-reports.
- **RED** (rate, errors, duration) per route and **USE** (utilisation, saturation, errors) per
  resource are the two dashboards worth building first.
- **Exemplars** link a histogram bucket to a trace id; they are what makes "which request was slow"
  answerable from a metric.

## Tracing

OpenTelemetry is the standard. Two levels: auto-instrumentation for the frameworks and clients, and
manual spans for the domain operations that matter. `[OTEL]`

```console
uv add opentelemetry-distro opentelemetry-exporter-otlp
uv run opentelemetry-instrument --traces_exporter otlp myapp
```

```python
# src/myapp/application/charge.py — requires opentelemetry-api >= 1.30
from opentelemetry import trace

tracer = trace.get_tracer(__name__)


def charge(customer_id: str, amount_cents: int) -> str:
    """A span with the attributes an operator will filter on."""
    with tracer.start_as_current_span("charge") as span:
        span.set_attribute("customer.id", customer_id)
        span.set_attribute("charge.amount_cents", amount_cents)
        return f"ch_{customer_id}"
```

- **Name spans by operation, not by parameter**: `charge`, not `charge(a, 100)`. Attributes carry the
  values; the span name is the aggregation key.
- **Attributes follow semantic conventions** (`http.*`, `db.*`, `messaging.*`) where they exist; a
  bespoke attribute is fine, a wrong use of a standard one breaks every dashboard.
- **Do not put PII or secrets in attributes**: traces are exported, stored and shared.
- **Propagation is W3C `traceparent`**; the HTTP client and server instrumentation handle it. Across a
  queue, inject the context into message headers and extract it in the consumer — otherwise the trace
  stops at the publish.
- **Sampling**: head-based sampling (10%) is the cheap default; tail-based sampling keeps every error
  and slow trace, which is what you actually debug. Decide the collector's role before instrumenting
  everything.
- **Logs and traces join on `trace_id`**: add it to the JSON formatter from the active span context, so
  a log search leads to the trace and back.

## SLOs and alerts

An SLO is a promise measured from the user's side: "99.9% of `POST /orders` succeed in under 500 ms over
30 days". Alert on the *burn rate* of that budget, not on CPU.

| Signal | Definition | Alert |
|---|---|---|
| Availability SLI | successful requests / total | Fast burn: 14.4× over 1 h (2% of a 30-day budget) |
| Latency SLI | requests under the threshold / total | Same shape, with the threshold from the product |
| Error budget | 1 − SLO | Exhausted → freeze risky changes, not silence the alert |
| Saturation | queue depth, pool wait, CPU throttling | Page only when the user-facing SLI is trending down |

- **Page on symptoms, ticket on causes.** A dashboard alerts on a 5xx rate or a latency SLI; a
  saturation metric is a diagnostic, not a 3 a.m. page.
- **Every alert names an action**: runbook link, dashboard, and the first query to run. An alert with
  no action is noise, and noise trains people to ignore alerts.
- **Test the alert path**: inject a failure in staging and confirm the page fires; an alert rule that
  was never exercised is a hypothesis.

## Error tracking

- **One error tracker** (Sentry or equivalent), initialised in the composition root, with the release
  identifier and environment attached to every event.
- **Scrub before send**: `before_send` removes headers, cookies, tokens and known PII keys; the DSN
  and the scrubber are configuration, tested once.
- **Group by exception, not by message**: a message with an id in it creates one issue per user.
- **Do not report handled business outcomes** (`NotFound`, validation 422) as errors; they are
  metrics. An error tracker full of expected 404s is a second logging system.
- The tracker's trace/span id should match the application's, so the event links back to the trace.

## Production profiling

| Tool | Use | Cost |
|---|---|---|
| `py-spy dump --pid <pid>` | Every thread's stack, once: the hung worker or the deadlock | Negligible; no restart |
| `py-spy top --pid <pid>` | Live sampling of a running process | Low; a few percent |
| `profiling.sampling` (3.15) | Statistical profiler in the standard library, `attach`/`dump` | Low; the modern default for a local investigation |
| `memray` | Allocation tracking, leak hunting, flame graphs | Higher; run in staging |
| Continuous profiler (Pyroscope, Grafana) | Aggregate CPU/memory flame graphs across the fleet | Agent overhead; best for a service under load |

- **A dead process leaves no traceback** for a hang: `py-spy dump` first, before restarting.
- **Profile the artefact that is deployed**, same interpreter and same build; a profile against the
  dev environment answers a different question.
- **Continuous profiling is a capacity tool**: it tells you which function got slower between two
  releases, not why one request was slow — the trace does that.

## Testing instrumentation

Instrumentation is code, and untested instrumentation is the part that is wrong during the incident.

```python
# tests/test_telemetry.py — requires opentelemetry-sdk >= 1.30
from opentelemetry import trace
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import SimpleSpanProcessor
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter


def test_charge_emits_a_span_with_the_amount() -> None:
    exporter = InMemorySpanExporter()
    provider = TracerProvider()
    provider.add_span_processor(SimpleSpanProcessor(exporter))
    trace.set_tracer_provider(provider)

    from myapp.application.charge import charge

    charge("c1", 500)

    span = exporter.get_finished_spans()[0]
    assert span.name == "charge"
    assert span.attributes["charge.amount_cents"] == 500
```

- **Assert the contract**: span name, key attributes, metric label values, log fields. Not the SDK's
  internals.
- **Fault injection** is the acceptance test for alerting: make the dependency fail, assert the error
  metric increments and the log carries the request id.
- **A metrics test** should reset the registry between tests (or use a fresh `CollectorRegistry`),
  otherwise label state leaks and the second test sees the first one's counts.

## Anti-patterns

| Anti-pattern | Why it fails | Fix |
|---|---|---|
| `logging.basicConfig()` in a library | Hijacks the host's configuration | `getLogger(__name__)` only |
| `print()` in a service | No level, no structure, no destination | `logger` |
| An f-string in a log call | Built even when the level is off | `%s` arguments |
| Logging the same exception at every layer | Duplicate errors, inflated counts | Log once, where handled |
| Raw path or user id as a metric label | Cardinality explosion, Prometheus down | Route template; aggregate |
| `Gauge` for a counter | Reset/aggregation is wrong | `Counter` |
| Alert on CPU | Pages for a symptom nobody's users feel | Alert on the SLI |
| PII in trace attributes | Exported to a third party | IDs only |
| `Basic` logging config in every worker | Last import wins; levels differ per process | One configuration in the entry point |
