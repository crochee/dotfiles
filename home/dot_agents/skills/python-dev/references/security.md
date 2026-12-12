# Python Security Reference

**Load this reference when:** handling untrusted input, writing authentication or authorization,
touching files, URLs, subprocesses or deserialization, storing secrets or passwords, or auditing a
dependency tree. Python's dynamic runtime turns a "small" convenience into a remote code execution
primitive: `pickle`, `yaml.load`, `eval`, `shell=True`. Know the sinks before the review.

## Contents

- [Threat model](#threat-model) · [Injection](#injection) · [Files and archives](#files-and-archives)
- [SSRF](#ssrf) · [Subprocess and eval](#subprocess-and-eval) · [Deserialization](#deserialization)
- [Secrets](#secrets) · [Passwords and crypto](#passwords-and-crypto) · [Tokens and sessions](#tokens-and-sessions)
- [Authorization](#authorization) · [Web hardening](#web-hardening) · [Supply chain](#supply-chain)
- [Running untrusted code](#running-untrusted-code) · [PII and retention](#pii-and-retention) · [Review checklist](#review-checklist)

## Threat model

Name the assets and the boundaries before naming the controls. A control attached to the wrong boundary
protects nothing.

| Asset | Boundary | Control |
|---|---|---|
| Credentials, tokens, keys | Process → logs, traces, error tracker, image | Never logged; `SecretStr`; secret store at runtime |
| Tenant data | Request → query | Per-object `WHERE tenant_id`, tests for the negative case |
| User-supplied path | Request → filesystem | Resolve and containment check; no symlink escape |
| User-supplied URL | Request → outbound HTTP | Allowlist + DNS/IP pinning; no metadata endpoints |
| Untrusted bytes | Network → parser | Safe parser, size and depth caps |
| Session | Cookie → server | `HttpOnly`/`Secure`/`SameSite`, rotation, server-side revocation |
| Admin action | UI → use case | Explicit role check, audit log, no "hidden" endpoints |

The order is **validate at the edge → authorize in the query → encode at the sink**. A check in the UI
is not a control; a check after the write is a report.

## Injection

| Sink | Vuln | Fix |
|---|---|---|
| `text(f"SELECT ... {value}")` | SQL injection | Bind parameters: `text("... WHERE id = :id")`, `where(User.id == value)` |
| A client-supplied `ORDER BY` column | SQL injection | Allowlist of column objects; never interpolate the name |
| `f"WHERE name LIKE '%{q}%'"` | Injection + query plan | Bind `f"%{q}%"` as a parameter |
| `eval`/`exec` on a request value | RCE | Never; a parser for the specific grammar |
| Jinja2 with user templates | SSTI → RCE | Static templates only; `SandboxedEnvironment` is a mitigation, not a guarantee |
| `%`-format in a log | Log injection / format bugs | `%s` arguments (the logging module applies them) |
| Shell string built from input | Command injection | `subprocess.run([...], shell=False)` |

```python
# src/myapp/adapters/db/users.py — requires sqlalchemy >= 2.1
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from myapp.adapters.db.models import UserRow

SORTABLE = {"email": UserRow.email, "created": UserRow.created_at}


async def list_users(session: AsyncSession, sort: str, limit: int) -> list[UserRow]:
    """The sort key is chosen from a mapping, never interpolated."""
    column = SORTABLE.get(sort, UserRow.id)
    statement = select(UserRow).order_by(column).limit(min(limit, 200))
    return list((await session.scalars(statement)).all())
```

- **`sqlalchemy.text()` is not a string builder.** It is a parameterised statement; an f-string inside
  it is the injection.
- **ORM filters are parameters.** `User.email == value` is safe; `User.__table__.c[...]` with a
  client-supplied name is not.
- **LIKE wildcards are input**: escape `%` and `_` if the value is matched literally
  (`.contains(value, autoescape=True)`).
- **Mass assignment**: never `User(**request.json())`. A pydantic model with `extra="forbid"` and an
  explicit field list is the boundary.

## Files and archives

```python
# src/myapp/adapters/files.py — requires-python >= 3.11
from pathlib import Path


def safe_path(root: Path, user_path: str) -> Path:
    """Resolve, then prove containment: `..`, absolute paths and symlinks all lose."""
    candidate = (root / user_path).resolve()
    root_resolved = root.resolve()
    if not candidate.is_relative_to(root_resolved):
        raise ValueError(f"path escapes root: {user_path!r}")
    return candidate
```

- `is_relative_to` (3.9+) is the containment check; a `str.startswith` passes `/data/../etc/passwd`.
- `resolve()` follows symlinks: the returned path is the real target, and the containment check then
  sees the escape. For a write, open with `O_NOFOLLOW` (`os.open(..., os.O_NOFOLLOW)`) to close the
  race between the check and the open.
- **Zip slip**: `zipfile.ZipFile.extractall` normalises `..` on modern Python, but `extract(member)`
  with a crafted name is still a risk — extract member by member through `safe_path`.
- **Tar**: pass `filter="data"` to `extractall()` (3.12+) or `tarfile.data_filter` explicitly; the
  default extracted device files and absolute paths for decades.
- **Filename to shell**: never pass an uploaded filename to a shell; generate a UUID name and store the
  original as metadata.
- **Content-type is a claim**, not a fact: validate the magic bytes for an upload that will be parsed,
  and cap the size at the proxy and in the parser.

## SSRF

A URL supplied by a user is an outbound request to an arbitrary host, including the cloud metadata
service (`169.254.169.254`), internal admin panels and `localhost`.

- **Allowlist the scheme and host** for anything user-driven. A denylist of "private IPs" misses DNS
  rebinding, IPv6, decimal-encoded IPs and redirects.
- **Resolve, then pin**: resolve the hostname once, reject private/link-local/loopback ranges, and
  connect to the resolved IP with `Host` set — do not let a second resolution pick another address.
- **Disable redirects** or re-validate every hop; a 302 to `http://169.254.169.254/` bypasses the first
  check.
- **Set a response size cap and a timeout**; an SSRF that can fetch a 10 GB file is a DoS.
- **Separate egress**: a worker that fetches user URLs runs in a network policy that cannot reach the
  metadata service or the control plane. This is the control that survives a parser bug.

## Subprocess and eval

```python
# src/myapp/adapters/convert.py — requires-python >= 3.11
import subprocess


def convert(source: str, target: str) -> bytes:
    """No shell, no interpolation, a timeout, and a minimal environment."""
    completed = subprocess.run(
        ["/usr/bin/convert", source, target],
        check=True,
        capture_output=True,
        timeout=30,
        shell=False,
        env={"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"},
    )
    return completed.stdout
```

- **`shell=False` with a list** is the default and the only form that does not re-parse the arguments.
  `shell=True` with an f-string is command injection, even if the value "looks like a path".
- **A timeout is mandatory**; without it a hung child holds the request and the worker.
- **The environment is inherited by default** — pass a minimal `env` to avoid leaking tokens to a
  child, and never put a secret in `argv` (visible in `ps`).
- **`eval`, `exec`, `compile` and `__import__` on request data are RCE.** There is no safe wrapper;
  parse the specific format.
- **`pickle` outside the trust boundary is RCE**, including a pickle in a Redis cache, a Celery
  message, a session file or a model artefact. Use JSON/msgpack with a schema; if a pickle is
  unavoidable, sign and verify it with a key the producer holds and the consumer trusts.

## Deserialization

| Format | Safe default | Dangerous form |
|---|---|---|
| JSON | `json.loads` | — |
| YAML | `yaml.safe_load` | `yaml.load` without `SafeLoader`, `!!python/object` |
| TOML | `tomllib` | — |
| Pickle | — | `pickle.loads` on any untrusted bytes |
| `marshal` | — | Not for persistence; version-specific and unsafe |
| XML | `defusedxml` | `xml.etree` with external entities (XXE, billion laughs) |
| CSV | `csv` module | `pandas.read_csv` on a huge file without `nrows`/dtype caps |

- **Size and depth caps at the parser**: a 100 MB JSON body, a 10 000-deep YAML document and a zip bomb
  are denial-of-service primitives that a schema does not stop.
- **`json.loads` is safe from code execution**, not from resource exhaustion; bound the input first.
- **A model artefact is code**: `torch.load` defaults to pickle; prefer `weights_only=True` or a
  safetensors format. A model downloaded from a hub is a dependency with a checksum.

## Secrets

```python
# src/myapp/settings.py — requires pydantic-settings >= 2.16
from pydantic import SecretStr
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_nested_delimiter="__", extra="forbid")

    database_url: SecretStr
    jwt_signing_key: SecretStr
```

- **`SecretStr` keeps the value out of `repr()`, tracebacks and logs**; `.get_secret_value()` only at
  the point of use.
- **Secrets come from the environment or a secret store**, never from the image, the repository or
  `uv.lock`. `.env` is for local development and is git-ignored.
- **A secret in a log is leaked the moment the log ships**: redact by key name (`password`, `token`,
  `authorization`, `cookie`) at the formatter, and never log a request body wholesale.
- **Rotate**: the store is the source of truth; a restart picks up the new value. Long-lived static
  keys in code are the failure mode.
- **CI**: `mask` secrets, never `echo` them, never pass them to a fork's workflow, and prefer OIDC
  trusted publishing over a stored PyPI token (see [shipping.md](shipping.md#versioning-and-release)).

## Passwords and crypto

```python
# src/myapp/adapters/auth.py — requires pwdlib[argon2] >= 0.2
from pwdlib import PasswordHash

hasher = PasswordHash.recommended()   # Argon2id, tuned parameters


def hash_password(password: str) -> str:
    return hasher.hash(password)


def verify_password(password: str, encoded: str) -> bool:
    return hasher.verify(password, encoded)
```

- **Argon2id** is the default: `m=19456` (19 MiB), `t=2`, `p=1` per OWASP; tune to your hardware and
  store the parameters with the hash. bcrypt is acceptable legacy; scrypt is an alternative; SHA-256
  or MD5 — salted or not — is not a password hash.
- **Verify with the library**, which reads the parameters from the encoded hash and re-hashes on the
  next login when the cost rises. Comparing hashes by hand is how timing and upgrade bugs enter.
- **`passlib` is unmaintained**; `pwdlib` or `argon2-cffi` directly are the current choices.
- **`secrets`, not `random`**, for tokens, ids and salts: `random` is a PRNG seeded for simulation.
- **Compare secrets with `hmac.compare_digest`**, never `==`.
- **AEAD only**: `AESGCM`/`ChaCha20Poly1305` from `cryptography`, with a unique nonce per message.
  A nonce reused under the same key breaks the cipher entirely. `Fernet` is fine for a simple
  encrypt-then-MAC use, at the cost of a fixed format.
- **TLS verification stays on.** `verify=False`, a custom `ssl._create_unverified_context` and a
  disabled `check_hostname` are findings. A pinned internal CA is the supported way to trust a private
  service.
- **Do not roll your own protocol**: no custom JWT, no custom signature scheme, no "encrypt with
  `hashlib`". Use a library that names its algorithm and reads the spec.

## Tokens and sessions

| Rule | Why |
|---|---|
| Pin the algorithm: `jwt.decode(token, key, algorithms=["RS256"], audience=..., issuer=...)` | `alg: none` and HS256-vs-RS256 key confusion are the classic JWT bugs |
| Verify `exp`, `nbf`, `aud`, `iss` | A valid signature on someone else's token is still a valid token |
| Cache JWKS with a sensible TTL and refresh on an unknown `kid` | Key rotation without a restart, no unbounded fetches |
| Short access token + refresh with rotation and reuse detection | Limit the blast radius of a stolen token |
| Session cookie: `HttpOnly`, `Secure`, `SameSite=Lax`, `__Host-` prefix | XSS cannot read it, CSRF is reduced, the cookie cannot be set by a subdomain |
| Rotate the session id on login, invalidate on logout | Session fixation |
| CSRF token (double-submit or origin check) for cookie-authenticated writes | `SameSite` alone does not cover every browser/flow |
| Rate-limit login, reset and token endpoints | Credential stuffing and enumeration |

- **An opaque session token** (random 256-bit id, server-side store) is simpler to revoke than a JWT;
  a JWT is for stateless service-to-service auth, not for a browser session you may need to kill.
- **Do not put PII or a role in an unencrypted JWT** and trust it later: it was signed at issue time;
  a role change needs a short TTL or a revocation check.
- **Password reset tokens**: single-use, hashed at rest, short TTL, invalidated by a password change,
  and compared in constant time.

## Authorization

- **Deny by default**: an endpoint declares the permission it needs; a new endpoint with no declaration
  is a review blocker.
- **Check per object in the query** (`WHERE tenant_id = ...`) and assert it with a negative test: user A
  requesting user B's id returns 404, and user A's list does not contain B's rows.
- **Roles are data, not strings in the handler**: a policy function or a table, tested once, called
  from the use case. A route that checks `user.role == "admin"` in three places drifts.
- **IDOR is the most common Python API bug**: a sequential id in a path, a check that the user is
  logged in, no check that the object is theirs.
- **Admin surfaces are separate**: a separate route group, a separate guard, an audit entry per action.

## Web hardening

| Control | Setting |
|---|---|
| Security headers | `Strict-Transport-Security`, `X-Content-Type-Options: nosniff`, `Content-Security-Policy`, `Referrer-Policy`, `Permissions-Policy` |
| CORS | Explicit origins, no `*` with credentials, methods and headers allowlisted |
| Host header | `TrustedHostMiddleware` / `ALLOWED_HOSTS`; a loose host header breaks reset links and caches |
| Cookies | `Secure`, `HttpOnly`, `SameSite`, `__Host-` prefix |
| Error responses | Fixed body, no traceback, no SQL, no version |
| OpenAPI/docs | Disabled or authenticated in production |
| Proxy headers | Trust only the proxy's IP range |
| File uploads | Size cap, magic-byte check, store outside the served root, generated names |

CSP is a frontend concern; the Python service sets it for its own HTML responses and lets the frontend
own the rest (see the `frontend-design` skill's security reference).

## Supply chain

```bash
uv audit                                  # known vulnerabilities + malware status in the lock
uv export --no-dev --no-emit-project --format requirements-txt > requirements.txt
uvx pip-audit --strict -r requirements.txt
ruff check --select S .
```

- **`uv audit` reads the lock** and checks advisories and the package's "adverse" status; run it in the
  PR job. `UV_MALWARE_CHECK` enables the malware check where the index supports it.
- **Pin the index** (`[[tool.uv.index]]` with `explicit = true`) for an internal mirror; a dependency
  confusion attack publishes a higher version of an internal name to PyPI.
- **`uv lock --exclude-newer <date>`** gives a reproducible resolution window for a CI run; a package
  published five minutes ago is a supply-chain risk, not a feature.
- **`--require-hashes`** in a production install of an exported requirements file: the bytes are pinned,
  not just the version.
- **Review the lock diff**: a transitive package that appears with no reason is the signal; a maintainer
  change on a package you did not intend to upgrade is worth a minute.
- **Trusted publishing** for release: OIDC, no long-lived token (see [shipping.md](shipping.md#versioning-and-release)).
- **`ruff --select S`** covers the common sinks (`eval`, `pickle`, `shell=True`, hardcoded password) so
  the obvious ones fail the build; it does not replace the review.
- **A typosquat** is one keystroke away: read the package name and the download count on a new
  dependency, and prefer a library you already depend on transitively over a new one.

## Running untrusted code

- **`RestrictedPython` is not a sandbox** for hostile code; it restricts attribute access, not resource
  use or interpreter escapes. Use it for trusted-ish templates, not for user code.
- **A subprocess is the boundary**: drop privileges, set `resource.setrlimit` (CPU, memory, file size,
  processes), a timeout, a read-only filesystem, no network — a container or `nsjail`/`bubblewrap`
  does this better than Python can.
- **`exec` on generated code** is a code execution feature; treat the generator's input as code.
- **WASM** (Pyodide/Wasmtime) is a real isolation option for a plugin of unknown provenance, at the
  cost of a restricted standard library.

## PII and retention

- **Minimise**: do not collect a field you have no use for; a log line with an email is a data store
  with a retention policy nobody wrote.
- **Encrypt at rest** where the threat model includes a stolen disk or backup; encryption at the
  database and bucket level is the default in managed services.
- **Retention is a job**: a scheduled delete (or anonymise) with a test, not a policy document.
- **Right to erasure**: the tables that hold the subject's data are a list; a delete that misses one is
  a compliance bug with a test that would have caught it.
- **Backups inherit the data**: an erasure that leaves the row in a nightly dump has not erased it.

## Review checklist

- [ ] Every untrusted value is validated once, at the boundary.
- [ ] SQL is parameterised; every dynamic identifier is chosen from a mapping.
- [ ] User paths are resolved and containment-checked; archives are extracted through the check.
- [ ] User URLs are allowlisted, resolved and IP-pinned; redirects are off or re-validated.
- [ ] `subprocess` uses a list, `shell=False`, a timeout and a minimal environment.
- [ ] No `pickle`/`yaml.load`/`eval` on untrusted bytes.
- [ ] Passwords use Argon2id; tokens use `secrets`; comparisons use `compare_digest`.
- [ ] JWT verification pins the algorithm and checks `aud`/`iss`/`exp`.
- [ ] Authorization is per object in the query, with a negative test.
- [ ] Secrets are `SecretStr`, never logged, never in the image; release uses trusted publishing.
- [ ] `uv audit` and `ruff --select S` pass in CI.
