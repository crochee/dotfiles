**Load this reference when:** deploying the frontend, choosing cache headers, planning a rollback, wiring error/RUM monitoring, or deciding what "released" means for a static app.

## Environments and configuration

- **Build once, promote the artifact.** The bundle that passed CI is the bundle that reaches production; rebuilding per environment means the tested bytes are not the shipped bytes.
- **Runtime configuration where it must vary** (API base URL, feature defaults): a small `/config.json` fetched before boot, or server-injected `window.__CONFIG__`. `VITE_*` values are compiled in — fine for truly static values, wrong for per-environment URLs.
- **Environment validation at boot**: a missing required key fails loudly at startup, not on the first request in production.
- **Secrets never live in the client**; a value the browser needs is public by definition. See [security-and-privacy.md](security-and-privacy.md#tokens-and-sessions).

## Caching, the SPA's real deploy mechanism

| Asset | Header | Why |
|---|---|---|
| Hashed JS/CSS/fonts | `Cache-Control: public, max-age=31536000, immutable` | the name changes when the content does |
| `index.html` / route HTML | `Cache-Control: no-cache` (or `max-age=0, must-revalidate`) | it is the pointer to the current hashed assets |
| Images with stable names | `max-age=86400, stale-while-revalidate=604800` | tolerate staleness, refresh in background |
| API responses | per endpoint, never `immutable` | they change |

**Cache headers are the deployment model.** A too-long HTML cache keeps users on a deleted bundle; a too-short asset cache re-downloads the app. The versioned filename is what makes the long cache safe.

## Deploy strategies

- **Atomic upload + pointer switch**: upload the new build to a versioned prefix, then update the routing/CDN to it. Rollback is pointing back; no rebuild.
- **Blue/green or a second environment** for the shell; useful when the CDN cannot do an instant switch.
- **Preview deployments per PR** (Vercel/Netlify/Cloudflare or an internal equivalent) — the cheapest way to review real rendering, and where design review should happen instead of on a screenshot.
- **Canary by percentage** is harder for static assets than for a server; the practical equivalent is a **feature flag** that turns the new flow on for a slice of users.
- **Smoke test after deploy**, not before: Playwright against the deployed URL, asserting the app boots, auth works, and the main route renders. A 20-line suite catches the "deployed with a missing env var" class.

## Feature flags

- **Every flag has an owner and an expiry date.** A flag without a removal plan is permanent branching and permanent test matrix.
- **Flags are read from server config**, not baked per build, or the kill switch requires a deploy.
- **Test both states**: a branch behind a flag that is never exercised in CI is untested code.
- **Kill switches** for third-party failures (payments, chat, recommendations): degrade to the static path instead of failing the page.
- **Clean up**: the flag removal PR is part of the feature's definition of done.

## Compatibility during a rollout

A frontend deploy and an API deploy are never simultaneous; for the minutes between them, both directions must work.

- **Tolerate both API shapes** during the rollout window: optional fields with defaults, unknown fields ignored, no assumption that a new field exists.
- **Version the endpoint** when the shape genuinely changes; a frontend pinned to `v2` keeps working while the server serves `v1` and `v2`.
- **Parse at the boundary** ([typescript-discipline.md](typescript-discipline.md#boundary-parsing-exhaustively)) so a missing field is a handled error, not `undefined` deep in a component.
- **Service worker**: if you ship one, a stale cache can pin users to an old build indefinitely; version the cache and force an update flow.

## Rollback

| Change | Rollback |
|---|---|
| UI code | re-point to the previous build (seconds) |
| Feature flag | flip off (seconds) |
| Third-party config | revert the config deploy |
| Cache headers | cannot be undone for users who already cached; wait out the TTL or change the URL |
| Service worker | requires an update path; test the "old client, new server" case |
| Data written by the new UI | server-side compatibility or a migration; the client cannot undo it |

Write the rollback step into the release notes; "we can always roll back" is a plan, not a capability.

## Monitoring

- **Error tracking** (Sentry or equivalent) with release tags, source maps uploaded privately, and a `beforeSend` scrubber for PII ([security-and-privacy.md](security-and-privacy.md#privacy)).
- **RUM** for LCP/INP/CLS by route and device class ([performance.md](performance.md#measurement-and-monitoring)).
- **Alert on user-visible symptoms**: JS error rate per release, chunk-load failures (the classic "new deploy, old HTML" symptom), auth failure rate, checkout completion drop.
- **Chunk-load errors are a deploy signal**: after a release, an old tab requests a deleted hash. The fix is a reload prompt, not a retry loop.
- **Session replay is opt-in and masked**; it is a debugging tool with a privacy cost.

## Release evidence

Keep with the release:

- the commit SHA and build id, and the artifact's content hash;
- the CI run that produced it (type, lint, unit, integration, a11y, visual, E2E);
- performance numbers for the changed routes;
- the smoke-test result against the deployed URL;
- the rollback command and the flag state.

An artifact without this list is a deploy nobody can explain three weeks later.

## Sources

| Tag | Source |
|---|---|
| `[MDN]` | MDN: HTTP caching — https://developer.mozilla.org/en-US/docs/Web/HTTP/Caching |
| `[CWV]` | web.dev: measuring in the field — https://web.dev/articles/vitals |
| `[PW]` | Playwright: test against a deployed URL — https://playwright.dev/docs/test-configuration |
