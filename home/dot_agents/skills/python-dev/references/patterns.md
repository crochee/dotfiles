# Python Patterns Reference

**Load this reference when:** writing or reviewing Python source — the version floor of a feature,
typing depth, the choice between stdlib and a dependency, dataclasses, enums, pattern matching,
generators, context managers, decorators or paths. Every snippet parses as a complete module and
binds every name it uses.

## Contents

- [Version gates](#version-gates) · [Typing style](#typing-style) · [Typing depth](#typing-depth)
- [Containers](#containers) · [Enums and matching](#enums-and-matching) · [Stdlib before dependency](#stdlib-before-dependency)
- [Dataclasses](#dataclasses) · [Static vs runtime](#static-vs-runtime) · [Generators](#generators)
- [Context managers](#context-managers) · [Decorators](#decorators) · [Text and bytes](#text-and-bytes)
- [Paths](#paths) · [Anti-patterns](#anti-patterns)

## Version gates

Use a feature only when the project's `requires-python` admits it. The column states the floor; the
last column is the decision, not the feature list.

| Feature | Floor | PEP | Use when |
|---|---|---|---|
| `class Repo[T]:` / `type Alias = ...` / `def f[T](x: T)` | 3.12 | [695](https://peps.python.org/pep-0695/) | A generic is needed at all: the pre-3.12 `TypeVar` dance is now noise |
| `@typing.override` | 3.12 | [698](https://peps.python.org/pep-0698/) | Any method that overrides a base: the checker then catches a renamed parent method |
| `itertools.batched(items, n)` | 3.12 | — | Fixed-size chunks; replaces the `range(0, len(x), n)` slice loop |
| `TypeVar` defaults: `class Box[T = int]:` | 3.13 | [696](https://peps.python.org/pep-0696/) | A generic whose argument is usually implied, so callers may omit it |
| `copy.replace(obj, field=v)` | 3.13 | — | A modified copy of a frozen dataclass or named tuple, without re-listing every field |
| Free-threaded build (`python3.13t`) | 3.13, experimental; supported in 3.14 | [703](https://peps.python.org/pep-0703/), [779](https://peps.python.org/pep-0779/) | Only after every C extension has a free-threaded wheel; see [async-and-concurrency.md](async-and-concurrency.md#free-threading) |
| Deferred annotations (no `from __future__`) | 3.14 | [649](https://peps.python.org/pep-0649/) | Forward references and cheaper imports; string annotations become unnecessary |
| Template strings: `t"Hi {name}"` | 3.14 | [750](https://peps.python.org/pep-0750/) | A library that must see the template and its values separately (SQL, HTML, i18n) |
| `map(f, a, b, strict=True)` | 3.14 | — | Zipping inputs of assumed equal length; the mismatch then raises instead of truncating |
| `lazy import json` / `lazy from x import y` | 3.15 | [810](https://peps.python.org/pep-0810/) | CLI startup dominated by imports that most invocations never use |
| `frozendict` | 3.15 | [814](https://peps.python.org/pep-0814/) | A hashable, immutable mapping as a default argument or a cache key |
| `sentinel` | 3.15 | [661](https://peps.python.org/pep-0661/) | A distinguishable "not provided" default, replacing a module-level `object()` |
| `TypedDict(closed=True, extra_items=...)` | 3.15 | [728](https://peps.python.org/pep-0728/) | A wire format that must reject unknown keys at the type level |
| UTF-8 as the default encoding | 3.15 | [686](https://peps.python.org/pep-0686/) | Still pass `encoding="utf-8"` explicitly: the file must read correctly on 3.14 too |
| `profiling.sampling` | 3.15 | [799](https://peps.python.org/pep-0799/) | A statistical profile of a running process, in the standard library |

## Typing style

One style per project: PEP 604 unions, PEP 585 builtin generics, `collections.abc` for the abstract
collection types. `typing.Optional`, `typing.Union`, `typing.List` and `typing.Callable` are the
pre-3.10 spellings of the same things and must not appear in new code.

```python
# requires-python >= 3.11
from collections.abc import Callable, Iterable, Mapping, Sequence
from dataclasses import dataclass


@dataclass(frozen=True, slots=True)
class User:
    id: str
    email: str


def find_user(user_id: str, users: Sequence[User]) -> User | None:
    """Return the user with `user_id`, or None when there is no such user."""
    for user in users:
        if user.id == user_id:
            return user
    return None


def count_by_domain(users: Iterable[User], key: Callable[[User], str]) -> Mapping[str, int]:
    """Count users per email domain, computed through a caller-supplied projection."""
    counts: dict[str, int] = {}
    for user in users:
        domain = key(user).split("@", 1)[-1]
        counts[domain] = counts.get(domain, 0) + 1
    return counts
```

Annotate every public signature including `-> None`; annotate locals only where inference is
ambiguous. A mixed file (one `Optional`, one `X | None`) is a defect: the project has one spelling.

`Sequence` not `list` on a parameter that only reads; `Mapping` not `dict` on one that only looks up;
`Iterable` when it consumes once. The abstract type documents the contract and accepts more callers.

## Typing depth

The constructs below are what a strict checker needs to accept real code without `Any`. Each one has a
condition for use and a cost for misuse.

| Construct | Use when | Cost / rule |
|---|---|---|
| `Protocol` | A consumer needs a shape, not a base class (a repository, a clock, a client) | Structural: an unrelated class with a matching method passes silently. `@runtime_checkable` only adds `isinstance` for method presence, not signatures |
| `TypeVar` | A relationship between parameter and return types (`def first(xs: list[T]) -> T`) | Bound it (`T: str | bytes`) or the body can only call `object` methods |
| `ParamSpec` | A decorator that must preserve the wrapped signature | Requires the wrapper to be annotated `P.args` / `P.kwargs`; a plain `Callable[..., T]` erases the signature |
| `@overload` | The return type depends on the argument type or value | Two or more stubs plus one implementation whose parameters are the union; the implementation is not checked against the stubs |
| `TypedDict` + `Required`/`NotRequired` | A JSON-shaped dict with known keys | Only the keys are typed at runtime; values still need validation at the boundary |
| `Literal["a", "b"]` | A closed set of string values | Exhaustiveness is checked only inside `match`/`if` chains that the checker can see |
| `Self` | A method returning the same type as the receiver (fluent builders, `from_dict`) | Not a substitute for a protocol: subclasses must be constructible the same way |
| `Final` | A module-level constant or a field that must not be reassigned | Reassignment is a *checker* error, not a runtime one; do not rely on it for safety |
| `TypeIs[T]` | A predicate that narrows a value the checker cannot narrow (`def is_str(x: object) -> TypeIs[str]`) | Stronger than `TypeGuard`: it narrows both branches, so the false branch is `object` minus `str` |
| `assert_never(x)` | The final branch of an exhaustive `match` over an enum or union | Turns "a new variant was added" into a type error inside the function that forgot it |
| `cast(T, v)` | Only after a runtime check that the checker cannot see | Never a fix for a real mismatch: it silences the check and moves the failure to production |
| `if TYPE_CHECKING:` + string annotations | Breaking an import cycle for annotations only | The imported name does not exist at runtime: never use it in `isinstance`, a decorator or a default |

```python
# requires-python >= 3.13 — `TypeIs` is 3.13, the rest is 3.12
from collections.abc import Callable
from typing import ParamSpec, Protocol, TypeIs, assert_never, override


class Clock(Protocol):
    """A shape, not a base class: any object with `now()` satisfies it."""

    def now(self) -> float: ...


P = ParamSpec("P")


def logged(func: Callable[P, float]) -> Callable[P, float]:
    """ParamSpec keeps the decorated signature intact."""

    def wrapper(*args: P.args, **kwargs: P.kwargs) -> float:
        return func(*args, **kwargs)

    return wrapper


class Repo[T]:
    """PEP 695 generic: the 3.12 syntax, no TypeVar declaration above."""

    def __init__(self, items: list[T]) -> None:
        self._items = list(items)

    def first(self) -> T | None:
        return self._items[0] if self._items else None


class ListRepo[T](Repo[T]):
    @override
    def first(self) -> T | None:
        """`@override` makes a renamed base method a type error."""
        return super().first()


def is_int(value: object) -> TypeIs[int]:
    """Narrow both branches: the else branch is `object` minus `int`."""
    return isinstance(value, int)


def classify(value: int | str) -> str:
    match value:
        case int():
            return "int"
        case str():
            return "str"
        case _ as unreachable:
            assert_never(unreachable)
```

`Any` is a budget, not a policy: every `Any` in a public signature needs a reason (a third-party
object with no stubs, a JSON value before validation) and belongs at the boundary, not in a use case.

## Containers

Pick the container by the operation, not by habit.

| Need | Type | Note |
|---|---|---|
| Ordered sequence, append at the end | `list` | `append`/`pop` are O(1) at the end, O(n) at the front |
| Membership test, dedupe | `set` / `frozenset` | Requires hashable elements; `frozenset` is the immutable form for keys and defaults |
| Key lookup preserving insertion order | `dict` | Built-in order is guaranteed; no `OrderedDict` needed |
| Counting | `collections.Counter` | `most_common(n)`; missing keys read as 0 |
| Grouping | `collections.defaultdict(list)` | `dict.setdefault` is the alternative when the factory is not reusable |
| FIFO / LIFO | `collections.deque` | `popleft()` is O(1); a list's `pop(0)` is O(n) |
| Top-k stream | `heapq` | `nsmallest(k, it)` beats sorting an unbounded stream |
| Immutable record | `NamedTuple` or frozen dataclass | Tuple form is unpackable and comparable; dataclass is clearer |
| Fixed-shape vector | `array` / numpy | Only when numeric volume justifies the dependency |

Comprehensions are for building a value, not for side effects: a loop with `append` inside a
comprehension is a loop that lost its statement. Nested comprehensions beyond two clauses become a
function with a name.

## Enums and matching

`enum.StrEnum` (3.11+) is the type for a closed set of strings that crosses a boundary: it serialises
as its value, compares to `str`, and gives the checker a literal set to narrow.

```python
# requires-python >= 3.12
from enum import StrEnum, auto
from typing import assert_never


class Status(StrEnum):
    PENDING = auto()
    PAID = auto()
    REFUNDED = auto()


def describe(status: Status) -> str:
    """Exhaustive: adding a member makes this function a type error."""
    match status:
        case Status.PENDING:
            return "awaiting payment"
        case Status.PAID:
            return "settled"
        case Status.REFUNDED:
            return "money returned"
        case _ as unreachable:
            assert_never(unreachable)
```

- A `str` constant module (`class Status: PENDING = "pending"`) loses exhaustiveness: `assert_never`
  has nothing to narrow.
- `auto()` derives the value from the member name; an explicit value is right when it is a wire format
  (`PENDING = "pending"`) and the name must stay free to change.
- Never compare an enum to its raw string in new code: accept the enum at the boundary, convert once.

## Stdlib before dependency

A dependency is a maintenance contract with a stranger. Reach for the standard library first, and
justify each import that is not. This is the table the review asks about.

| Need | Stdlib default | Add a dependency when |
|---|---|---|
| CLI parsing | `argparse` | Subcommands, shells and generated help outgrow it → `typer`/`click` |
| HTTP client | `urllib.request` | Retries, connection pooling, HTTP/2, typed responses → `httpx` |
| HTTP server | `http.server` (never in production) | Always → FastAPI/Starlette/Django, see [services.md](services.md) |
| JSON | `json` | Speed or strict types → `orjson`/`msgspec`; measured first |
| TOML | `tomllib` (read-only, 3.11+) | Writing TOML → `tomli-w` |
| Data validation | explicit `isinstance`/`ValueError` | Nested payloads with many fields → pydantic |
| Dataclasses (frozen, slots) | `dataclasses` | Validators/converters → pydantic; slots+defaults edge cases → `attrs` |
| Retry/backoff | a `for` loop with `time.sleep` | Many call sites with per-service policy → `tenacity` |
| Scheduling | `asyncio` loops / cron | Distributed, persistent jobs → a queue |
| Logging | `logging` | Structured JSON with context binding → `structlog` (see [observability.md](observability.md)) |
| Testing | `unittest` | Always → `pytest` (see [testing.md](testing.md)) |

The reverse rule matters as much: a dependency the standard library has replaced should be removed.
`pytz` → `zoneinfo`, `requests` in async code → `httpx`, `toml`/`tomli` on 3.11+ → `tomllib`,
`pkg_resources` → `importlib.metadata`, `distutils` → `sysconfig`.

## Dataclasses

A dataclass is the default container for internal records. Three flags matter, and one interacts:

| Flag | Effect | Cost |
|---|---|---|
| `frozen=True` | The instance cannot be mutated after construction | With `eq=True` (default) it also gets `__hash__`; the non-frozen default is unhashable |
| `slots=True` | No per-instance `__dict__` | Breaks `functools.cached_property` and any attribute not declared on the class |
| `kw_only=True` | Fields only by keyword | No positional construction; removes a class of argument-order bugs |

```python
# requires-python >= 3.11
from dataclasses import dataclass, field
from datetime import UTC, datetime


@dataclass(frozen=True, slots=True, kw_only=True)
class Account:
    id: str
    email: str
    created_at: datetime = field(default_factory=lambda: datetime.now(UTC))
    tags: tuple[str, ...] = ()

    def __post_init__(self) -> None:
        if "@" not in self.email:
            raise ValueError(f"invalid email: {self.email!r}")


if __name__ == "__main__":
    account = Account(id="u1", email="a@b.test")
    assert account.created_at.tzinfo is not None
```

`default_factory` (not `default=`) is required for any call-time or mutable value: `default=now()`
freezes one timestamp at class-definition time. `datetime.now(UTC)` is the 3.11+ form; on 3.10 and
earlier it is `datetime.now(timezone.utc)`, and the project's floor decides which spelling appears.
`slots=True` plus `functools.cached_property` raises `TypeError` on the first attribute access (there is
no `__dict__` to cache into) — pick one.

**Dataclass vs pydantic vs attrs.** Dataclass for values built inside the process from already-typed
data. Pydantic for values built from *outside*: it validates, coerces and reports every field error at
once (see [architecture-and-errors.md](architecture-and-errors.md#boundary-mapping)). `attrs` only
when its converters, validators or `slots` + inheritance semantics are already the project standard —
two record libraries in one tree is one too many.

## Static vs runtime

Annotations are erased at runtime, so they validate nothing. Values from outside the process are
validated once at the edge, converted to a frozen dataclass, and typed statically inside.

```python
# requires-python >= 3.11, pydantic >= 2.14
from pydantic import BaseModel, ConfigDict, Field


class CreateUserRequest(BaseModel):
    """The only place an untrusted payload is trusted."""

    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    email: str = Field(pattern=r"^[^@\s]+@[^@\s]+\.[^@\s]+$")
    display_name: str = Field(min_length=1, max_length=120)


if __name__ == "__main__":
    body = {"email": "a@b.test", "display_name": "Ada"}
    assert CreateUserRequest.model_validate(body).display_name == "Ada"
```

`extra="forbid"` turns a client typo into a 422 instead of a silently dropped field. Where the model
becomes a domain object is a layering question: see
[architecture-and-errors.md](architecture-and-errors.md#boundary-mapping).

## Generators

A generator is lazy: it holds one item, and laziness only pays when the consumer pulls one at a time.

```python
# requires-python >= 3.11
import tempfile
from collections.abc import Iterator
from itertools import islice
from pathlib import Path


def read_lines(path: Path) -> Iterator[str]:
    """Stream a file without loading it: constant memory for any size."""
    with path.open(encoding="utf-8") as handle:
        for line in handle:
            yield line.rstrip("\n")


def take(path: Path, limit: int) -> list[str]:
    """`islice` stops the generator early; the rest of the file is never read."""
    return list(islice(read_lines(path), limit))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        sample = Path(folder) / "lines.txt"
        sample.write_text("a\nb\nc\n", encoding="utf-8")
        assert take(sample, 2) == ["a", "b"]
```

`sum(x * x for x in range(10**6))` allocates nothing, but it consumes the generator completely — it is
not the lazy pattern it looks like. A generator is single-use: passing one to two consumers silently
gives the second an empty iterator. Append `list` to the name (`read_lines` vs `lines`) or return a
list when it will be traversed twice.

## Context managers

Setup before `yield`, teardown after it, and a `try/finally` so teardown survives an exception in the
body. `contextlib.contextmanager` turns a generator into one.

```python
# requires-python >= 3.11
import time
from collections.abc import Iterator
from contextlib import contextmanager


@contextmanager
def timed(label: str) -> Iterator[None]:
    """Report elapsed time even when the block raises."""
    start = time.perf_counter()
    try:
        yield
    finally:
        print(f"{label} took {time.perf_counter() - start:.4f}s")
```

For a class-based manager, `__exit__` returning `True` swallows the exception — return `False` unless
suppression is the documented contract. `contextlib.ExitStack` is the tool for a dynamic number of
resources: register each one and let a single `with` exit them in reverse order.

## Decorators

`functools.wraps` copies `__name__`, `__doc__` and `__wrapped__`, so the decorated function still
describes itself to `help()`, loggers and tracebacks. A decorator that changes the signature needs
`ParamSpec` (see [Typing depth](#typing-depth)).

```python
# requires-python >= 3.12 — `def f[**P, R]` is PEP 695 syntax
import functools
import time
from collections.abc import Callable


def timed[**P, R](func: Callable[P, R]) -> Callable[P, R]:
    """Measure one call; the 3.12 syntax preserves the signature exactly."""

    @functools.wraps(func)
    def wrapper(*args: P.args, **kwargs: P.kwargs) -> R:
        start = time.perf_counter()
        try:
            return func(*args, **kwargs)
        finally:
            print(f"{func.__name__} took {time.perf_counter() - start:.4f}s")

    return wrapper
```

A decorator that takes arguments needs one more layer; annotate it as
`Callable[[P], R] -> Callable[[Callable[P, R]], Callable[P, R]]` and return the inner decorator.
Registration decorators (`@register`) are a design smell only when the registry is module-level
mutable state.

## Text and bytes

`str` is Unicode code points; `bytes` is raw. A boundary converts once: decode on the way in, encode on
the way out, and never mix the two in one variable. `errors="replace"` is a decision to lose data —
use it only where a replacement character is acceptable, and log the fact.

```python
# requires-python >= 3.11
import unicodedata


def normalize_header(raw: bytes) -> str:
    """Decode at the edge, normalise once, return text for the interior."""
    text = raw.decode("utf-8", errors="strict")
    return unicodedata.normalize("NFC", text).strip()
```

`len(s)` counts code points, not grapheme clusters: an emoji family is one glyph and several code
points. For display width use `wcwidth`; for collation use `locale.strxfrm` or ICU via
`pyicu` — a `sorted()` of names is wrong in German and Swedish.

## Paths

Use `pathlib`, not string concatenation: `Path` composes with `/` and carries the filesystem
operations. Always pass `encoding=`: the default is the platform's locale encoding, which differs
between a laptop and a container.

```python
# requires-python >= 3.11
import tempfile
from pathlib import Path

with tempfile.TemporaryDirectory() as tmp:
    config = Path(tmp) / "app" / "settings.toml"
    config.parent.mkdir(parents=True, exist_ok=True)
    config.write_text("[app]\nname = 'demo'\n", encoding="utf-8")
    assert config.read_text(encoding="utf-8").startswith("[app]")
```

- `Path.resolve()` before comparing or serving a user-supplied path; `is_relative_to(root)` is the
  containment check (3.9+). A `startswith` on a string is a traversal bug (`/data/../etc`).
- `Path.open("w")` truncates; `"x"` fails if it exists — use it for lock files and one-time writes.
- `glob("**/*.py")` walks the tree; `rglob` and `iterdir` have different filtering rules. Prefer
  `Path.walk()` (3.12+) when pruning directories.

## Anti-patterns

Anything a linter catches is not a review finding — `B006` (mutable default), `E711` (`== None`),
`F403` (star import), `E722` (bare `except`), `DTZ` (naive datetime), `T20` (`print`). Run ruff. What
remains is semantic, and a reviewer must see it:

| Anti-pattern | Why it fails | Fix |
|---|---|---|
| `except Exception` that neither translates nor re-raises | Every bug becomes a business failure; the traceback is gone | Catch the specific class; translate at the boundary with `from exc` |
| `.result()` after `asyncio.TaskGroup` | The group already awaited the tasks; the call re-raises or blocks pointlessly | Collect inside the worker |
| Blocking call inside `async def` | Stalls every coroutine on the loop | `await asyncio.to_thread(...)` |
| Import-time work (env read, connection, thread, `logging.basicConfig`) | Import order becomes behaviour; tests cannot isolate it | Move to `main()` / the composition root |
| Unvalidated boundary value typed as if validated | `dict[str, Any]` flows in and every downstream annotation is a lie | One runtime validation at the edge, then a typed object |
| `field(default=datetime.now(UTC))` | Evaluated once, at class-definition time | `default_factory=lambda: ...` |
| Upper bound on a published library's dependency | Forces your consumer's resolver to downgrade; breaks co-installation | Lower bound only; the app pins |
| `cast()` over a real mismatch | Silences the checker, moves the failure to production | Fix the type or validate at the boundary |
| A generator passed to two consumers | The second gets an empty iterator | Return a list, or name it `iter_*` and consume once |
| `str` built by `+=` in a loop | Quadratic copying | `"".join(parts)` |
