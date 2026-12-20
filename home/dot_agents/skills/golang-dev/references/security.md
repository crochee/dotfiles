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

- **Body:** `http.MaxBytesReader(w, r.Body, maxBytes)` on every route that reads a body; it tells the `ResponseWriter` to close the connection after the limit is reached and returns `*http.MaxBytesError`. A limit added after `json.NewDecoder` has already read the body is decoration.
- **Decoder:** apply `MaxBytesReader` once, pass the body directly to the decoder, and reject trailing values with a second decode:
```go
r.Body = http.MaxBytesReader(w, r.Body, maxBytes)
dec := json.NewDecoder(r.Body) // do not wrap in io.LimitReader again
var req CreateItemRequest
if err := dec.Decode(&req); err != nil {
	var tooLarge *http.MaxBytesError
	if errors.As(err, &tooLarge) {
		http.Error(w, "request body too large", http.StatusRequestEntityTooLarge)
		return
	}
	// 400
}
if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
	// 400: trailing data
}
```
  `dec.More()` is not a trailing-data check: it reports elements in the current array/object and misses trailing `]`/`}`.
- **Depth and count:** a JSON document can nest 10,000 levels or carry a million keys; the standard library has a 10,000 nesting limit but does not cap element counts. In Go 1.27 `encoding/json` v1 runs on the v2 engine with legacy defaults (duplicate names accepted, invalid UTF-8 replaced, case-insensitive matching); `encoding/json/v2`/`jsontext` reject duplicate names and invalid UTF-8 by default. Cap array/map counts for what you accept. `[DOC]`
- **Decompression:** read compressed input through `io.LimitReader` on the *decompressed* stream too; a 1 KB gzip can expand to gigabytes.
- **Query and headers:** bound `r.URL.Query()` size by the request line limit, cap `PageSize` and similar parameters at the parse site, and reject unknown enum values rather than defaulting.
- **Multipart:** `MaxBytesReader` caps total request bytes (and therefore disk temp files); `r.ParseMultipartForm(maxMemory)` caps in-memory bytes plus a reserve for non-file parts. Call `r.MultipartForm.RemoveAll()` in custom handlers/tests; tune `GODEBUG=multipartmaxparts`/`multipartmaxheaders` if defaults do not fit.

Unknown JSON fields: `DisallowUnknownFields` (v1) and `RejectUnknownMembers` (v2) are a compatibility decision, not a security one — they break clients on every additive change. Accept unknown fields at the edge and map into a strict internal type.

## Paths and files

`os.Root` (1.24) confines access to one directory: it rejects `..` and absolute symlinks, and symlinks pointing outside; it does **not** prohibit bind mounts, `/proc` special files, Unix devices, or filesystem boundaries, and `Chmod`/`Chown`/`Chtimes` are racy/follow symlinks. `GOOS=js` has a TOCTOU caveat.

```go
root, err := os.OpenRoot(uploadDir)
if err != nil {
	return err
}
defer root.Close()

f, err := root.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
// stream with a byte cap; check Close error; do not use Create (truncates, 0666)
```

- **`filepath.Clean` is not a confinement check.** It normalizes `..` but does not resolve symlinks or guarantee the result is under the base.
- **`filepath.IsLocal`** (1.20) is purely lexical: it rejects absolute, empty, and parent paths (and Windows reserved names) but does not follow symlinks or confine; use it before joining, with `os.Root` as the boundary.
- **Archives:** a zip/tar entry named `../../etc/passwd` is zip-slip. Join through an `os.Root`, reject absolute/parent paths and symlink/hardlink/non-regular entries, and cap entry count, per-entry size, total bytes and decompressed size. `[DOC]`
- **Temp files** come from `os.CreateTemp` (mode 0600); never construct a temp path from user input.

## Secrets

