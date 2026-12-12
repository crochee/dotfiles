**Load this reference when:** hardening a trust boundary — request and parser limits, path handling, secrets and redaction, authentication and authorization, password hashing, crypto and TLS choices, CORS/CSRF, or outbound requests.

## Threat-model the boundary

| Boundary | Attacker controls | Ask |
|---|---|---|
| Internet → HTTP/gRPC | Body, headers, path, query, content type | Can one request exhaust memory, CPU, or a connection? |
| Authenticated user → API | Object ids, tenant ids, filters, pagination | Can this user reach another tenant's object? |
| This service → internal service | URL, redirects, response body | Can a user-supplied URL reach the metadata endpoint? |
| Upload → filesystem | Filename, path segments, archive entries, size | Can a name escape the directory or a bomb fill the disk? |
| Dependency → process | JSON/XML/protobuf, compressed data | Can a crafted payload panic, recurse, or allocate unboundedly? |
| Operator → config | Env vars, flags, files | Can a bad config weaken security silently, or fail open? |

Every item gets a test, not a comment. The negative tests (`401`, `403`, `404` for another tenant, `413` for an oversized body, refusal of a hostile URL) are cheap and catch the real regressions.

## Input trust: caps before parsing

- **Body:** `http.MaxBytesReader(w, r.Body, maxBytes)` on every route that reads a body; it also lets the server close the connection early. A limit added after `json.NewDecoder` has already read the body is decoration.
- **Decoder:** `dec := json.NewDecoder(io.LimitReader(r.Body, maxBytes))`, and treat trailing data as an error (`dec.More()`).
- **Depth and count:** a JSON document can nest 10 000 levels or carry a million keys. Go's `encoding/json` has a recursion limit, but the allocation still happens; `encoding/json/v2` (1.27) is stricter by default (rejects duplicate names and invalid UTF-8). Cap the element count for arrays you accept.
- **Decompression:** read compressed input through `io.LimitReader` on the *decompressed* stream too; a 1 KB gzip can expand to gigabytes.
- **Query and headers:** bound `r.URL.Query()` size by the request line limit, cap `PageSize` and similar parameters at the parse site, and reject unknown enum values rather than defaulting.
- **Multipart:** `r.ParseMultipartForm(maxMemory)` plus `MaxBytesReader`; a temp file limit that matches the disk budget.

Unknown JSON fields: `DisallowUnknownFields` is a compatibility decision, not a security one — it breaks clients on every additive change. Accept unknown fields at the edge and map into a strict internal type.

## Paths and files

`os.Root` (1.24) is the reliable way to confine access to one directory: it rejects `..` and a symlink that points outside.

```go
root, err := os.OpenRoot(uploadDir)
if err != nil {
	return err
}
defer root.Close()

f, err := root.Create(name) // name cannot escape uploadDir
```

- **`filepath.Clean` is not a confinement check.** It normalizes `..` but does not resolve symlinks or guarantee the result is under the base.
- **`filepath.IsLocal`** (1.20) rejects absolute paths and `..` segments before the join; combined with `os.Root`, the check and the use agree.
- **Archives:** a zip/tar entry named `../../etc/passwd` is zip-slip. Join through an `os.Root`, reject entries with absolute or parent paths, and cap the number and total size of entries.
- **Temp files** come from `os.CreateTemp` (mode 0600); never construct a temp path from user input.

## Secrets

