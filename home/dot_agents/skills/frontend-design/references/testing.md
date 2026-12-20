**Load this reference when:** choosing a test layer for a frontend change, writing component or integration tests, setting up Vitest browser mode or MSW, deciding whether a case belongs in E2E, wiring visual/a11y/contract tests, or fixing a flaky suite.

## Contents

- [The trophy, not the pyramid](#the-trophy-not-the-pyramid)
- [The decision table: defect to layer](#the-decision-table-defect-to-layer)
- [Layer 0: types and lint](#layer-0-types-and-lint)
- [Unit: pure logic only](#unit-pure-logic-only)
- [Integration: the main body](#integration-the-main-body)
- [Network at the boundary: MSW](#network-at-the-boundary-msw)
- [Visual regression](#visual-regression)
- [E2E: the money path](#e2e-the-money-path)
- [Contract tests](#contract-tests)
- [External APIs you cannot run](#external-apis-you-cannot-run)
- [LLM APIs: non-deterministic output](#llm-apis-non-deterministic-output)
- [Accessibility tests](#accessibility-tests)
- [Type tests](#type-tests)
- [Mutation: do the assertions have teeth](#mutation-do-the-assertions-have-teeth)
- [Micro-frontend boundaries](#micro-frontend-boundaries)
- [What not to test](#what-not-to-test)
- [CI tiers and path triggers](#ci-tiers-and-path-triggers)
- [Flake policy](#flake-policy)
- [Command reference](#command-reference)

## The trophy, not the pyramid

Backend pyramids are shaped by dense logic. Frontend defects concentrate in **composition**: a hook that passes alone fails once a Router, a Theme provider and a query client wrap it; a component that renders passes until its empty state meets a stale cache. The budget therefore moves up:

> **static analysis at the base, integration as the body (~60–80% of the suite), a thin E2E top, unit tests for the pure-logic slice.**

The operating rule: **push each defect to the cheapest layer that can actually catch it.** A currency-rounding rule belongs in a unit test. "The checkout page renders the error state when the payment API 500s, with the retry button focused" belongs in an integration test. Only "sign in → add to cart → pay" deserves a browser E2E.

A test on the wrong layer is worse than none: it is green while the real composition fails.

## The decision table: defect to layer

| Defect class | Owning layer | Tool | Why there |
|---|---|---|---|
| Wrong shape, typo, missing case | Static | `tsc --noEmit` (TS 7), ESLint type-aware | Zero runtime cost; catches what a unit test would |
| Rounding, formatting, parsing, reducer transition | Unit | Vitest | Pure in/out, no DOM |
| Component renders, state changes, user interaction | Integration | Vitest browser mode + Testing Library | Real DOM, real events, real focus |
| Hook + provider + router together | Integration | `renderHook` inside the real provider tree | The composition is the risk |
| Request/response handling, serialization, error paths | Integration | MSW at the network boundary | The wiring executes; a module mock skips it |
| Layout, colour, spacing, z-index collapse | Visual | Storybook + screenshot diff | Pixel truth no assertion describes |
| Money path across pages and auth | E2E | Playwright | Only a real browser proves the journey |
| API field renamed by a backend team | Contract | Pact | Neither side's tests see the other |
| Third-party API with no sandbox | Integration stub + scheduled probe | MSW now; a nightly real call later | The wiring executes, and drift is *detected*, not blocked |
| LLM output wording or shape changed | Recorded replay + invariants | MSW fixtures + Zod `.safeParse()` | Shape and business rules hold; prose is never asserted |
| Contrast, focus, announcements, keyboard | Accessibility | axe + keyboard walk | Machine-checkable subset + human path |
| Public type contract narrowed | Type test | `tsd` / `expectTypeOf` | Compilation succeeds either way |
| Remote fails to load in the host shell | Cross-boundary E2E | Playwright against the host | Each remote's tests pass in isolation |
| An assertion that cannot fail | Mutation | `mutator` over the pure-logic slice | Coverage says the line ran; only a mutant says the assertion would notice |

## Layer 0: types and lint

The cheapest defect interception a frontend has, and the one most often weakened.

```jsonc
// tsconfig.base.json — non-negotiable
{
  "compilerOptions": {
    "strict": true,
    "noUncheckedIndexedAccess": true,
    "exactOptionalPropertyTypes": true,
    "noImplicitOverride": true,
    "noFallthroughCasesInSwitch": true,
    "verbatimModuleSyntax": true,
    "moduleResolution": "bundler",
    "skipLibCheck": false
  }
}
```

- **`strict` plus `noUncheckedIndexedAccess`** removes the two most common runtime `undefined` classes; `exactOptionalPropertyTypes` stops `{ a: undefined }` from passing as `{ a?: T }`.
- **Type-aware ESLint** (`typescript-eslint` with project service) is what catches `await` on a non-promise, floating promises, and `any` leaking through a generic.
- **TS 7 (`tsc`, the native compiler; 7.0 stable since July 2026, 7.1 RC as of Dec 2026)** is the current major; it type-checks far faster, so the "too slow to run on every save" excuse is gone. Pin the compiler per repo; a mixed toolchain produces different diagnostics.
- **CI runs it, not just the editor.** `tsc --noEmit` in the gate; an editor-only check is a suggestion.

## Unit: pure logic only

Vitest, no DOM, no providers.

```ts
import { describe, expect, it } from 'vitest'
import { formatMoney, parseAmount } from './money'

describe('formatMoney', () => {
  it('rounds half away from zero at the cent', () => {
    expect(formatMoney(1.005, 'USD')).toBe('$1.01')
  })
  it('rejects a negative quantity', () => {
    expect(() => parseAmount('-1')).toThrowError(/quantity/)
  })
})
```

Write a unit test when the function is **pure, deterministic, and has branch logic worth naming**. Do not write one for:

- a presentational component (its risk is composition — integration),
- a hook that needs a provider to run (`renderHook` inside the real tree is an integration test; outside it, you are testing a fiction),
- a one-line mapper that `tsc` already proves.

`renderHook` from Testing Library is fine — **when it wraps the same providers the app uses.** A hook tested bare and a hook tested in place are different claims; only the second one ships.

## Integration: the main body

Render a real subtree in a real browser, drive it like a user, intercept only the network.

```ts
// vitest.config.ts
import { defineConfig } from 'vitest/config'
import react from '@vitejs/plugin-react'

export default defineConfig({
  plugins: [react()],
  test: {
    browser: {
      enabled: true,
      provider: 'playwright',
      headless: true,
      instances: [{ browser: 'chromium' }],
    },
    setupFiles: ['./test/setup.ts'],
    restoreMocks: true,
  },
})
```

```tsx
// test/setup.ts — MSW for both node and browser mode
import { afterAll, afterEach, beforeAll } from 'vitest'
import { setupServer } from 'msw/node'
import { handlers } from '../src/mocks/handlers'

export const server = setupServer(...handlers)
beforeAll(() => server.listen({ onUnhandledRequest: 'error' }))
afterEach(() => server.resetHandlers())
afterAll(() => server.close())
```

```tsx
// checkout.test.tsx — providers are part of the test, not an afterthought
import { render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { MemoryRouter } from 'react-router'

function renderApp(ui: React.ReactNode) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={['/checkout']}>{ui}</MemoryRouter>
    </QueryClientProvider>,
  )
}

it('shows a retryable error when payment fails', async () => {
  server.use(http.post('/api/pay', () => HttpResponse.json({ error: 'declined' }, { status: 500 })))
  renderApp(<Checkout />)

  await userEvent.click(screen.getByRole('button', { name: /pay/i }))

  const alert = await screen.findByRole('alert')
  expect(alert).toHaveTextContent(/try again/i)
  expect(screen.getByRole('button', { name: /retry/i })).toHaveFocus()
})
```

Rules that keep this layer honest:

- **Query by role and accessible name**, then by label/text; `data-testid` is the last resort, and `container.querySelector` is not a query. `[TL]`
- **`userEvent`, not `fireEvent`.** It models real input, focus and pointer sequences; `fireEvent` skips the interactions that fail for users.
- **Await the assertion, not the render.** `findBy*` / `waitFor` with a real condition; a `setTimeout` in a test is a race with your own app.
- **Wrap the providers the app wraps** — router, query client, theme, i18n. That is the composition the test exists for.
- **Browser mode over jsdom** when the component uses layout, `IntersectionObserver`, real focus, CSS, or drag. jsdom implements no layout: `getBoundingClientRect` is zero, and a passing test proves nothing about what renders. `[VITEST]`
- **One behaviour per test**, named after the behaviour ("shows a retryable error"), not the implementation ("calls setError").

## Network at the boundary: MSW

`vi.mock('./api')` replaces the module, so the request building, the JSON shape, the status handling and the error mapping never run — exactly the wiring most likely to be wrong. MSW intercepts at the HTTP layer; the component's real client code executes against a fake server. `[MSW]`

```ts
// src/mocks/handlers.ts
import { http, HttpResponse } from 'msw'

export const handlers = [
  http.get('/api/cart', () => HttpResponse.json({ items: [], total: 0 })),
  http.post('/api/checkout', async ({ request }) => {
    const body = await request.json()
    if (!body) return HttpResponse.json({ error: 'empty' }, { status: 400 })
    return HttpResponse.json({ orderId: 'ord_1' }, { status: 201 })
  }),
]
```

- **`onUnhandledRequest: 'error'`** turns an unmocked call into a failure instead of a real network request in CI.
- **Override per test** with `server.use(...)`; reset afterwards so one test's failure mode never leaks into the next.
- **The same handlers power Storybook and the dev server**, so the fake data is one definition, not three.
- **MSW does not validate the contract** — it validates the frontend's behaviour *given* a response. That is what Pact is for.

## Visual regression

Screenshots catch what assertions cannot: a clipped label, a collapsed grid, a z-index accident, a token regression.

- **Cover the design system's core components and the key page states**, not every story. Screenshot suites rot at the edges and cost real time to maintain. `[SB]`
- **Storybook stories are the fixtures**; the Vitest addon or Chromatic takes the screenshots; Playwright's `expect(page).toHaveScreenshot()` covers page-level states the component harness cannot.
- **Commit the baselines** (or upload them to the hosted service). A baseline that lives only on one developer's machine guarantees "passes locally, fails in CI".
- **Determinism first:** fixed viewport, frozen clock, disabled animations, stable fonts, seeded data. A screenshot test that flakes on font loading trains the team to ignore it.
- **Review the diff, do not bulk-accept it.** The value is in the human look at the changed pixels.

## E2E: the money path

Playwright is the default for large suites: cross-browser, parallel workers, trace viewer, first-class CI. Cypress remains pleasant to debug but costs more CPU per test at scale.

```ts
// e2e/checkout.spec.ts
import { expect, test } from '@playwright/test'

test('a signed-in user can pay', async ({ page, request }) => {
  const res = await request.post('/api/test/seed', { data: { plan: 'pro' } })
  expect(res.ok()).toBeTruthy()

  await page.goto('/checkout')
  await page.getByRole('button', { name: /pay/i }).click()
  await expect(page.getByRole('heading', { name: /thank you/i })).toBeVisible()
})
```

- **Seed through the API**, not by clicking through the UI; a setup that uses the UI doubles the runtime and fails for the wrong reason.
- **Authenticate once, reuse `storageState`**; signing in through the form in every test is the most common E2E tax.
- **Never `waitForTimeout`.** Playwright auto-waits on actionability; assert on a user-visible condition.
- **Path-trigger the job** (`src/`, routes, API client, auth) and run the full matrix nightly. E2E on every PR for a docs change is pure cost.
- **Shard in CI** (`--shard=1/4`) and keep traces on failure; a trace is the debugging artifact, not a rerun.
- **Count them.** A suite of dozens of revenue journeys is credible; hundreds of E2E tests is an integration suite paying browser prices.

## Contract tests

MSW models *what the frontend thinks the API returns*. Pact checks *whether the provider actually does*.

| Need | Tool |
|---|---|
| Component behaviour under a given response | MSW |
| Two teams deploy independently and a field rename must fail a build | Pact (`@pact-foundation/pact`) |
| One provider, no separate consumer team | schema + golden fixtures at the boundary |

The flow: the consumer test records interactions into a pact file, publishes to a broker tagged with the branch, the provider's CI verifies every pact for that branch, and the release gate calls `can-i-deploy`. It is worth the machinery exactly when a backend can ship a breaking change without running your tests — not before.

## External APIs you cannot run

A third-party API you cannot start — no sandbox, no container, no control over its releases — splits
into three layers. Everything except the drift probe is a PR gate.

| Layer | Blocks the PR | What it proves | Tool |
|---|---|---|---|
| HTTP stub | Yes | URL building, headers, JSON, status and error mapping, retry; `429`/timeout/`5xx` sequences and record/replay | MSW at the network boundary; WireMock in a container for sequences |
| Consumer contract | Yes | The expectation you recorded still matches what you believe the API does | `@pact-foundation/pact` |
| Drift probe | No — scheduled | The provider still behaves as expected | A nightly request + `zod`/`ajv` + `oasdiff` |

- **MSW first.** `vi.mock('./api')` replaces the module that contains the wiring, so the request
  building, the JSON shape and the error mapping never run — exactly the code most likely to be
  wrong. MSW intercepts at the HTTP layer, so the real client executes against a fake server.
- **WireMock for what MSW makes awkward**: a `429` with `Retry-After`, a timeout, a `5xx` sequence, or
  recording a real interaction once and replaying it as a baseline. Recording is a snapshot, not a
  contract; re-record it when the provider changes.
- **Pact without provider verification is a recorded expectation, not a guarantee**: it catches your
  own refactor, not the provider's release. Commit the pact file and enable the provider side only
  when the provider runs it.
- **The probe is the only layer that sees drift.** A nightly Node (or Playwright `request`) job calls
  the real endpoint with a sandbox key, validates the body with the same `zod`/`ajv` schema the client
  uses, and alerts. Where a spec exists, `oasdiff breaking` between the last-good and current document
  is cheaper. Failure pages the owner; it never blocks a merge.
- **No PR touches the real endpoint**: rate limits and provider flakes would make the gate a coin flip.

## LLM APIs: non-deterministic output

An LLM reply is a sample, not a value: even `temperature=0` shifts between model versions. A literal comparison both misfires on rephrasing and, once loosened to `toContain`, stops noticing
type drift. Validate the **invariant**; treat provider failure as its own risk.

| Layer | Blocks the PR | What it proves | Tool |
|---|---|---|---|
| Record/replay | Yes | The real SDK, fetch and streaming path run offline and deterministically | MSW handlers over committed JSON/SSE fixtures |
| Protocol stub | Yes | Request shape, headers, error branches | MSW handlers in the OpenAI/Anthropic wire format |
| Invariants | Yes | Shape and business rules hold, not wording | Zod `.safeParse()` + explicit checks |
| Resilience | Yes, or a dedicated suite | `429`/`5xx`/timeout/stream cut → retry, bounded backoff, degrade, fail closed | MSW `HttpResponse.json(..., { status: 429 })`, `delay()`, `HttpResponse.error()`, a stream that errors mid-body |
| Drift probe | No — scheduled | The provider still matches the schema | A nightly Node job + the same Zod schema |

- **Record once, replay forever.** Capture the response JSON (and the SSE frames) into committed
  fixtures and replay them through MSW. Mastra's `@internal/llm-recorder` is prior art for the pattern,
  not a public dependency; a small recorder script plus MSW handlers is the portable version.
- **Validate the invariant, not the prose.** Parse with the same Zod schema the client uses, then check
  the business rule (non-negative amount, conserved total, the action actually invoked); reject
  system-prompt leakage and unknown fields where the contract is closed.
- **Pin the model id** in the fixture; "same input, same output" was never a guarantee.
- **Resilience is a separate layer.** Fail twice then succeed and assert the attempt count; with fake
  timers, assert the backoff is bounded; a truncated SSE stream must surface as an error, not a partial
  success.
- **Generate inputs, never expected outputs** — `fast-check` drives the invariant.
- **The nightly probe is the only signal of provider drift**; it alerts, never blocks.

## Accessibility tests

Two mechanisms, neither sufficient alone:

- **axe** (via `@axe-core/playwright`, or `vitest-axe` in integration tests) catches a subset of WCAG: missing names, bad ARIA, contrast on simple backgrounds, duplicate ids.
- **A keyboard walk** catches the rest: focus order, focus trapping in dialogs, focus return, skip links, custom widgets that look right and behave wrong.

**Baseline ratchet:** a legacy app has violations. Record the current set, fail the build only on **new** ones, and burn the baseline down on a schedule. A gate that is always red gets bypassed, and then there is no gate.

```ts
const results = await new AxeBuilder({ page }).analyze()
const known = new Set(JSON.parse(await readFile('a11y-baseline.json', 'utf8')))
const added = results.violations.filter((v) => !known.has(v.id))
expect(added).toEqual([])
```

## Type tests

`tsc` proves the code compiles. It does not prove that a **public type stayed usable**: a generic can be narrowed, a parameter made required, an overload removed, and consumers break at their next install.

`tsd` asserts the contract directly:

```ts
import { expectTypeOf } from 'tsd'
import type { ButtonProps } from '../src'

expectTypeOf<ButtonProps['variant']>().toEqualTypeOf<'primary' | 'secondary' | 'ghost'>()
// @ts-expect-error — `size` must not accept arbitrary strings
const bad: ButtonProps = { size: 'huge' }
```

Use it for a component library or a package another team imports. Inside one app, `tsc` plus a reviewed `index.ts` is enough.

## Mutation: do the assertions have teeth

Coverage says a line ran. Only a mutant says the assertion would notice if it were wrong. `mutator` (installed beside `crapper` and `dryer`) rewrites operators and literals in `.ts`, `.tsx`, `.mts`, `.cts`, `.js`, `.jsx`, `.mjs` and `.cjs` in place and runs the suite once per mutant in a symlink overlay, leaving the working tree untouched:

```bash
mutator --scan src/lib/                  # sites per function, no test runs
mutator --changed                        # only files git reports as added or modified
mutator src/lib/money.ts --lines 12,13   # one function's sites
mutator --changed --test-command "npx vitest run --project=unit"
```

- **Keep mutants on the unit project.** The default command is `npm test` at the nearest `package.json`, and a browser-mode integration suite per mutant is minutes per site. Mutate the pure-logic slice — formatters, reducers, parsers, guards — where a unit test is the owning layer.
- **Exit codes:** `2` the baseline suite failed and nothing was recorded, `3` at least one mutant survived, `0` every executed mutant died *or nothing ran*.
- **A kill is a failed test command, not an assertion:** a mutant that breaks the build or an import, or that hangs past the timeout (10× the baseline, minimum 2 s), is recorded `killed`. Under `strict`, a type error inside the project's test command kills mutants no assertion would have caught.
- **Uncovered sites never run** and stay out of the score; coverage comes from `npm run coverage`, Vitest or c8 unless `--reuse-coverage` reads a report already on disk. A run whose coverage command collected nothing reports every site uncovered and still exits `0`.
- **What it mutates:** `??` → `||`, `?.` removal, `===`/`!==`, `&&`/`||`, arithmetic and comparison swaps, `!` removal, `true`/`false`, `0`/`1`. Literals inside type positions are never mutated, and it never deletes a statement — a missing branch survives it.
- **Survivors are the work:** write the test that fails on that mutant and re-run `--lines`, or record it as equivalent. `.metrics/mutate` keeps killed outcomes for unchanged functions, so a rerun costs only survivors plus rewritten functions.

## Micro-frontend boundaries

Module Federation moves failure to the seams: a remote's entry moves, an event payload changes, its CSS leaks into the host. Each remote's own suite is green while the host is broken.

- **Every remote runs standalone** (its own dev server, its own integration tests, its own E2E for its journeys) — a remote that only works inside the host cannot be developed or tested independently.
- **Keep a small cross-boundary Playwright suite**: the host loads each remote, the theme applies, one event crosses the boundary, and a remote failure degrades to a visible error rather than a blank region.
- **Version the shared contract** (module federation shared deps and the event payloads) and treat a change as an API change with a contract test.

## What not to test

- **That a component renders** with no assertion about behaviour — `expect(container).toBeTruthy()` is a smoke test for the test runner.
- **Implementation details** — internal state names, call counts of a hook you own, CSS classes (`toHaveClass('mt-4')` pins the styling approach, not the design).
- **Third-party libraries** — React, the router, the design system underneath you.
- **Snapshot tests of whole component trees** — they fail on every unrelated change and get accepted blindly. (Screenshot diffing is the deliberate, scoped version of this.)
- **Every branch of a presentational component** to raise coverage. Coverage is a map of what ran, not a measure of confidence.

## CI tiers and path triggers

| Tier | Runs | Budget |
|---|---|---|
| **Local / pre-commit** | `tsc --noEmit` on affected packages, ESLint on staged files, unit tests | seconds |
| **Every PR** | full type-check, lint, Vitest unit **+ integration**, axe baseline diff, visual tests for changed components | < 10 min |
| **Merge / nightly** | Playwright E2E (sharded), full visual regression, Pact verification, dependency audit | < 30 min |
| **Pre-release** | cross-browser E2E (Chromium/Firefox/WebKit), manual assistive-technology spot check, bundle budget check | nightly or manual |

Path filters in the workflow do the rest: `src/**`, route config, auth, API client trigger E2E; docs and pure-style changes skip it. A full E2E run on a README edit is the fastest way to make people ignore CI.

## Flake policy

Frontend E2E is intrinsically timing-sensitive; the answer is isolation, not retries.

- **Quarantine** a flaky test (`test.fixme` in a `quarantine/` project or a tag the gate excludes) with a linked issue, an owner, and a fix date.
- **Never** "rerun until green" as a habit. `retries: 1` in CI is acceptable to absorb infrastructure noise; using it to mask an app race turns the signal off for everyone.
- **A flake is a finding**: the same race that made the test fail will, under load, make the page fail for a user.

## Command reference

| Command | Purpose |
|---|---|
| `tsc --noEmit` | full type gate; TS 7 is fast enough for every PR |
| `eslint . --max-warnings 0` | lint gate, type-aware rules included |
| `vitest` | unit + integration (browser mode per config) |
| `vitest --project=unit` / `--project=browser` | split projects when both exist |
| `vitest --coverage` | coverage map; not a target |
| `vitest --ui` | debug a failing component test interactively |
| `storybook dev` / `storybook build` | component workbench and static build for visual tests |
| `playwright test` | E2E |
| `playwright test --shard=1/4` | CI sharding |
| `playwright show-trace trace.zip` | debug a failed run |
| `npx @axe-core/cli http://127.0.0.1:3000` | surface scan without a test harness |
| `tsd` | type-contract assertions |
| `mutator --scan src/lib/` | list mutation sites per function, no test runs |
| `mutator --changed --test-command "npx vitest run --project=unit"` | mutate the diff, run the unit project per mutant |
