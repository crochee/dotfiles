**Load this reference when:** hardening a service's trust boundary — input caps and parser limits, secrets and redaction, authentication/authorization, password hashing, crypto choices, TLS/CORS/CSRF defaults, SSRF and path safety, or auditing the attack surface.

## Contents

- [Threat-model the boundary](#threat-model-the-boundary)
- [Input trust: caps, depth and parser limits](#input-trust-caps-depth-and-parser-limits)
- [Secrets, zeroization and redaction](#secrets-zeroization-and-redaction)
- [Authentication, authorization and tokens](#authentication-authorization-and-tokens)
- [Password hashing and KDF parameters](#password-hashing-and-kdf-parameters)
- [Cryptography policy](#cryptography-policy)
- [Web-facing defaults: TLS, CORS, CSRF, headers](#web-facing-defaults-tls-cors-csrf-headers)
- [Outbound requests and SSRF](#outbound-requests-and-ssrf)
- [Paths, files and SQL](#paths-files-and-sql)
- [Auditing the attack surface](#auditing-the-attack-surface)

## Threat-model the boundary

Security in Rust is not free from memory safety: the compiler removes whole bug classes, then leaves the **logic** ones untouched — authorization, input trust, secrets, and resource exhaustion. Enumerate the boundaries before writing code, and give each one an owner and a test:

| Boundary | The question | Where it is enforced |
|---|---|---|
| Client → HTTP/gRPC | Who is this, what may they touch, how big may the request be? | Middleware: coarse rate limit + body caps → authn → per-principal quota → authz → validation |
| Service → service | Is the caller *this* service, and is the request replayable? | mTLS or signed token, audience check, idempotency key |
| Service → third party | Can an attacker steer this request (SSRF) and how much can it return? | Allowlist, no redirects, response size cap |
| Filesystem / object store | Can a path escape its root? | Capability handle (`cap-std`) or canonicalize + prefix check |
| Dependency → process | What does this crate do at build and run time? | `cargo audit`/`deny`/`vet`, `cargo geiger`, pinned lockfile |
| Operator → config | Can a bad config silently weaken security? | Typed config, fail-closed defaults, startup validation |

Two rules: **deny by default** (unknown route, unknown field, unknown audience, unknown origin), and **validate at the boundary, then carry the proof in the type** — a `Validated<Email>` or `AuthenticatedUser` newtype means no handler can forget the check.

## Input trust: caps, depth and parser limits

Every unbounded input is a denial-of-service waiting for a client. `[ASVS]`

- **Cap the request before parsing it:** `tower_http::limit::RequestBodyLimitLayer` globally in `axum` (covers raw body consumers; `DefaultBodyLimit::max(...)` adds extractor-specific caps), `tonic` `max_decoding_message_size`, and an explicit cap on query-string values and header counts.
- **Cap decompressed size, not just compressed size:** a 1 MB gzip body can inflate to gigabytes. Stream with a counter and abort past the limit.
- **Cap nesting depth:** `serde_json`'s recursion limit (128 by default) is what stops a deeply nested array from overflowing the stack. Do not call `disable_recursion_limit()` on untrusted input; if you need deeper structures, use `serde_stacker`.
- **Cap collection counts and string lengths in the DTO itself** (a `Vec` with a maximum, a `String` with a maximum), so the limit survives a refactor of the transport layer.
- **Validate, then discard the raw type:** parse into domain types at the edge (`TryFrom<WireDto>`) so the handler cannot accidentally use the unvalidated shape (see [patterns.md](patterns.md#the-serialization-boundary)).
- **Bound work per request** — page sizes, `LIMIT` clauses, fan-out concurrency (`buffer_unordered(16)`), retry counts, and total timeout. An endpoint whose cost is attacker-controlled is an amplifier.

## Secrets, zeroization and redaction

- **Wrap secrets in a type that cannot be printed:** `secrecy::SecretString` / `SecretBox<T>` with an explicit `expose_secret()` call (`use secrecy::ExposeSecret;`) at the one place that needs the value. Derive nothing that formats it.
- **Zeroize on drop where the platform allows:** `zeroize::Zeroizing<String>` (defaults) or `zeroize = { version = "1.9", features = ["derive"] }` for `#[derive(Zeroize, ZeroizeOnDrop)]`. Note the limit honestly — copies made by the allocator, the kernel, or a panic message are out of reach; zeroization reduces the window, it does not erase history.
- **Manual redacting `Debug` for every credential-bearing type, with a unit test asserting the secret never appears** (`M-PUBLIC-DEBUG`). `#[instrument(skip(secret))]` on every function that receives one.
- **Keep secrets out of errors and panics:** an error body returned to a client must not carry the upstream URL with an embedded token, or a connection string with a password. Map to a stable public error at the edge.
- **Source of truth:** environment variables or a mounted secret file only — never a value in `Cargo.toml`, a default in code, or a value committed to git. Validate presence at startup and fail closed; support rotation by reading the secret per use or per connection, not once into a `static`.

## Authentication, authorization and tokens

- **Pin the algorithm and require every claim when verifying a JWT** (`jsonwebtoken` 12; enable a backend such as `features = ["aws_lc_rs"]` or `rust_crypto`):
```rust
let mut validation = Validation::new(Algorithm::EdDSA); // no Ed25519 variant
validation.validate_nbf = true;
validation.set_required_spec_claims(&["exp", "nbf", "aud", "iss"]);
validation.set_audience(&["my-api"]);
validation.set_issuer(&["https://issuer.example"]);
```
  `jsonwebtoken` checks `header.alg` against `validation.algorithms`; its defaults require only `exp` and ignore `nbf`, `aud`, `iss` unless present/requested. Never let the token header choose the algorithm (`alg: none`, HS256-with-the-public-key are the classic exploits).
- **Separate authentication from authorization, and check authorization per object.** "Is logged in" is not "may read invoice 42". Enforce ownership/tenant scoping in the query (`WHERE tenant_id = $1`), not in a post-fetch `if` — a missing check then returns zero rows instead of someone else's data.
- **Constant-time comparison for tokens and MACs:** `subtle::ConstantTimeEq` (`a.ct_eq(b)`), never `==` on a secret. Hash API keys at rest and compare hashes.
- **Sessions and cookies:** `HttpOnly`, `Secure`, `SameSite=Lax` (or `Strict`), a server-side session id with rotation on privilege change, and a short idle timeout. `#[serde(skip)]`-style omission of the cookie value from logs.
- **Replay defence:** idempotency keys on writes, nonce/expiry on signed webhooks, and signature verification over the raw body *before* deserialization (a canonicalized re-serialization changes the bytes and breaks the MAC).

## Password hashing and KDF parameters

- **Argon2id** (`argon2` crate) with OWASP-baseline parameters (≈19 MiB memory, 2 iterations, 1 lane) tuned to your hardware so a hash costs ~50–100 ms; bcrypt is acceptable legacy, scrypt an alternative. Never SHA-256/MD5/SHA-1, salted or not.
- **Store the encoded hash string** (`$argon2id$v=19$m=19456,t=2,p=1$...`), not the parameters in separate columns; verify with the library so a parameter upgrade re-hashes on next login.
- **Hashing is CPU-heavy and blocking:** run it in `spawn_blocking` behind a `Semaphore` so a login flood cannot starve the async runtime (see [services-and-observability.md](services-and-observability.md#outbound-clients-and-resilience)).
- **A pepper (a server-side HMAC applied before hashing) belongs in a KMS/HSM-managed secret**, not in the database — otherwise a database dump includes it.

## Cryptography policy

- **No hand-rolled crypto, ever:** primitives and protocols come from maintained crates (`rustls`, `aws-lc-rs`/`ring`, `chacha20poly1305`, `aes-gcm`, `ed25519-dalek`). A bespoke construction is a finding, not an optimization. `[ASVS]`
- **TLS:** `rustls` with the `aws-lc-rs` provider or `ring`; TLS 1.2 minimum, 1.3 preferred; disabling verification "temporarily" is never acceptable — pin a CA bundle or SPKI hash. FIPS is a separate `fips` feature with CMake/Go/bindgen build requirements, not implied by `aws-lc-rs`.
- **AEAD discipline:** never reuse a nonce with the same key; derive per-message keys from a counter or a random 96-bit nonce; never use ECB or unauthenticated CBC in new code.
- **Randomness:** `getrandom::fill(&mut buf)` (`getrandom` 0.4) for key material, tokens, and nonces; with `rand` 0.10 use `rand::rngs::SysRng` or `rand::rng()`. `OsRng` no longer exists in `rand` 0.10. A seeded PRNG is fine only for non-security jitter.
- **Key rotation is a design requirement**, not an incident response: version your keys (`kid`), keep the previous key for a verification window, and make rotation a config change.

## Web-facing defaults: TLS, CORS, CSRF, headers

- **CORS is an allowlist of exact origins** — `Access-Control-Allow-Origin: *` with `Allow-Credentials: true` is rejected by browsers, and a reflected `Origin` is equivalent to `*` with a bow on it. Echo only configured origins, with an explicit method/header list and a short `Max-Age`.
- **CSRF protection is mandatory for cookie-authenticated state changes:** `SameSite` cookies plus a synchronizer token or double-submit, and reject state changes on `GET`.
- **Security headers:** `Strict-Transport-Security` (once HTTPS is guaranteed), `X-Content-Type-Options: nosniff`, a `Content-Security-Policy` for anything serving HTML, and `Referrer-Policy`.
- **Compression is a side channel** (BREACH): do not compress responses that reflect attacker-controlled input alongside a secret, or disable compression on authenticated dynamic responses.
- **Error responses are an attack surface:** return a stable code plus a correlation id; log the detail server-side with a bounded, structured field set.

## Outbound requests and SSRF

Any URL that originates from a user (webhook target, image proxy, import-by-URL) is an SSRF primitive. `[ASVS]`

- **Allowlist scheme and host**; resolve and reject private/link-local/loopback ranges after DNS resolution, then **pin the validated IP** with `reqwest::ClientBuilder::resolve`/`resolve_to_addrs` or a validating custom `dns_resolver` so the client cannot re-resolve to an internal address; revalidate every redirect. A blocklist of `127.0.0.1` misses `169.254.169.254`, `[::1]`, and DNS rebinding.
- **Disable automatic redirects** (`redirect::Policy::none()`) or re-validate each hop; set a total timeout and a response-size cap by streaming, not by trusting `Content-Length`.
- **Do not forward inbound credentials** to a user-supplied host; use a dedicated egress identity and log the destination host (not the full URL, which may carry a token).
- **Prefer egress-proxy/allowlist at the network layer** for anything that must call arbitrary customer endpoints — application checks complement, never replace, network policy.

## Paths, files and SQL

- **Path traversal:** never join user input onto a base path and open it. Use `cap_std::fs::Dir::open` (capability handle; cannot escape its root), or canonicalize both base and target with `std::fs` and require `target.starts_with(&canonical_base)` while noting the check-to-open TOCTOU race. Lexically rejecting `..` is insufficient: a symlink inside the root can still point out.
- **Temp files:** create with `tempfile` (unpredictable name, `0600`), never `std::env::temp_dir().join(user_input)`.
- **SQL:** bind every value (`$1`), and build dynamic filters with `sqlx::QueryBuilder<Postgres>` that pushes bound parameters — never `format!` a predicate, even for an "internal" enum. Column/table names chosen from a fixed map, never from input.
- **Object storage:** presigned URLs are authorization grants; scope them to one key, one method, and minutes, and never log the signature.

## Auditing the attack surface

- **Track `unsafe` in the dependency graph** with `cargo geiger`; a step change is a supply-chain signal even when advisories are clean.
- **Run the policy scanners on every PR** — `cargo audit`, `cargo deny check`, `cargo vet` for crates you have reviewed (see [supply-chain.md](supply-chain.md#auditing-the-dependency-graph)).
- **Test the negative space:** an unauthenticated request to each route returns `401`; a wrong-tenant request returns `404` when the object's existence is secret (`403` only when it is public) and never data; an oversized body returns `413`; a hostile URL is refused. These are cheap integration tests and they catch the regression that matters.
- **Map findings to a standard** (OWASP ASVS) so "secure" is a checklist a reviewer can audit, not a claim. `[ASVS]`
