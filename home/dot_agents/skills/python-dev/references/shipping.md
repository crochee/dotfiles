# Python Shipping Reference

**Load this reference when:** writing `pyproject.toml`, setting up a uv workspace that ships an SDK and an
app, deciding what the lockfile carries, building or publishing, wiring CI, building a container, or
rolling out a migration. Delivery is the part a reviewer cannot fix in review.

## Contents

- [pyproject.toml](#pyprojecttoml) · [Build backend](#build-backend) · [uv workflow](#uv-workflow) · [uv workspaces](#uv-workspaces)
- [Lock policy](#lock-policy) · [Versioning and release](#versioning-and-release) · [Native wheels](#native-wheels)
- [CI](#ci) · [Container](#container) · [Kubernetes](#kubernetes) · [Rollout](#rollout)
- [Supply chain](#supply-chain) · [Production checklist](#production-checklist)

## pyproject.toml

```toml
# pyproject.toml — requires uv_build >= 0.13.7 (or hatchling >= 1.33)
[build-system]
requires = ["uv_build>=0.13.7,<0.14"]
build-backend = "uv_build"

[project]
name = "REPLACE-ME-PKG"
version = "0.1.0"
description = "REPLACE-ME-DESC"
readme = "README.md"
requires-python = ">=3.15"
license = "MIT"                      # PEP 639 SPDX expression, not a {text = ...} table
license-files = ["LICENSE"]
dependencies = ["pydantic>=2.14,<3"]

[project.scripts]
REPLACE-ME-PKG = "REPLACE-ME-PKG.cli:main"

[dependency-groups]                  # PEP 735: development-only, never installed by a consumer
dev = [
    "pytest>=9.2,<10",
    "pytest-asyncio>=1.4,<2",
    "pytest-cov>=7.1,<8",
    "hypothesis>=6.170,<7",
    "ruff>=0.17,<1",
    "ty>=1.0,<2",
]

[tool.uv.build-backend]
module-name = "REPLACE-ME-PKG"
```

- `license` is an SPDX string with `license-files` alongside it (PEP 639). `[PEP639]` The old
  `license = {text = "MIT"}` table is deprecated and rejected by newer backends.
- `[project.scripts]` is the only supported way to ship a command: an entry point installs a console
  script, a `__main__.py` only supports `python -m`.
- `src/<pkg>/py.typed` (empty) must be inside the package; both backends include it in the wheel.
- `[project.optional-dependencies]` are published extras (`pip install pkg[redis]`); `[dependency-groups]`
  are never visible to a consumer. `[PEP735]`
- `requires-python` is the floor, not the dev version: the CI matrix and the base image derive from it.

## Build backend

| Backend | Use when | Note |
|---|---|---|
| `uv_build` | A new `src/`-layout package | Fast, zero-config for the common layout; version moves with uv |
| `hatchling` | Needs a plugin, a custom include, or dynamic versioning | The mature default |
| `setuptools` | An existing project, or `ext_modules` | Config leaks into `setup.py`; still correct |
| `maturin` | A Rust extension via PyO3 | Builds the wheel and the ABI tags |

The wheel's `Requires-Dist` comes from `pyproject.toml`; the lockfile is never consulted by a consumer's resolver.

## uv workflow

```bash
uv init --package mypkg        # pyproject.toml + src/mypkg/ + a console script
uv add "httpx>=0.28,<1"        # runtime dependency: pyproject.toml + uv.lock
uv add --dev "pytest>=9.2,<10" # the dev group
uv lock                        # re-resolve uv.lock from pyproject.toml
uv sync --locked               # install exactly the lock, failing if it is stale
uv run pytest -q               # run inside the project environment
uv build                       # dist/*.whl and dist/*.tar.gz
```

| Flag | Resolves | Fails when the lock is stale | Use for |
|---|---|---|---|
| `uv sync` | Yes, updates `uv.lock` | No | Local development |
| `uv sync --locked` | No | **Yes** | CI: a forgotten `uv lock` is an error, not a silent drift |
| `uv sync --frozen` | No | No | Containers: install the shipped lock, whatever the manifest says |

`uv pip install --system` is a different model — it writes into the active interpreter's
`site-packages` — and belongs only in a system-wide tool image. A project is installed with `uv sync`
into its own `.venv`.

## uv workspaces

One repository ships two artifacts (see [architecture-and-errors.md](architecture-and-errors.md#sdk-and-app)):
the SDK others install, and the app you deploy. A uv workspace gives them one lockfile, one resolution,
and independent wheels.

```toml
# pyproject.toml — the workspace root; it is not a package
[tool.uv.workspace]
members = ["packages/sdk", "packages/app"]

[tool.uv]
package = false          # the root has no build backend: it only holds the lock and dev tools
```

```toml
# packages/app/pyproject.toml
[project]
name = "myapp"
requires-python = ">=3.15"
dependencies = ["mysdk>=0.3,<1"]     # the one legitimate upper bound: pin the SDK's major
```

```toml
# packages/sdk/pyproject.toml — the published library
[project]
name = "mysdk"
requires-python = ">=3.15"
dependencies = ["pydantic>=2.14"]    # lower bound only
```

```bash
uv sync --locked --package myapp       # one member's environment
uv run --package mysdk pytest -q       # run inside that member
uv build --package mysdk               # one wheel; --all-packages builds every member
uv publish --package mysdk dist/*      # publish the SDK only
```

Only the SDK is published; the app ships as an image. `uv build` without `--package` in a workspace
builds the root, which here has no package — the flag is not optional.

## Lock policy

- **Commit `uv.lock` in both cases.** It makes CI reproducible and makes a dependency change reviewable
  as a diff. A library still commits it: the lock is for *its* CI, never for its consumers.
- **The published metadata comes only from `pyproject.toml`.** A wheel's `Requires-Dist` is generated
  from `dependencies`; the lockfile is not consulted by a consumer's resolver.
- **Library dependencies carry lower bounds only** (`pydantic>=2.14`). An upper bound in a published
  library forces every consumer to satisfy it, and one strict transitive pin can block a whole
  ecosystem upgrade.
- **Application dependencies carry bounds** (`httpx>=0.28,<1`) plus the lock, because the app is the one
  that must stay installable tomorrow. An internal dependency (`mysdk>=0.3,<1`) is the exception: the app
  pins the SDK's major, which is how a breaking SDK release stays out of production until the app is ready.
- **`uv lock --exclude-newer <date>`** freezes the resolution window for a CI image build: a package
  published minutes ago is a supply-chain risk, not an upgrade.
- **`uv export --format requirements-txt --no-emit-project`** plus `--require-hashes` is the form for a
  production install that wants byte pinning.
- **A lock conflict is resolved by re-locking**, never by hand-merging `uv.lock`: run `uv lock`, commit
  the regenerated file, and read the diff. Hand-merged lock entries are a resolver state no tool
  produced.

## Versioning and release

- **One source of truth**: a literal `version` in `pyproject.toml` bumped by the release commit, or
  `hatch-vcs` deriving it from the git tag. Two sources disagree eventually.
- **`importlib.metadata.version("mysdk")`** at runtime; a hardcoded `__version__` drifts.
- **Semver for the SDK**: an added `__all__` name is a minor, a removed name or a changed error `code`
  is a major. The app pins the SDK's major, which is what makes a breaking release safe.
- **Deprecation**: `warnings.warn(DeprecationWarning, stacklevel=2)` for one minor, removal at the next
  major. `DeprecationWarning` is hidden by default outside `__main__` — that is correct for a library;
  the changelog is the announcement.

```bash
uv build --all-packages
uvx twine check dist/*                       # metadata renders and validates
uv run python -c "import zipfile,glob; print(zipfile.ZipFile(glob.glob('dist/*.whl')[0]).namelist())"
uv publish --trusted-publishing always      # OIDC from CI; no token in the repo
```

`py.typed` must appear in that `namelist()`; without it the package is untyped for every consumer.
`twine check` is the cheapest way to catch a README that breaks the PyPI render. Trusted publishing
exchanges the CI job's OIDC identity for a short-lived upload token, so no long-lived secret exists to
leak; `--trusted-publishing always` fails rather than silently falling back to a token.

**Test the artefact, not the tree**: in a clean container, `uv pip install dist/*.whl` and run the
console script and the import smoke test. A wheel that misses a package or a data file passes every
in-tree test.

## Native wheels

| Approach | Tag | Build |
|---|---|---|
| Pure Python | `py3-none-any` | One wheel, every platform |
| PyO3 / Rust extension | `abi3` (`cp38-abi3`) where possible | `maturin build --release`, one wheel per OS/arch |
| C extension | `cp315-cp315-<platform>` per version | `cibuildwheel` matrix (manylinux, musllinux, macOS, Windows) |
| `mypyc` | version-specific | Compile in the release job, not at install |

- Prefer `abi3`: one wheel per platform instead of one per Python minor.
- `cibuildwheel` in CI builds the matrix; a missing platform is a `pip install` that compiles from
  source, which fails on a machine without a toolchain.
- A wheel that links `libssl` dynamically breaks on a different distro; audit the `auditwheel` output.

## CI

```yaml
# .github/workflows/ci.yml
name: ci
on:
  push: { branches: [main] }
  pull_request:

permissions:
  contents: read

jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: astral-sh/setup-uv@v10.4.2
        with: { enable-cache: true, cache-dependency-glob: uv.lock }
      - run: uv sync --locked --all-packages
      - run: uv run ruff check .
      - run: uv run ruff format --check .
  type:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: astral-sh/setup-uv@v10.4.2
        with: { enable-cache: true, cache-dependency-glob: uv.lock }
      - run: uv sync --locked --all-packages
      - run: uv run ty check
  test:
    runs-on: ubuntu-latest
    strategy:
      matrix: { python: ["3.15"] }      # a published library adds the oldest supported minor
    steps:
      - uses: actions/checkout@v7
      - uses: astral-sh/setup-uv@v10.4.2
        with: { enable-cache: true, cache-dependency-glob: uv.lock }
      - run: uv sync --locked --all-packages
      - run: uv run pytest -q -m "not integration and not e2e" --cov --cov-report=term-missing
      - run: uv build --all-packages
  audit:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: astral-sh/setup-uv@v10.4.2
        with: { enable-cache: true, cache-dependency-glob: uv.lock }
      - run: uv sync --locked --all-packages
      - run: uv audit
```

- `setup-uv` publishes immutable release tags, not a floating `@v10`; pin the exact release and bump it
  deliberately. `enable-cache` keys on `uv.lock`, so a dependency change is the only cache bust.
- Four jobs run in parallel, each starting from `uv sync --locked`, so a lint failure never hides a test
  failure and a type failure never hides an audit failure.
- Add a fifth job for integration tests with service containers — see
  [testing.md](testing.md#ci-tiers).
- The nightly job adds the exhaustive Hypothesis profile, the mutation run and the E2E suite; it does
  not block a merge, and its failures are triaged the next morning.

## Container

```dockerfile
# syntax=docker/dockerfile:1
FROM python:3.15-slim AS builder
COPY --from=ghcr.io/astral-sh/uv:0.13.14 /uv /uvx /bin/

ENV UV_COMPILE_BYTECODE=1 UV_LINK_MODE=copy UV_PYTHON_DOWNLOADS=never
WORKDIR /app

COPY pyproject.toml uv.lock ./
COPY packages/sdk/pyproject.toml packages/sdk/
COPY packages/app/pyproject.toml packages/app/
RUN --mount=type=cache,target=/root/.cache/uv uv sync --frozen --no-dev --no-install-workspace

COPY packages/ packages/
COPY README.md LICENSE ./
RUN --mount=type=cache,target=/root/.cache/uv uv sync --frozen --no-dev --no-editable

FROM python:3.15-slim AS runtime
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 PATH="/app/.venv/bin:$PATH"
WORKDIR /app
RUN useradd --create-home --uid 10001 appuser
COPY --from=builder --chown=appuser:appuser /app/.venv /app/.venv
USER appuser
CMD ["myapp"]
```

Why each line:

- `COPY --from=ghcr.io/astral-sh/uv:0.13.14` pins uv exactly and keeps it out of the runtime image.
  Manifest copies come before source, so the dependency layer is cached until a `pyproject.toml` or
  `uv.lock` changes; `--no-install-workspace` installs dependencies but no member, so the source is not
  needed yet.
- `--no-editable` installs the app into the venv as a snapshot, so the runtime stage needs no source tree
  and no build backend. `WORKDIR /app` is set in both stages because console scripts in `.venv/bin` carry
  the absolute path `/app/.venv/bin/python`.
- The base image minor is the **newest** version in the support matrix (for a library whose floor is
  3.10, the image is 3.15), and no tag is ever `latest`; the type checker, by contrast, targets the
  floor. The non-root user is created in the runtime stage only, since a builder-stage user does not
  exist here.
- `PYTHONUNBUFFERED=1` keeps container logs immediate; `PYTHONDONTWRITEBYTECODE=1` avoids writing
  `__pycache__` into a read-only layer.
- **Distroless** (`gcr.io/distroless/python3-debian12`) removes the shell and the package manager; it
  also removes `pip`, so the venv must be complete before the copy. Use it when the threat model values
  a smaller attack surface over debuggability.

## Kubernetes

| Setting | Value | Why |
|---|---|---|
| `readinessProbe` → `/readyz` | period 5 s, failure 3 | Remove a pod from the endpoints while its dependency is down |
| `livenessProbe` → `/livez` | period 10 s, failure 6 | Restart only a wedged process, never on a database incident |
| `startupProbe` | The app's real startup bound | A slow import must not be killed by liveness |
| `terminationGracePeriodSeconds` | > the server's graceful timeout | The drain has time to finish |
| `preStop` sleep | 5–10 s | The endpoint removal must reach the proxy before the process stops |
| `resources.requests` | Measured RSS + headroom | Scheduling and the OOM killer use these, not your hopes |
| `runAsNonRoot`, `readOnlyRootFilesystem` | true | A compromised process cannot write its own code |
| `PYTHONMALLOC` | default | `debug` is for a leak hunt, not production |

The server's shutdown sequence and the probe semantics are in [services.md](services.md#health-and-shutdown);
the orchestrator's grace period must exceed the server's drain time, and the migration step runs as its
own Job, before the rollout.

## Rollout

1. **Migrate first, forward-compatible** (expand): the old and new versions both run against the new
   schema. A migration that is not backward-compatible is a deploy failure, not a migration failure.
2. **Canary** 5–10% of traffic, watch the error rate and p95 for one deployment interval, then widen.
3. **Feature-flag** the behaviour change; the deploy is not the release.
4. **Rollback is an image tag** — the previous image plus the already-forward-compatible schema. A
   rollback that needs a `downgrade` migration is a rollout plan that assumed it would not be needed.
5. **Contract** in a later release, after every old pod is gone.

A blue-green deploy with one database is two versions against one schema: the expand/contract rules
apply to it exactly as they do to a rolling update.

## Supply chain

```bash
uv audit
uvx deptry .                                     # declared-but-unused, used-but-undeclared
uv export --no-dev --no-emit-project --format requirements-txt > requirements.txt
uvx pip-audit --strict -r requirements.txt
```

`--no-emit-project` keeps the local project out of the export, which `pip-audit` cannot resolve; `--strict`
fails the job on a resolution error. `uv audit` reads the lock and also flags packages with an "adverse"
status (deprecated, quarantined); `UV_MALWARE_CHECK` enables the malware check where the index supports
it. See [security.md](security.md#supply-chain) for the rest of the policy.

For the image: generate an SBOM (`syft <image> -o spdx-json`), scan it (`trivy image --exit-code 1`), and
sign the digest if the registry supports it. A mutable tag is not a deploy artefact; the digest is.

## Production checklist

- [ ] `uv sync --locked` exits 0 in a clean checkout.
- [ ] `ruff check .` and `ruff format --check .` exit 0.
- [ ] The type gate exits 0 (zero errors, or the recorded baseline did not rise).
- [ ] `pytest -q -m "not integration and not e2e"` exits 0 and the coverage floor did not drop.
- [ ] `uv build` (or `uv build --all-packages` in a workspace) produces the wheels; `py.typed` is inside the SDK wheel; `twine check` passes.
- [ ] The wheel installs in a clean environment and the console script runs.
- [ ] `uv audit` exits 0.
- [ ] `docker build` succeeds; `docker run --rm <image> id -u` is not 0.
- [ ] The image tag is a digest, not `latest`, and its minor is the newest supported, not the declared floor.
- [ ] `alembic upgrade head` runs against a scratch database and `alembic check` reports no pending revision.
- [ ] `/livez`, `/readyz` and a `SIGTERM` drain behave under a slow request.
- [ ] `python -X importtime -c "import myapp"` shows no I/O and no configured logging at import.
