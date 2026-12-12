**Load this reference when:** rendering user content, setting security headers, choosing where tokens live, adding a third-party script, handling PII, or reviewing the client for attack surface.

## The client is hostile territory

Everything shipped to the browser is readable, modifiable and replayable. **A frontend enforces no authorization**: hiding a button is UX, not access control. Every check that matters runs on the server; the client's job is to not create new holes.

| Boundary | Threat | Control |
|---|---|---|
| Rendered user content | XSS | framework escaping + sanitise the exceptions |
| API calls | CSRF, token theft | SameSite cookies, httpOnly refresh, CSRF token |
| Third-party script | supply-chain XSS, data exfiltration | SRI, CSP, consent, minimal tags |
| `postMessage` | cross-origin injection | check `event.origin` and shape |
| Links | `javascript:` URL, open redirect | scheme allowlist, redirect allowlist |
| Client env | secret leakage | nothing secret in `VITE_*` |
| Dependencies | compromised package | lockfile, audit, provenance, no postinstall |

## XSS

React escapes text and attribute values; the holes are the deliberate escapes.

- **`dangerouslySetInnerHTML` is a code review trigger.** It must be fed by a sanitiser (`DOMPurify` with a config, server-side or at the edge), never by `fetch` output directly. Sanitising on the server is stronger: the client bundle can be tampered with.
- **Markdown**: render with a parser that disallows raw HTML (`react-markdown` without `rehype-raw`), and sanitise the result if HTML is allowed.
- **URLs are user input.** `javascript:` and `data:` in `<a href>` execute. Validate the scheme against `https:`/`mailto:`/relative before rendering; the same applies to `src`, `srcset`, `formAction`.
- **`target="_blank"` needs `rel="noopener noreferrer"`** (or `noopener`); otherwise the opened page gets `window.opener`.
- **Attribute injection via a component prop** (`style`, `className`) is not an XSS vector in React, but a component that spreads an unvalidated object onto a DOM node can pass event handlers or `dangerouslySetInnerHTML` through.
- **DOM sinks**: `innerHTML`, `outerHTML`, `insertAdjacentHTML`, `document.write`, `eval`, `new Function`. A lint rule (`react/no-danger` and a grep in review) keeps them visible.

## Content Security Policy

CSP is the defence that still works when an XSS slips through.

```text
Content-Security-Policy:
  default-src 'self';
  script-src 'self' 'nonce-{RANDOM}' 'strict-dynamic' https:;
  object-src 'none';
  base-uri 'self';
  frame-ancestors 'none';
  img-src 'self' data: https://cdn.example.com;
  connect-src 'self' https://api.example.com;
  style-src 'self' 'unsafe-inline';
  report-uri /csp-report
```

- **Roll out in report-only first**, fix the violations (`Report-Only` shows what would break), then enforce.
- **Nonce + `strict-dynamic`** is the modern shape for SSR; a static host can use hashes instead.
- **`frame-ancestors`** replaces `X-Frame-Options` for clickjacking (keep both for old browsers if you must).
- **Trusted Types** (`require-trusted-types-for 'script'`) turns every DOM sink into a typed API; adopt on a new codebase, migrate gradually on an old one.
- **Third-party origins are the hard part**: every allowed origin is code that can read what the page can.

## Tokens and sessions

| Storage | XSS reads it | CSRF | Verdict |
|---|---|---|---|
| `localStorage` access token | yes | no | avoid for long-lived credentials |
| Memory + refresh in `httpOnly` cookie | no (access token dies with tab) | refresh endpoint needs protection | **default for SPA + API** |
| `httpOnly` session cookie | no | yes, needs SameSite + CSRF token | default for server-rendered apps |

- **`httpOnly` + `Secure` + `SameSite=Lax`** on the refresh/session cookie; `SameSite=None` only when a cross-site embed genuinely requires it, and then with CSRF tokens.
- **OAuth in a SPA: authorization code + PKCE**, no implicit flow, exact `redirect_uri` match, `state` verified.
- **Never put a secret in the bundle** — an API key in `VITE_*` is public the moment it ships. Server-side proxies exist for this.
- **Logout is server-side**: revoke the refresh token/session; clearing client state is not logout.

## Third-party scripts

- **Every script tag is code with your origin's privileges.** Load only what has an owner and a reason; a tag manager is an unaudited code path.
- **`integrity` (SRI) + `crossorigin`** for pinned CDN assets.
- **`async`/`defer`** to keep them off the critical path; load analytics after interaction or with `requestIdleCallback`.
- **Consent**: analytics and marketing tags before consent are a legal risk in most jurisdictions; gate them on the consent state, not on page load.
- **Facades** for embeds (YouTube, maps): a static thumbnail plus a click that loads the iframe cuts third-party cost and tracking.

## `postMessage`, iframes, redirects

- **`postMessage`**: check `event.origin` against an allowlist and validate the payload shape; `"*"` as a target origin leaks the message to any framing document.
- **Iframes**: `sandbox` with the minimum tokens, `allow` for the specific features, and a CSP `frame-ancestors` on the embedded side.
- **Open redirect**: a `?next=` parameter accepted by the login flow must be validated against a same-origin/allowlist check; otherwise the login page becomes a phishing tool.
- **Client-side route guards are UX**; the server must authorize every request regardless of what the UI shows.

## Dependencies and supply chain

- **Lockfile committed, `--frozen-lockfile` in CI**, and a review of the lockfile diff in the PR (a new transitive dependency is a new risk).
- **`pnpm audit` / OSV scanning** in CI; an accepted advisory needs a written reason and an expiry.
- **Provenance**: prefer packages that publish attestations; `npm` provenance is checkable with `npm audit signatures`.
- **Typosquatting**: the name in the PR is worth one look — `react-dom` vs `reactdom`, `lodahs`.
- **Postinstall scripts** execute at install time with your user's privileges; in CI, `--ignore-scripts` (pnpm: `ignore-scripts=true`) where the build does not need them.
- **Dependency budget**: a new library needs a named reason; the bundle-size check is also a supply-chain check.

## Privacy

- **Error reports and analytics are PII sinks.** Scrub form values, URLs with tokens, and user identifiers before sending; configure the SDK's `beforeSend`.
- **Never send the full URL** to a third party — query strings carry emails, tokens and search terms.
- **Consent and retention** are product decisions with legal consequences; the engineering rule is that the data is not collected until the consent state allows it.
- **Session replay tools** record DOM and inputs; mask inputs and text by default, not by exception.
- **Local storage is not private**: on a shared device, everything persists. Cache only what the user would accept a colleague seeing.

## Review checklist `[OWASP]`

- [ ] No `dangerouslySetInnerHTML` without a sanitiser, or none at all.
- [ ] Every user-supplied URL has a scheme allowlist; `rel="noopener"` on `_blank`.
- [ ] CSP enforced (not only report-only) with `frame-ancestors` and `object-src 'none'`.
- [ ] Long-lived credentials are not in `localStorage`; cookies are `httpOnly`/`Secure`/`SameSite`.
- [ ] No secret in client env or source; source maps are not public.
- [ ] Third-party scripts have `integrity` or an owner, and are consent-gated.
- [ ] `postMessage` handlers validate origin and payload.
- [ ] Redirect targets are allowlisted.
- [ ] Error/analytics payloads are scrubbed of PII and tokens.