- **Prefer a secret manager or a `0600` file/tmpfs; environment variables are visible in `/proc/<pid>/environ`, crash dumps, and inherited by children — scrub `cmd.Env` to an allowlist.** Never use a flag or baked file (`--password` lands in `ps` and shell history). `[SEC]`
- **A wrapper type that prints a placeholder**, with `String`, `GoString`, `LogValue`, and `MarshalJSON`/`MarshalText` (or prohibit serialization) overridden — see [diagnostics.md](diagnostics.md#logs-structured-one-handler-no-globals).
- **Generate tokens, session IDs and API keys with `crypto/rand.Text()` (1.24+, ≥128 bits) or `crypto/rand` bytes**, gated on the module's `go` directive; never `math/rand`.
- **Do not compare secrets with `==`** in a path an attacker can time; use `crypto/subtle.ConstantTimeCompare`.
- **Rotation is designed, not improvised:** accept the current and previous key by `kid`/version, then retire; a hard-coded key with no id cannot be rotated without downtime.
- **Never log URL query strings/userinfo or a wrapped `*url.Error`**; tokens in query strings leak through error text and access logs.
- **`runtime/secret`** (introduced in 1.26; still experimental in 1.27, `GOEXPERIMENT=runtimesecret`, linux/amd64 and linux/arm64) erases temporaries; Go 1.27 makes goroutines started in secret mode inherit it. It is not a substitute for minimizing secret lifetime.

## Authentication, authorization and tokens

**Authenticate once, authorize per object.** A route-level `requireAdmin` is not authorization: the query must scope to the caller.

```go
// The tenant comes from the authenticated principal, never from the request body.
res, err := tx.ExecContext(ctx,
	`UPDATE invoices SET status = $1 WHERE id = $2 AND tenant_id = $3`,
	status, invoiceID, principal.TenantID)
if err != nil {
	return fmt.Errorf("update invoice %s: %w", invoiceID, err)
}
if n, err := res.RowsAffected(); err != nil {
	return fmt.Errorf("update invoice %s rows affected: %w", invoiceID, err)
} else if n == 0 {
	return ErrNotFound // 404, not 403: do not confirm the object exists
}
```
  `ExecContext` never returns `sql.ErrNoRows`; a zero-row update returns `nil` + `RowsAffected() == 0`. Alternatively use `QueryRow(... RETURNING id).Scan(&id)` and check `sql.ErrNoRows`.

Authorization rules:

- **Deny by default**; every handler either has an explicit middleware or a check in the query.
- **Never trust an id from the client** to select a tenant, owner, or role.
- **404 for another tenant's object**, not 403 — the status code is an enumeration oracle.
- **Re-check authorization on every request** against the authoritative store (or use a short-TTL cache with explicit revocation/invalidation and documented max staleness); object ownership and tenant scope are always enforced in the query, never as a separate route check.

Token rules:

- **JWT:** pin the algorithm (`jwt.WithValidMethods([]string{"EdDSA"})`) **and require** `exp`/`nbf` (`jwt.WithExpirationRequired()`, `jwt.WithNotBeforeRequired()`), issuer, audience and leeway (`jwt.WithIssuer(...)`, `jwt.WithAudience(...)`, `jwt.WithLeeway(30*time.Second)`); in `golang-jwt/jwt/v5` claims are optional unless requested. Look up `kid` in a trusted allowlist keyed by issuer and check the parser-validated method; never fetch keys from `jku`/`x5u`/`jwk` headers or build a path from `kid`. Bound token/header size; reject `alg: none` and `UnsafeAllowNoneSignatureType`.
- **`aud` and `iss` are mandatory**; a token minted for another service is otherwise valid here.
- **Short access tokens, rotating refresh tokens**, and a revocation path for sessions that must end before expiry.
- **Throttle the credential endpoints**, not just the API: per-account and per-IP limits on login, password reset, and token issuance, with a response that is constant-time with respect to whether the account exists. An unthrottled login is a credential-stuffing target and a CPU exhaustion path once hashing is involved.
- **Cookies:** `HttpOnly`, `Secure`, `SameSite=Lax` (or `Strict`), a `__Host-` prefix, and a session id from `crypto/rand` — never a sequential or timestamp-derived id.
- **API keys:** store a hash (SHA-256 is enough for a high-entropy key), show the key once, and compare in constant time.

## Password hashing

- **Argon2id** is the default: `m=19456` (19 MiB), `t=2`, `p=1` per OWASP; tune to your hardware. Generate a unique 16-byte salt per password with `crypto/rand`, and store algorithm, version, parameters, salt and derived key (e.g. PHC `$argon2id$v=19$m=19456,t=2,p=1$<salt>$<hash>`). `golang.org/x/crypto/argon2` has `IDKey` but no `Verify`; re-derive with the stored parameters and compare with `crypto/subtle.ConstantTimeCompare`. `[OWASP]`
- **bcrypt** (work factor ≥ 10 per OWASP, default in Go; ≥ 12 where latency allows) works when the dependency must stay minimal. It has a **72-byte password limit**: handle `bcrypt.ErrPasswordTooLong` by rejecting or pre-hashing per OWASP, never silently truncating. **scrypt** (`N=2^17, r=8, p=1` minimum) is the alternative when Argon2id is unavailable. `[OWASP]`
- **Cap password input** (e.g. 1 KiB), enforce minimum length and breach-check guidance before hashing; never SHA-256, MD5, or a hand-rolled salted hash. Use `bcrypt.CompareHashAndPassword` or an Argon2id verify wrapper, never `==`.
- **Constant-time failure:** for an unknown user, compare against a precomputed dummy hash with the same parameters, and return the same status/body so login is not a user enumerator.
- **Bound hashing concurrency:** Argon2id is ~19 MiB per concurrent login; a semaphore plus per-account/IP throttling stops a CPU/memory exhaustion path. `[OWASP]`

## Cryptography policy

- **Do not invent primitives.** Standard library first: `crypto/aes` + `crypto/cipher` for AEAD (`cipher.NewGCMWithRandomNonce` in 1.24+ generates and prepends a random 96-bit nonce; still limit to 2^32 messages per key), `crypto/ecdsa`/`ed25519`, `crypto/ecdh`, `crypto/hkdf` (1.24), `crypto/mlkem` (1.24), `crypto/pbkdf2`/`crypto/sha3` (1.24), `crypto/hpke` (1.26) and `crypto/mldsa` (1.27) for post-quantum; `golang.org/x/crypto/chacha20poly1305` is outside stdlib.
- **AEAD only:** `aes-gcm` or `chacha20poly1305`; a nonce must never repeat under one key — use `NewGCMWithRandomNonce` (with the message limit) or a strictly monotonic counter.
- **Randomness:** `crypto/rand` (`rand.Text()` for high-entropy strings). `math/rand` is for jitter and fixtures.
- **FIPS 140-3 mode:** `GODEBUG=fips140=on` restricts to the validated set; `fips140=only` additionally rejects/panics on non-approved functions. `GOFIPS140` selects the frozen module version at build time, and `crypto/fips140.Enforced` (1.26) reports strict enforcement. `crypto/mldsa` availability depends on the FIPS module version (v1.26.0+). Test under both settings.
- **Key rotation and versioning** as above; a key with no id is a key you cannot rotate.
- **Do not log ciphertext together with the key** in debug output; a "harmless" debug line is a breach.

## TLS and the web surface

- **`MinVersion: tls.VersionTLS13`** (TLS 1.2 only with a documented reason; Go's default minimum is 1.2); leave `CurvePreferences` nil to inherit Go's defaults (`X25519MLKEM768` from 1.24; `SecP256r1MLKEM768`/`SecP384r1MLKEM1024` from 1.26) — setting it explicitly replaces the post-quantum defaults. TLS 1.3 accepts ML-DSA certificate signatures (`tls.MLDSA44/65/87`, 1.27); `crypto/mldsa` supports FIPS 204. TLS 1.3 cipher suites are not configurable. Rotate certificates via the platform. `[DOC]`
- **Defaults follow the `go` directive, with exceptions:** a module on an older `go` line built with a newer toolchain can retain old security defaults (`tlssha1`, `tlsmlkem`, `tlssecpmlkem`). Raise the `go` directive or pin the `GODEBUG` settings explicitly. Go 1.27 enforces the newer behaviour regardless of floor for `tls10server` (TLS 1.2 minimum), `tlsrsakex`, `tls3des`, `tlsunsafeekm`, and `x509keypairleaf`. Never use `InsecureSkipVerify` outside tests.
- **Terminate at the edge or in-process consistently:** a backend that trusts `X-Forwarded-For` without a trusted proxy chain is trusting the client.
- **CORS:** exact `scheme://host[:port]` origin allowlist (no prefix matching, reject `null`), `Vary: Origin`, never reflect arbitrary `Origin`; `*` with credentials is invalid and `*` without credentials is still a data-leak amplifier.
- **CSRF:** on Go 1.25+, wrap cookie-authenticated browser routes with `http.NewCrossOriginProtection()` (rejects unsafe cross-origin requests via `Sec-Fetch-Site`/`Origin`); keep `SameSite` (Lax/Strict; None requires Secure) and per-session tokens for non-Fetch-metadata flows. Never make GET/HEAD/OPTIONS state-changing — the built-in check allows them. A bearer-header JSON API is CSRF-exempt only if it rejects cookie auth for that route and CORS is not wildcard.
- **Security headers:** `Content-Security-Policy` (or a strict default), `X-Content-Type-Options: nosniff`, `Referrer-Policy`, and HSTS at the edge. `[DOC]`
- **Server timeouts** are a security control — see [services.md](services.md#the-four-timeouts).

## Outbound requests and SSRF

A user-supplied URL is an SSRF primitive: the service can reach the metadata endpoint (`169.254.169.254`), the cluster network, or localhost admin ports.

- **Allowlist scheme and destination host/port** (or a fixed set); reject userinfo and IPv6 zone IDs; never fetch an arbitrary URL on a user's behalf. On Go 1.26+, `url.Parse` rejects colons in the host subcomponent (for example `http://localhost:80:80/`) unless `urlstrictcolons=0`; this hardens parsing but does not replace destination validation.
- **Resolve once, then validate and pin:** `Unmap()` IPv4-in-IPv6 addresses and reject loopback, private, link-local, unique-local (`fc00::/7`), multicast, unspecified, `0.0.0.0/8`, `100.64.0.0/10`, `169.254.0.0/16`, `198.18.0.0/15`; dial the pinned IP via `DialContext`/`Control` while preserving the hostname for TLS SNI/`Host` (defeats DNS rebinding). Do not rely on `IsGlobalUnicast` alone.
- **Disable or validate proxies:** `Transport.Proxy` defaults to `ProxyFromEnvironment`; set `Proxy: nil` or re-validate the proxy destination.
- **No redirects** (`CheckRedirect: func(...) error { return http.ErrUseLastResponse }`) or re-resolve/re-validate every hop and cap redirects and header bytes.
- **Bound the response:** `Client.Timeout`, response body size, and decompressed size (`Transport` auto-decompresses gzip); cap `MaxResponseHeaderBytes`. A `http.Client` with no timeout is a goroutine leak with extra steps.

## Injection

- **SQL:** parameters for values; identifiers (`ORDER BY`, column/table/direction) cannot be parameters — map them through a fixed allowlist/switch, never `fmt.Sprintf` (gosec `G201`/`G202`).
- **HTML:** `html/template` auto-escapes per context; `text/template` does not, and `template.HTML`/`JS`/`CSS`/`URL`/`HTMLAttr`/`Srcset` bypass escaping. Never feed user content to those types; sanitize user HTML server-side and set CSP.
- **Shell:** `exec.CommandContext("git", args...)` prevents shell metacharacters but not **option injection** (an argument starting with `-` can change behaviour); use `--` where supported, validate flags against an allowlist, resolve binaries by absolute path/trusted `LookPath`, and scrub `cmd.Env`.
- **Logs:** log injection (CRLF) is real when lines are parsed; use structured handlers or quote/encode user-controlled values.

## Auditing the surface

- **`govulncheck`** (`-mode=binary` on the artifact, `-test` for test reachability) for reachable CVEs with the call path; **`gosec`** via `golangci-lint` for high-confidence patterns: `G101` credentials, `G110` decompression bomb, `G112`/`G114` missing HTTP timeouts, `G117` secret serialization, `G201`/`G202` SQL formatting/concatenation, `G203` unescaped templates, `G204` command execution, `G302`/`G306` file permissions, `G304` tainted paths, `G305` zip traversal, `G401` weak crypto, `G402` bad TLS settings, `G404` weak random. `gosec` cannot prove authorization; only two-tenant tests do. `[GOVULN]`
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
| `[REL]` | Go release notes (1.24–1.27: `rand.Text`, `CrossOriginProtection`, TLS PQC defaults, FIPS mode) — https://go.dev/doc/devel/release |
