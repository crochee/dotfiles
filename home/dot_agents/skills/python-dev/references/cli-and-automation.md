# Python CLI and Automation Reference

**Load this reference when:** building a command-line tool, a single-file script, a `python -m` entry
point, or anything an agent or a CI job will call. A CLI's real interface is not its `--help` text: it
is the exit code, the streams and the machine-readable output.

## Contents

- [Framework choice](#framework-choice) · [Structure](#structure) · [Arguments and config](#arguments-and-config)
- [Exit codes and signals](#exit-codes-and-signals) · [Streams and output](#streams-and-output) · [The agent-facing contract](#the-agent-facing-contract)
- [Single-file scripts](#single-file-scripts) · [Entry points](#entry-points) · [Testing a CLI](#testing-a-cli)
- [Distribution](#distribution) · [Anti-patterns](#anti-patterns)

## Framework choice

| Tool | Choose when | Cost |
|---|---|---|
| `argparse` | One command, a few flags, zero dependencies | Subcommands and shared options get repetitive |
| `click` | Subcommands, prompts, testing helpers, a mature ecosystem | Decorator-based; the signature is not the schema |
| `typer` | The schema already exists as type hints and pydantic models | Another layer over click; a version bump can change help rendering |
| `cyclopts`? | Only with a reason; the three above cover the field | Smaller ecosystem |

The default is `argparse` until the CLI has subcommands or needs shell completion; then click. Typer
earns its place when the handlers already take typed parameters, because the type hints become the CLI
schema — one source of truth.

## Structure

The CLI is an entrypoint in the layer diagram ([architecture-and-errors.md](architecture-and-errors.md)),
not a second application. It parses, validates, calls a use case, maps the result to an exit code.

```
src/myapp/
  entrypoints/cli.py       # argparse/click wiring, output formatting
  application/create.py    # the use case: no argparse, no print
  domain/...
```

- **Parsing is validation**: a missing required flag is a usage error (exit 2), not a traceback. A bad
  value is a message on stderr and exit 2.
- **The use case returns data**, the CLI formats it. A `print` inside the application layer makes the
  function unusable from a library, a test or a second front end.
- **A CLI's failure is a value**: catch `AppError`, print `code: message` on stderr, exit non-zero.
  Let an unexpected exception print a traceback (or log it) and exit 1 — that is a bug.

## Arguments and config

Precedence, highest first: **flag > environment variable > config file > built-in default**. Document
it once and implement it once; a flag that reads the env var in the handler and the config in another
is how precedence bugs happen.

- **Names**: `--output PATH`, `-o PATH`; boolean flags are `--dry-run`, never `--dry-run=true`; a
  negatable default is `--color/--no-color`.
- **Validate early**: `type=Path`, `choices=[...]`, a range check; a value validated after the side
  effect is a bug.
- **Env vars** are `MYAPP_OUTPUT`, upper-snake with the tool prefix; document them in `--help`.
- **A config file** is TOML (`tomllib`) with a schema (pydantic or a dataclass) and a path default
  (`$XDG_CONFIG_HOME/myapp/config.toml`); an unknown key is an error, not a silent ignore.
- **Secrets come from the environment or a secret store**, never from a config file committed to a
  repository; `--token` puts the value in shell history and `ps`.

## Exit codes and signals

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | Failure the tool reports (a failed check, an operation that could not complete) |
| 2 | Usage error: bad flags, bad arguments, unknown subcommand |
| 130 | Interrupted by `SIGINT` (Ctrl-C), the shell's convention |
| 141 | `SIGPIPE` when the consumer closed the pipe (`myapp | head`) |

- `argparse` exits 2 on a parse error; `click` uses 2 for usage and 1 for `ClickException`. Keep the
  convention, and document any code that differs.
- **`SIGPIPE`**: writing to a closed pipe raises `BrokenPipeError`; catch it, exit 141 silently. A
  traceback on `| head` is a bug users see constantly.
- **`SIGINT`**: let `KeyboardInterrupt` propagate, or handle it to clean up and exit 130. A stack trace
  on Ctrl-C is noise; a partial write is worse — finish or roll back the unit of work.
- **A `--check` mode** (like a formatter) exits 1 when the check fails and 0 when it passes, with no
  side effect; that is what CI calls.
- **A `--dry-run` mode** prints the plan and exits 0; it must not create, delete or call out.

## Streams and output

| Stream | Carries |
|---|---|
| stdout | The result: data, the JSON document, the path, the report |
| stderr | Diagnostics: progress, warnings, logs, prompts, errors |
| exit code | Success or failure, for the shell |

- **Machine output is a flag** (`--json`), and its schema is versioned and documented. A human table
  and a JSON document are two renderings of one result object.
- **No colour, no spinner, no progress bar when not a TTY** (`sys.stdout.isatty()`), or when `NO_COLOR`
  is set, or `--no-color`; `rich` and `click.secho` handle the first two.
- **No pager**: a CLI that opens `less` hangs in CI and in an agent. Print, and let the caller page.
- **Prompts only on a TTY**: `input()` in a pipeline blocks forever. Require `--yes`/`--force` for a
  destructive action in a non-interactive context.
- **`--quiet`** suppresses progress and non-errors; **`--verbose`/`-v`** raises the log level on
  stderr. `--version` prints the version and exits.

```python
# src/myapp/entrypoints/cli.py — requires-python >= 3.11
import argparse
import json
import sys
from pathlib import Path


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="myapp", description="Report order totals.")
    parser.add_argument("path", type=Path, help="orders JSON file")
    parser.add_argument("--json", action="store_true", help="emit a JSON document")
    parser.add_argument("--dry-run", action="store_true", help="do not write anything")
    return parser


def run(argv: list[str]) -> int:
    args = build_parser().parse_args(argv)
    try:
        rows = json.loads(args.path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    total = sum(int(row["price_cents"]) * int(row["quantity"]) for row in rows)
    if args.json:
        print(json.dumps({"total_cents": total}, sort_keys=True))
    else:
        print(f"total: {total} cents")
    return 0


if __name__ == "__main__":
    raise SystemExit(run(sys.argv[1:]))
```

`sort_keys=True` is not cosmetic: a stable key order makes the output diffable and safe to snapshot in
a test.

## The agent-facing contract

An agent calling a CLI has no eyes, no TTY and no patience for a prompt. The contract is small and
absolute:

- **Non-interactive by default**: no pager, no editor, no `input()`, no "press any key". A destructive
  action requires an explicit flag, not a confirmation.
- **`--json` on every command that produces data**, with a stable schema and one document on stdout.
- **Errors as data**: `{"code": "not-found", "message": "..."}` on stderr (or stdout with `--json`),
  and a non-zero exit code that matches the class of failure.
- **Deterministic output**: sorted keys, no timestamps unless requested, no locale-dependent dates,
  no colour escapes.
- **Idempotent where possible**: running it twice produces the same state; a `--check` mode for
  "would this change anything".
- **Fast `--help` and `--version`**: the agent calls them; a 2-second import of the world is a tax on
  every invocation.
- **Document the exit codes** in `--help` or the README; the agent's error handling reads them.

## Single-file scripts

A tool that lives in a repository can declare its dependencies inline and run with `uv`:

```python
# /// script
# requires-python = ">=3.15"
# dependencies = ["httpx>=0.28"]
# ///
import httpx

response = httpx.get("https://example.test/health", timeout=2.0)
print(response.status_code)
```

- `uv run script.py` creates an isolated environment from the header and caches it; `uv run --script
  script.py` forces the mode. `uvx <package>` runs a published CLI without installing it.
- The header is PEP 723 metadata: changing `dependencies` changes the environment, and the lock is
  derived from the header. Commit the script, not a venv. `[PEP723]`
- **A single-file tool is still a tool**: it gets a docstring, `--help`, an exit code and a test.
  The absence of a `pyproject.toml` does not excuse `sys.exit(str(exc))`.

## Entry points

| Mechanism | Gives | Use for |
|---|---|---|
| `[project.scripts] myapp = "myapp.cli:main"` | A console script on `PATH` | The installed command |
| `src/myapp/__main__.py` | `python -m myapp` | A runnable module without installing a script |
| `uv tool install <pkg>` | An isolated global tool with its own venv | A developer tool |
| `zipapp` (`.pyz`) | A single executable archive | A dependency-free distribution |
| PyInstaller / Nuitka | A native binary | A distribution where Python cannot be installed; adds startup time, size and AV false positives |

`__main__.py` is three lines and should stay that way:

```python
# src/myapp/__main__.py
import sys

from myapp.entrypoints.cli import run

raise SystemExit(run(sys.argv[1:]))
```

Installing a console script is the supported path: it creates an executable wrapper that calls the
function with the right interpreter. A `chmod +x` script with a shebang works on one machine and breaks
on another.

## Testing a CLI

Test at the boundary the user touches: run the command as a subprocess, assert exit code, stdout and
stderr. In-process runners are faster and cover argument parsing; both have a place.

```python
# tests/test_cli.py — requires-python >= 3.11
import json
import subprocess
import sys
from pathlib import Path


def test_cli_emits_json_and_exits_zero(tmp_path: Path) -> None:
    orders = tmp_path / "orders.json"
    orders.write_text(json.dumps([{"price_cents": 100, "quantity": 2}]), encoding="utf-8")

    completed = subprocess.run(
        [sys.executable, "-m", "myapp", str(orders), "--json"],
        capture_output=True,
        text=True,
        timeout=10,
    )

    assert completed.returncode == 0
    assert json.loads(completed.stdout) == {"total_cents": 200}
    assert completed.stderr == ""
```

- **Exit codes are assertions**, not side effects: assert 2 for a usage error, 1 for a reported
  failure, 0 for success.
- **Assert stderr is empty on success**: a warning that leaks into stdout breaks a pipeline.
- **Snapshot `--help`** for a user-facing tool; a changed help text is a reviewable diff, and a
  missing flag is caught.
- **A `--json` schema test** is a contract test: parse with the consumer's model, not only `json.loads`.
- **A destructive command's test** points at `tmp_path` and asserts the dry run changed nothing.

## Distribution

- **A library's CLI ships in the same wheel** as a `[project.scripts]` entry; the dependency on the
  application code stays one-way.
- **`uv tool install myapp`** is the modern replacement for `pipx install`; `uvx myapp` is the
  try-before-install path.
- **Keep the CLI's dependency set small**: a tool that imports the server stack starts in seconds and
  pulls a web framework into a laptop.
- **Version the output schema** when it is machine-readable (`"schema": 1`), and deprecate a field
  before removing it.

## Anti-patterns

| Anti-pattern | Why it fails | Fix |
|---|---|---|
| `print()` for progress on stdout | Corrupts the JSON a caller parses | stderr |
| `input()` without a TTY check | Hangs CI and agents | Require a flag, prompt only on a TTY |
| `sys.exit("message")` | Exits 1 with a message but no usage | Print to stderr; use 1/2 deliberately |
| Catching every exception in `main` | Hides the traceback that explains a bug | Catch `AppError`; let the unexpected crash |
| A traceback on `\| head` | `BrokenPipeError` unhandled | Catch and exit 141 |
| Opening a pager | Hangs non-interactive callers | Print |
| Colour escapes in piped output | Breaks parsing and logs | TTY/`NO_COLOR` check |
| A 2-second `--help` | Every agent invocation pays it | Lazy imports; measure `-X importtime` |
| `--token` on the command line | Visible in `ps` and shell history | Environment or a file descriptor |
