# Python Static Analysis and Types Reference

**Load this reference when:** choosing or configuring ruff, a type checker or pre-commit; adopting strict
typing in an untyped tree; deciding what belongs in a suppression; or proving that a type gate is
actually *blocking*. In Python the type gate is not a nicety on top of the tests — it is the first gate,
because the runtime has already forgotten the annotation by the time the test runs.

## Contents

- [Why the gate comes first](#why-the-gate-comes-first) · [Ruff](#ruff) · [Type checker choice](#type-checker-choice)
- [ty](#ty) · [pyright](#pyright) · [mypy](#mypy) · [Progressive adoption](#progressive-adoption)
- [Suppressions](#suppressions) · [Stubs and py.typed](#stubs-and-pytyped)
- [Performance](#performance) · [Pre-commit and CI](#pre-commit-and-ci) · [What types cannot catch](#what-types-cannot-catch)

## Why the gate comes first

A function that returns `int` in January and `Decimal` in March is a runtime bug that no unit test is
guaranteed to catch: the caller that adds the value still works, the serializer still works, and the
ledger is off by a rounding mode. The type checker sees the changed return type and every call site in
the same review. That is the entire argument for making it blocking rather than advisory.

| Failure | Caught by | Caught at |
|---|---|---|
| A function's return type changes | Type checker, at every call site | Review, before merge |
| An attribute is renamed | Type checker | Review |
| A `None` reaches a non-optional path | Type checker | Review |
| A payload violates its schema | Boundary validation (pydantic) | Request time |
| A query returns the wrong rows | Integration test on a real database | CI |
| A test asserts only that a mock was called | Mutation testing | Nightly |

Advisory type checking is not a gate: a repo with a thousand existing errors and a job that prints
them has no signal at all, and the count grows because nothing fails. The gate is a **non-increasing
error count**: either zero, or a recorded baseline that every change must not exceed.

## Ruff

One binary for linting, import sorting and formatting. The rule families below are the ones worth the
noise; `ANN` is deliberately absent because annotations are the type checker's job, not a second
linter's.

```toml
# pyproject.toml — requires ruff >= 0.17
[tool.ruff]
target-version = "py315"
line-length = 100
src = ["src", "tests"]

[tool.ruff.lint]
select = [
    "E", "W", "F", "I", "UP", "B", "BLE", "SIM", "C4", "PIE", "RET", "PERF", "FURB", "RUF",
    "S", "T10", "T20", "PTH", "DTZ", "LOG", "G", "EM", "TRY", "RSE", "SLOT", "INP", "ISC",
    "ICN", "TID", "PGH", "FIX", "ERA", "N", "A", "PL", "ASYNC", "PT", "TC", "FA", "TD",
]
ignore = [
    "TRY003",   # messages belong inline; a message catalogue is not this project's concern
    "PLR0913",  # many arguments: a dataclass or a deps object is a design call, not a lint error
    "PLR2004",  # a literal compared to a value: named constants are for meaning, not every int
    "COM812",   # conflicts with the formatter
    "ISC001",   # conflicts with the formatter
    "TD003",    # a TODO without an issue link is still a TODO
]

[tool.ruff.lint.per-file-ignores]
"tests/**" = ["S101", "SLF001"]          # asserts and private access are the point of a test
"migrations/versions/**" = ["E501"]      # generated migrations are not hand-wrapped
"scripts/**" = ["T201"]                  # a CLI reports to stdout: that is its output contract

[tool.ruff.lint.isort]
known-first-party = ["REPLACE-ME-PKG"]
```

| Command | Purpose |
|---|---|
| `ruff check .` | Report violations |
| `ruff check . --fix` | Apply safe fixes (rewrites code) |
| `ruff check --select S .` | Security rules on demand ([security.md](security.md)) |
| `ruff check --show-settings path.py` | Prove which config and which rules apply |
| `ruff format .` | Format (whitespace only) |
| `ruff format --check .` | Fail if anything would change — the CI gate |

Run `ruff check --fix` before `ruff format`: the first rewrites code, the second only moves whitespace,
so the reverse order leaves the file needing a second fix pass.

| Family | What it buys | Why it is on |
|---|---|---|
| `F`, `E`, `W`, `I` | Undefined names, unused imports, spacing, import order | The floor; a tree without these is not reviewed |
| `B`, `SIM`, `PL`, `RET` | Bugbear and Pylint's real findings: mutable defaults, shadowing, unreachable code | Catches what review misses |
| `S` | flake8-bandit sinks: `eval`, `pickle`, `shell=True`, hardcoded passwords | Cheap security baseline |
| `DTZ` | Naive `datetime` | The UTC rule, enforced |
| `BLE` | Blind `except Exception` | Forces the specific class |
| `TRY`, `EM`, `LOG`, `G` | Exception design, message interpolation, logging calls | Keeps the error contract honest |
| `PT` | pytest style: fixtures, raises, parametrize | One test vocabulary |
| `TC` | Imports used only in annotations | Keeps runtime import cost down |
| `TID`, `PGH`, `RUF` | Relative imports, blanket `noqa`/`type: ignore`, stale suppressions | The suppression budget |
| `T20`, `ERA` | `print`, commented-out code | A library does not print |

`ruff check --add-noqa` is an escape hatch for a legacy file, not a fix: every generated `# noqa`
suppresses all rules on that line until someone narrows it to `# noqa: E501`. `RUF100` will then
remove the ones that suppress nothing.

## Type checker choice

Four credible checkers, all usable in 2026. Pick **one blocking gate**; a second is an
arguing partner, not a checker.

| Checker | Strength | Cost | Choose when |
|---|---|---|---|
| **ty** (Astral, 1.0 since 2026-12) | Rust speed, incremental language server, built-in support for pydantic, Django, pytest and attrs; `--add-ignore`/`--fix` for adoption | Youngest 1.0 of the four; its stricter inference disagrees with mypy on some code | Starting fresh, or a large tree where full checks must finish in seconds |
| **pyright** | The most complete strict mode; excellent editor integration; `basedpyright` fork adds baselines and stricter defaults | Node runtime; strict mode needs many `report*` flags set deliberately | Teams already on VS Code, or needing the widest rule coverage |
| **mypy** | 2.x parallel checking (`--num-workers`, no longer experimental); the plugin ecosystem (django-stubs, pydantic, SQLAlchemy) `[MYPY]` | Slower than the Rust checkers even parallel; plugin behaviour is a second language | Django or SQLAlchemy heavy trees; existing `mypy` investment |
| **basedpyright** | pyright plus `reportAny`, `reportUnreachable`, baseline files and fewer implicit `Any`s | A fork: pin it, and expect a lag behind upstream | You want pyright's engine with a stricter floor and a baseline ratchet |

Rules that apply whichever you pick:

- The checker runs with the project's **real** environment (`uv run ty check`, `uv run pyright`), not
  a system interpreter; otherwise every third-party import is unresolved and the gate is noise.
- One `pythonVersion`/`python-version` = the project's **floor**, not the developer's machine: checking
  against the floor is what catches a 3.16-only API or a removed 3.9 spelling. The container, by
  contrast, runs the newest supported minor (see [shipping.md](shipping.md#container)).
- The checker fails CI. `continue-on-error: true`, `|| true`, and a `ty check || echo done` step are
  all the same mistake.
- Migrating checkers is a project, not a cleanup: the new one will report errors the old one did not
  (a 2026 migration report found 37 new findings on a tree `mypy --strict` called clean — the two
  checkers disagree on inference, not on the spec). Convert or suppress them deliberately, never by
  deleting the gate.

## ty

```toml
# pyproject.toml — requires ty >= 1.0
[tool.ty.environment]
python-version = "3.15"

[tool.ty.src]
include = ["src", "tests"]
exclude = ["migrations"]

[tool.ty.analysis]
# A generated module with no importable shape: typed as Any at the import, not per call site.
allowed-unresolved-imports = ["some_generated_module"]

[tool.ty]
# ty 1.4: record the existing diagnostics and fail only when the count rises.
baseline = "ty-baseline.json"
```

```console
ty check                          # the gate
ty check --update-baseline        # adopt on an existing tree: record today's errors once
ty check --output-format concise  # one line per diagnostic, for CI logs
ty check src/domain               # one package: the first slice of a progressive rollout
ty check --add-ignore             # generate # ty: ignore[rule] at existing errors (adoption only)
ty check --fix                    # apply the safe fixes
```

- Suppress with `# ty: ignore[invalid-argument-type]`; the code is mandatory, so a suppression that
  stops applying is visible and removable.
- ty **honours `type: ignore` by default** (`respect-type-ignore-comments = true`), so an existing
  mypy suppression keeps working during migration; `ty: ignore` is the native form, and turning the
  option off is how you force a clean conversion.
- ty's inference is more aggressive than mypy's: it infers `TypedDict` literals and conjoined
  protocols, so a `dict` that mypy accepted as `Any`-ish can now be rejected. Read the diagnostic
  before reaching for the ignore.
- `ty` ships an LSP; the editor shows the same diagnostics as CI, which is the point of one checker.
- The baseline is the ratchet in its cleanest form (`ty check --update-baseline`); it is in preview, so
  pin ty and regenerate it deliberately when the format changes.

**uv + ty integration (experimental, ty 1.4+ with uv 0.13.2+).** ty 1.0 shipped stable on
2026-12-01; ty 1.4 added a preview integration with uv. `uv check` prepares the project environment
and runs ty in one command, using the ty version recorded in `uv.lock`; in a workspace use
`uv check --package <name>` or `uv check --all-packages`, and for standalone PEP 723 scripts use
`uv check --script example.py`. Editors opt in with `ty.experimental.useUv` (or `TY_UV=scripts ty
check`). ty 1.4.0 requires uv ≥ 0.13.2 when the integration is enabled. Keep `uv run ty check` as the
stable blocking CI command until the team deliberately adopts the preview; `uv check` is useful when
you want one lock-pinned command for environment + type check.

## pyright

```toml
# pyproject.toml — requires pyright >= 1.1
[tool.pyright]
include = ["src", "tests"]
pythonVersion = "3.15"
typeCheckingMode = "strict"
reportUnnecessaryTypeIgnoreComment = true
reportMissingTypeStubs = false
reportPrivateImportUsage = true
reportUnusedImport = true
```

`strict` is a preset; these are the flags that change behaviour in a large tree:

| Setting | Effect | Decision |
|---|---|---|
| `reportMissingTypeStubs` | `true` fails on any untyped third-party import | Set `false` at first: annotate your wrappers, adopt stubs package by package |
| `reportUnnecessaryTypeIgnoreComment` | An ignore that suppresses nothing fails | Keep `true`: it retires suppressions when the upstream bug is fixed |
| `reportPrivateImportUsage` | Importing a non-`__all__` name from a package fails | Keep `true`; it is what makes `__all__` a real boundary |
| `reportUnusedCallResult` | Ignoring a return value fails | Useful for `-> None`-ish APIs; noisy for builders — decide per project |
| `strictListInference`, `strictDictionaryInference` | Empty containers infer `Unknown` instead of `Any` | Keep on; `Any` is the thing strict mode exists to remove |

`basedpyright` adds `--writebaseline` and `--baseline`: a JSON file of accepted errors that CI checks
against, so the count can only fall. ty 1.4 has the same mechanism (preview). Whichever checker you
choose, the ratchet is a file in the repository, not a promise in a document.

## mypy

```toml
# pyproject.toml — requires mypy >= 2.0
[tool.mypy]
python_version = "3.15"
strict = true
warn_unused_ignores = true
warn_redundant_casts = true
warn_unreachable = true
enable_error_code = ["redundant-expr", "truthy-bool", "ignore-without-code", "unused-awaitable"]
plugins = ["pydantic.mypy"]

[[tool.mypy.overrides]]
module = ["legacy.*"]
ignore_errors = true     # the ratchet: a module leaves this list when it is clean
```

```console
mypy --num-workers 8 .       # parallel from 2.0; 8 workers on a large tree is a real multiplier
mypy --output json . | jq length   # the baseline count CI compares against
```

- `strict = true` is a bundle: `disallow_untyped_defs`, `disallow_any_generics`,
  `disallow_incomplete_defs`, `check_untyped_defs`, `no_implicit_optional`, `warn_return_any` and
  friends. Enabling the bundle and then relaxing one flag is fine; enabling nothing is not.
- `ignore-without-code` forces `# type: ignore[arg-type]`; `warn_unused_ignores` retires it later.
- `plugins` are the reason to choose mypy on Django/SQLAlchemy: they teach the checker about the
  framework's dynamic attributes. A plugin that is not installed silently weakens the gate, so pin it
  in the dev group and run it in CI.
- For a library's public surface, `python -m mypy.stubtest <pkg>` compares the stubs to the runtime and
  finds the drift neither the checker nor the tests see.

## Progressive adoption

Each rung is a commit; skipping straight to rung 2 produces a diff nobody reviews and a gate somebody
disables. Rung 2 decides the outcome: without a ratchet, a tree at 400 errors stays at 400-plus-one
forever.

| Rung | Setting | Exit criterion |
|---|---|---|
| 0 | `ruff check` + `ruff format --check` | Style and bugbear findings at zero |
| 1 | Type checker on the new package only | New code is typed |
| 2 | Recorded error count; CI fails when it rises | Legacy drift stops |
| 3 | Whole `src/` included, baseline falling each sprint | The type model is real |
| 4 | `strict`/`--strict` everywhere, tests annotated | `Any` is gone from the interior |
| 5 | Unused suppressions fail the build | Suppressions cannot outlive their cause |

1. **Baseline.** Run the gate as-is, record the count (`mypy --output json | jq length`,
   `ty check --output-format concise | wc -l`, basedpyright `--writebaseline`). Commit the number.
2. **Stop the bleeding.** CI fails when the count rises. New code is checked strictly from this commit
   on; a module leaves `ignore_errors` only when it reaches zero.
3. **One package per change.** `ty check src/domain` or `mypy src/domain`; keep the baseline falling.
4. **Suppress with a code and a reason**, and delete the override in the same change that makes the
   module clean. An override that outlives its module is the sediment that blocks the next adoption.

## Suppressions

| Suppression | Valid when | Retired by |
|---|---|---|
| `# type: ignore[code]` | The checker is wrong, or a third-party stub is wrong | `warn_unused_ignores` / `reportUnnecessaryTypeIgnoreComment` |
| `# ty: ignore[rule]` | Same | ty reports unused ignores |
| `# pyright: ignore[rule]` | Same | `reportUnnecessaryTypeIgnoreComment` |
| `# noqa: CODE` | A deliberate, documented exception to a lint rule | `RUF100` |
| `cast(T, v)` | After a runtime check the checker cannot see | A narrower type or a boundary parse |
| `Any` in a signature | A third-party untyped object, confined to an adapter | A protocol wrapper |

Never a bare `# type: ignore` or `# noqa`: both disable everything on the line, including the error
introduced next week. `PGH003` and `RUF100` exist to make this mechanical.

Track the budget in CI: `rg -o "type: ignore" src | wc -l` must not rise. A number that is visible and
monotone is a gate; a number nobody prints is a rumour.

## Stubs and py.typed

- **Ship `py.typed`** (empty file) inside every distributed package, and verify it is in the wheel:
  `unzip -l dist/*.whl | grep py.typed`.
- **Publish types inline** for a modern package; a separate `-stubs` package is for retrofitting types
  to code you cannot edit.
- **Third-party stubs** come from `types-*` packages or from the library's own inline types. A missing
  stub is not a reason to weaken the gate: put the untyped call behind your own annotated wrapper.
- **`pyright --verifytypes <pkg>`** reports the fraction of the public surface that is typed; use it
  as a release check for an SDK. **`stubtest`** catches a stub that no longer matches the runtime.
- Overloads in stubs must cover the implementation: a `@overload` set that misses a case makes the
  checker accept a call that fails at runtime.

## Performance

| Checker | Full-check speed | Incremental |
|---|---|---|
| ty | Fastest on most projects in Astral's benchmarks; incremental by design | Editor diagnostics after an edit are sub-second on large trees |
| pyright | Fast for Python, Node startup per run | Good in the editor; `--threads` for a large CI run |
| mypy | Slowest single-threaded; `--num-workers` scales near-linearly | dmypy is a daemon, not a CI answer |

CI placement: the type check runs in its own job on every PR, in parallel with lint and tests, so a
type failure never hides a test failure. Cache the project environment (`uv sync --locked`), not the
checker's result — a cached "clean" that skips a changed file is worse than slow.

## Pre-commit and CI

- **Ruff in pre-commit**: it is fast and fix-what-changed is exactly the commit loop.
- **Type checker not in pre-commit**: it needs the whole project and the project environment; it runs
  in CI and in the editor. A commit hook that takes 30 s is a hook people bypass with `--no-verify`.
- **`pre-commit run --all-files` in CI**: the same config, so "it passed locally" means the same thing.

```yaml
# .pre-commit-config.yaml
repos:
  - repo: https://github.com/astral-sh/ruff-pre-commit
    rev: v0.17.7
    hooks:
      - id: ruff
        args: [--fix]
      - id: ruff-format
  - repo: https://github.com/pre-commit/pre-commit-hooks
    rev: v6.0.0
    hooks:
      - id: check-toml
      - id: check-yaml
      - id: end-of-file-fixer
      - id: trailing-whitespace
      - id: check-merge-conflict
```

Pin every `rev` to a released tag: a branch pin makes the build depend on whatever upstream contains
that day. `pre-commit autoupdate` belongs in its own commit.

## What types cannot catch

| Hole | Why | Cover with |
|---|---|---|
| A payload violates its schema | Annotations are erased | One runtime validation at the boundary |
| A query returns the wrong rows | SQL is a string to the checker | Integration test on the real engine |
| A `TypedDict` key is wrong at runtime | Only the key set is typed; values are not | Validation at the boundary |
| A dynamically built attribute | `setattr`, `__getattr__`, plugins | A protocol + a conformance test |
| A third-party `Any` spreads inward | The stub says `Any` | Annotated wrapper at the adapter |
| A serialization format drifts | Types do not describe the wire | Contract/property test |

The boundary validation and the integration test are not alternatives to the type gate; they cover the
holes the gate cannot see. See [testing.md](testing.md#risk-to-layer) for which layer owns which risk.