- **From the environment (or a secret manager), never a flag or a baked file.** `--password` lands in `ps` and shell history.
- **A wrapper type that prints a placeholder**, with `String`, `GoString`, and `LogValue` overridden — see [observability.md](observability.md#logs-structured-one-handler-no-globals).
- **Do not compare secrets with `==`** in a path an attacker can time; use `crypto/subtle.ConstantTimeCompare`.
- **Rotation is designed, not improvised:** accept the current and previous key by `kid`/version, then retire; a hard-coded key with no id cannot be rotated without downtime.
- **`runtime/secret`** (1.26, `GOEXPERIMENT=runtimesecret`) can erase temporaries for cryptographic code on linux/amd64 and linux/arm64; it is an experiment, not a substitute for not holding secrets in memory longer than necessary.

## Authentication, authorization and tokens

**Authenticate once, authorize per object.** A route-level `requireAdmin` is not authorization: the query must scope to the caller.

```go
// The tenant comes from the authenticated principal, never from the request body.
_, err := tx.ExecContext(ctx,
	`UPDATE invoices SET status = $1 WHERE id = $2 AND tenant_id = $3`,
	status, invoiceID, principal.TenantID)
if errors.Is(err, sql.ErrNoRows) {
	return ErrNotFound // 404, not 403: do not confirm the object exists
}
```

Authorization rules:

- **Deny by default**; every handler either has an explicit middleware or a check in the query.
- **Never trust an id from the client** to select a tenant, owner, or role.
- **404 for another tenant's object**, not 403 — the status code is an enumeration oracle.
- **Re-check on every request**; a role cached for a session is a role that was revoked an hour ago.

Token rules:

- **JWT:** pin the algorithm (`jwt.WithValidMethods([]string{"EdDSA"})`), verify `exp`, `nbf`, `iss`, `aud`, and load the key by `kid` from a trusted set. Never decode with `alg: none`, never accept the token's own header as the source of the algorithm.
- **`aud` and `iss` are mandatory**; a token minted for another service is otherwise valid here.
- **Short access tokens, rotating refresh tokens**, and a revocation path for sessions that must end before expiry.
- **Throttle the credential endpoints**, not just the API: per-account and per-IP limits on login, password reset, and token issuance, with a response that is constant-time with respect to whether the account exists. An unthrottled login is a credential-stuffing target and a CPU exhaustion path once hashing is involved.
- **Cookies:** `HttpOnly`, `Secure`, `SameSite=Lax` (or `Strict`), a `__Host-` prefix, and a session id from `crypto/rand` — never a sequential or timestamp-derived id.
- **API keys:** store a hash (SHA-256 is enough for a high-entropy key), show the key once, and compare in constant time.

## Password hashing

- **Argon2id** is the default: `m=19456` (19 MiB), `t=2`, `p=1` per OWASP; tune to your hardware and store the parameters with the hash.
- **bcrypt** with cost ≥ 12 is acceptable when the dependency must stay minimal.
- **Never** SHA-256, MD5, or a hand-rolled salted hash.
- **Compare through the library** (`argon2`/`bcrypt` verify), never by reconstructing the hash.
- **Constant-time failure:** an unknown user must take the same work as a wrong password, or the login endpoint is a user enumerator.

Password hashing is CPU-heavy: run it in the handler with a bounded semaphore, not unbounded per request.

## Cryptography policy

- **Do not invent primitives.** Standard library first: `crypto/aes` + `crypto/cipher` for AEAD, `crypto/ecdsa`/`ed25519`, `crypto/hkdf` for derivation, `crypto/mlkem` (1.24) and `crypto/mldsa` (1.27) for post-quantum, `crypto/hpke` (1.26) for hybrid encryption.
- **AEAD only:** `aes-gcm` or `chacha20poly1305`; a nonce must never repeat under one key — use a random 96-bit nonce with a bounded message count, or a counter.
- **Randomness:** `crypto/rand`. `math/rand` is for jitter and fixtures.
- **FIPS 140-3 mode:** `GODEBUG=fips140=on` (1.24+) restricts the crypto packages to the validated set; if you need it, test with it on, because algorithms silently unavailable are runtime failures.
- **Key rotation and versioning** as above; a key with no id is a key you cannot rotate.
- **Do not log ciphertext together with the key** in debug output; a "harmless" debug line is a breach.

## TLS and the web surface

- **`MinVersion: tls.VersionTLS13`** (TLS 1.2 only with a documented reason), a modern curve set, and certificates rotated by the platform rather than baked into the image.
- **Terminate at the edge or in-process consistently:** a backend that trusts `X-Forwarded-For` without a trusted proxy chain is trusting the client.
- **CORS:** an explicit origin allowlist; `Access-Control-Allow-Origin: *` with credentials is invalid and a wildcard without credentials is still a data-leak amplifier.
- **CSRF:** `SameSite` cookies plus a per-session token for state-changing requests; a JSON API authenticated by a bearer header is not CSRF-prone, a cookie session is.
- **Security headers:** `Content-Security-Policy` (or a strict default), `X-Content-Type-Options: nosniff`, `Referrer-Policy`, and HSTS at the edge.
- **Server timeouts** are a security control — see [services.md](services.md#the-four-timeouts).

## Outbound requests and SSRF

A user-supplied URL is an SSRF primitive: the service can reach the metadata endpoint (`169.254.169.254`), the cluster network, or localhost admin ports.

- **Allowlist scheme and host** (or a fixed set of destinations); never fetch an arbitrary URL on a user's behalf.
- **Resolve and reject** link-local, loopback, private, and unique-local ranges after resolution, and pin the resolved IP for the request to defeat DNS rebinding.
- **No redirects** (`CheckRedirect: func(...) error { return http.ErrUseLastResponse }`) or re-validate every hop.
- **Bound the response:** a read timeout, a maximum body size, and a maximum decompressed size.
- **Timeouts on the client**, not just a context: a `http.Client` with no timeout is a goroutine leak with extra steps.

## Injection

- **SQL:** parameters only. `fmt.Sprintf` into a query is an injection; a `$1` placeholder with a validated enum value is not.
- **HTML:** `html/template` auto-escapes per context; `text/template` does not, and neither does a template marked `template.HTML`. User content never enters a `template.HTML` value.
- **Shell:** `exec.CommandContext("git", args...)` — never `sh -c` with interpolated input.
- **Logs:** log injection (CRLF) is real when lines are parsed; quote or encode user-controlled values.

## Auditing the surface

- **`govulncheck`** for reachable CVEs with the call path; **`gosec`** for the high-confidence patterns (`G101` hard-coded credentials, `G201` SQL formatting, `G401` weak crypto, `G404` `math/rand` for secrets).
- **Two-tenant authorization tests** for every object route; a table of principal × object × expected status is the cheapest authorization regression test.
- **Map findings to OWASP ASVS** so "secure" is a checklist a reviewer can audit rather than a claim. `[ASVS]`

## Sources

| Tag | Source |
|---|---|
| `[ASVS]` | OWASP Application Security Verification Standard — https://owasp.org/www-project-application-security-verification-standard/ |
| `[DOC]` | Standard library docs (`os.Root`, `crypto/*`, `net/http`) — https://pkg.go.dev/ |
| `[GOVULN]` | govulncheck — https://go.dev/doc/security/vuln/ |
| `[OWASP]` | OWASP Password Storage Cheat Sheet — https://cheatsheetseries.owasp.org/cheatsheets/Password_Storage_Cheat_Sheet.html |
| `[SEC]` | Go Security Best Practices — https://go.dev/doc/security/best-practices |
