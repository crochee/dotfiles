---
name: frontend-design
description: "Produces a screen a user can finish a job on and a frontend that survives scale: flow and five-state coverage, a token-driven visual system, strict TypeScript, state and data architecture, the testing trophy, WCAG 2.2 AA, performance budgets and scored audits. Use when planning UX, building a design system or component library with Tailwind or CSS, implementing React/Next/Vite apps, choosing a test layer (Vitest, Testing Library, Playwright) or replaying an LLM response, fixing a templated or inaccessible UI, auditing accessibility, or reviewing a large TypeScript codebase. Not for backend or API contracts, or formal conformance statements (VPAT/ACR). 中文：UX 流程、设计系统、组件实现、状态与数据架构、前端测试抉择、可访问性、性能预算、界面审计。"
license: MIT
metadata:
  version: "2.4.0"
---

# Frontend Design & Engineering

Two failure modes ship broken products. A screen nobody can finish a job on, and a codebase that renders that screen but cannot be changed without breaking it. This skill covers both: **design evidence** (flows, tokens, audit scores) and **engineering evidence** (types, boundaries, tests, budgets) for every claim.

The risk profile differs from backend work. In Rust or Go the compiler removes whole classes of defects; here it does not. A `useAuth` hook that passes alone can fail once a Router and a Theme provider wrap it. **The defect lives in the composition**, which is why the test budget moves up a layer, and why static types plus a real browser carry more weight than a thick unit suite.

## When to Use

Name the mode before starting; the deliverable differs.

| Mode | You produce |
|---|---|
| **UX** | user, job, journey, five states, IA, wireframe specs — no runtime needed |
| **Generate** | direction, tokens, composed components, preview, with engineering defaults applied |
| **Build** | a feature: rendering model, state placement, data layer, components, tests |
| **Review** | a codebase: type boundaries, state, test layers, a11y, performance, security |
| **Audit** | a scored interface: 10 visual dimensions, 6 UX dimensions, ranked fixes |
| **AI-slop** | generic patterns found and replaced, structural or stylistic |

Audit and AI-slop need an observable surface: render it, or mark visual dimensions `not scored`. A formal conformance claim (VPAT/ACR) is a different job. Throwaway UI variants are separate work: build them, throw them away, keep what they taught.

## Workflow

1. **Map product context and the rendering model.** Who completes what, and where it runs: server-rendered, static, client-only, or mixed. *Exit:* one sentence names the user, the job, the success signal, and the rendering model. → [ux-flows.md](references/ux-flows.md), [architecture-and-state.md](references/architecture-and-state.md)
2. **Model flows and five states.** Journey, then per screen: empty, loading, error, partial, no-permission. *Exit:* every state has an owner — implemented, explicitly out of scope with a reason, or a recorded gap. → [ux-flows.md](references/ux-flows.md)
3. **IA and wireframes.** Navigation, page inventory, one spec per screen: content priority, primary action, responsive collapse, states. *Exit:* an implementer builds without asking what dominates or what happens while loading. → [ia-wireframes.md](references/ia-wireframes.md)
4. **Type and module boundaries first.** `strict` on, boundary schemas at every I/O edge, exported types treated as contracts. *Exit:* `tsc --noEmit` clean, no `any` in new code, every external payload parsed. → [typescript-discipline.md](references/typescript-discipline.md)
5. **Place state and data deliberately.** Server state in the query cache, URL state in the URL, form state in the form, UI state local; no duplicated source. *Exit:* a table names each piece of state, its owner, and its lifetime. → [architecture-and-state.md](references/architecture-and-state.md)
6. **Visual direction and tokens.** One direction, `design-tokens.json` as the single source, components consume custom properties only. *Exit:* every colour, size, spacing, radius, shadow and duration resolves to a token; CSS matches JSON. → [design-tokens.md](references/design-tokens.md)
7. **Compose and implement accessibly.** Semantic elements first, focus managed, reduced motion honoured, states reachable in the build. *Exit:* keyboard path complete, no new axe violations against the committed baseline, every declared state reachable. → [react-patterns.md](references/react-patterns.md), [accessibility.md](references/accessibility.md)
8. **Test at the cheapest layer that catches the defect.** Integration is the main body; unit only for pure logic; E2E only for revenue journeys. *Exit:* every risk names its owning layer, and no assertion of browser behaviour runs in jsdom. → [testing.md](references/testing.md)
9. **Measure and ship.** Performance budget, error/RUM monitoring, CI gates, rollback. *Exit:* LCP/INP/CLS measured on a real build, budgets enforced in CI, release path written. → [performance.md](references/performance.md), [build-and-ci.md](references/build-and-ci.md), [shipping.md](references/shipping.md)

## Quick Decisions

| Decision | Default | Switch when |
|---|---|---|
| Rendering | Next.js App Router with server components for content routes | SPA on Vite when the product is a logged-in tool with no SEO story |
| Data fetching | TanStack Query on the client; server components for first paint | plain `fetch` + `use` in RSC trees, or framework loaders |
| Server state | query cache (single owner) | never copy it into `useState` or a global store |
| URL state | search params (filters, tabs, pagination) | local state only if it must not survive refresh |
| Client/UI state | component state, lifted minimally | Zustand/Jotai when several distant islands share it |
| Form state | React Hook Form + schema resolver | native form + `useActionState` for simple mutations |
| Styling | Tailwind 4 or CSS modules on the token layer | CSS-in-JS only with a measured need |
| Component API | composition (`children`/slots) before props explosion | a variant prop when the design system has finite variants |
| Memoisation | React Compiler enabled: write plain components | compiler absent, or a profile shows it missed: manual `memo` at that hotspot only |
| Test layer | integration (Testing Library + MSW in a real browser) | unit for pure logic; E2E for the money path |
| Type contract | exported types + `tsd` assertions | none — a public type without an assertion drifts |

| State kind | Owner | Survives |
|---|---|---|
| Server data | query cache (keys by resource + params) | navigation, refetch on focus |
| URL | search params | reload, share, back button |
| Form draft | form library, keyed by entity | navigation within the flow if declared |
| Transient UI | component state | unmount |
| App-wide preference | store + `localStorage` | sessions, hydrated carefully |

## Hard Floors

Pass/fail, not adjectives.

- **WCAG 2.2 AA contrast and keyboard operability** — every rendered pair meets its ratio; every control is keyboard-operable with a visible, unobscured focus indicator.
- **`prefers-reduced-motion` honoured** — implemented, not promised.
- **Performance budget, measured** — LCP ≤ 2.5 s and CLS ≤ 0.1 in the lab on a mid-tier profile, INP ≤ 200 ms in field data; a budget nobody measures is a wish.
- **Type discipline** — `strict`, no `any` in new code, external data parsed at the boundary.
- **Functional equivalence** — restyling changes no behaviour; component contracts and their tests are unchanged.
- **No clobbering of an existing token system** — extend it, or state the migration before replacing it.

**One direction per screen.** Brutal minimal, editorial, industrial, luxury, playful, geometric, retro-futurist, soft organic, maximalist — pick one and execute it cleanly. Two directions on one screen read as indecision.

| Element | Rule |
|---|---|
| Typography | a distinctive display face with a readable body face, or a deliberate system stack; ≥5 tokenised steps; measure 45–75 characters |
| Colour | one dominant field plus selective accents; the accent means one thing per screen; status colours reserved for status |
| Background | atmosphere where it serves content — not decoration on every surface |
| Layout | break the grid where composition gains hierarchy; whitespace is structure |

Composition choices are free **only** where they cost no contrast, focus visibility or target size.

## Token System

`design-tokens.json` is the single source of truth; CSS custom properties are generated from it or checked against it. Components consume custom properties only — a raw hex, `px` size or `ms` duration in a component is a defect. Dark mode is one `[data-theme="dark"]` override block in the token layer. Changing a value: edit JSON → regenerate CSS → re-check every pair → bump `meta.version`. → [design-tokens.md](references/design-tokens.md)

## Testing Shape

**The trophy, not the pyramid.** Static analysis at the base, integration as the main body (roughly 60–80% of the suite), a thin E2E top, and unit tests only for pure logic. The operating rule: **push each defect to the cheapest layer that can catch it.**

| Layer | Tool | Owns |
|---|---|---|
| Static | `tsc --noEmit` (TS 7), ESLint type-aware | shape, contracts, dead code, exhaustive switches |
| Unit | Vitest | pure functions, reducers, formatters, state machines |
| Integration | Vitest browser mode + Testing Library + MSW | composition: router, providers, hooks, network, error paths |
| Visual | Storybook + screenshot diff | layout and design-system regressions |
| E2E | Playwright | sign-up, login, checkout, payment — the money paths |
| Contract | Pact | the API shape two teams must agree on |
| Accessibility | axe + keyboard walk | conformance, including regressions from the baseline |

## Output Contract

State the directory used; defaults shown.

**UX mode** → `design/`: `flows.md`, `wireframes.md`, optional `usability-test.md`.

**Generate mode** → `design/`: the above plus `DESIGN.md`, `design-tokens.json`, `design-preview.html` (self-contained, no network).

**Build mode** → the feature's files at their final paths, plus:
- a state table (state → owner → lifetime) and the rendering-model decision;
- the test files, each labelled with the layer it belongs to and the defect it catches;
- the commands run and their quoted output.

**Review / Audit mode** → the scored tables (10 visual, 6 UX), the engineering findings (types, state, tests, a11y, perf, security), and a fix list ordered by impact ÷ effort (`path:line` for every finding).

**AI-slop mode** → the symptom table, same reference.

Every mode ends with evidence: contrast ratios per pair, the axe command and output, the keyboard walk result, and the performance measurement on a real build.

## References

| File | Load when |
|---|---|
| [references/ux-flows.md](references/ux-flows.md) | UX mode — jobs-to-be-done questions, journey template, five-state matrix, edge roles (new, returning, no-permission, offline). |
| [references/ia-wireframes.md](references/ia-wireframes.md) | Choosing a navigation pattern, the page inventory, a wireframe spec, form or error design. |
| [references/design-tokens.md](references/design-tokens.md) | Defining or auditing tokens — JSON shape, naming, CSS mapping, dark mode, contrast roles. |
| [references/design-audit.md](references/design-audit.md) | Scoring an interface, writing an audit or AI-slop report, WCAG 2.2 AA targets, verification commands. |
| [references/usability-testing.md](references/usability-testing.md) | Planning a usability test — 5-participant protocol, task scripts, observation sheet, severity. |
| [references/react-patterns.md](references/react-patterns.md) | Writing React components — accessible compound components, hooks, forms, dialogs, memoisation, code splitting. |
| [references/architecture-and-state.md](references/architecture-and-state.md) | Choosing a rendering model, routing and data fetching, the state taxonomy, feature folders, module boundaries, micro-frontends, internationalisation and RTL layout. |
| [references/typescript-discipline.md](references/typescript-discipline.md) | TypeScript at scale — `strict` flags, boundary parsing, exported-type contracts, `tsd`, exhaustive checks, TS 7 compiler. |
| [references/testing.md](references/testing.md) | **The test spine:** trophy allocation, Vitest browser mode, Testing Library, MSW, Playwright, visual and accessibility tests, Pact, third-party API stubs and drift probes, LLM replay with invariant assertions, CI tiers, flake policy, mutation of the pure-logic slice. |
| [references/accessibility.md](references/accessibility.md) | Engineering WCAG 2.2 AA — semantics, focus management, live regions, dialogs, forms, motion, axe baseline, keyboard testing. |
| [references/performance.md](references/performance.md) | Meeting Core Web Vitals — bundles, images, fonts, INP, React Compiler, RUM, motion budgets. |
| [references/build-and-ci.md](references/build-and-ci.md) | Toolchain and monorepo — pnpm/Turborepo, ESLint flat config, Vite/Next build, caching, CI tiers, release. |
| [references/security-and-privacy.md](references/security-and-privacy.md) | XSS/CSP/CSRF, token storage, third-party scripts, supply chain, PII in the client. |
| [references/shipping.md](references/shipping.md) | Deploying — environments, feature flags, error/RUM monitoring, rollback, release evidence. |
| [assets/ux-spec.template.md](assets/ux-spec.template.md) · [assets/usability-script.template.md](assets/usability-script.template.md) · [assets/DESIGN.md.template](assets/DESIGN.md.template) · [assets/design-tokens.template.json](assets/design-tokens.template.json) · [assets/design-preview.template.html](assets/design-preview.template.html) | Templates for UX and Generate modes. |

## Verification Checklist

**Types and architecture**

- [ ] `tsc --noEmit` clean under `strict`; no new `any`; external data parsed by a schema at the boundary.
- [ ] Every piece of state has one owner; no server response copied into `useState`/store.
- [ ] Exported types used by another package have `tsd` assertions (or the package is internal).
- [ ] Route-level code splitting in place; no barrel import pulling a route's modules into another.

**Behaviour and tests**

- [ ] Every screen's five states are implemented or explicitly out of scope.
- [ ] Each risk names its owning test layer; no browser-only behaviour asserted in jsdom.
- [ ] Network is intercepted at the boundary (MSW), not by mocking the API module.
- [ ] LLM replies come from committed MSW fixtures and pass a Zod schema plus the business rules; no test asserts the prose.
- [ ] E2E covers the money path only and is quarantined with an owner when flaky — never retried to green.

**Accessibility and performance**

- [ ] axe reports zero critical/serious, compared against the committed baseline.
- [ ] Keyboard walk completes the main journey; focus is visible, ordered, and returned after dialogs.
- [ ] Every declared pair meets 4.5:1 / 3:1; targets ≥ 24×24 px (44×44 for primary mobile).
- [ ] LCP ≤ 2.5 s and CLS ≤ 0.1 on a production build (lab, mid-tier profile); INP ≤ 200 ms from field data, since no lab tool reports it.
- [ ] `prefers-reduced-motion` removes non-essential motion; content still appears.

**Design and delivery**

- [ ] Every value resolves to a token; CSS matches JSON; dark mode is one override block.
- [ ] A screenshot of the real rendered surface was reviewed against the direction.
- [ ] Build output is reproducible from the lockfile; CI gate commands quoted.
- [ ] Release has a rollback path (flag, previous deployment) written down.

## Sources

| Tag | Source |
|---|---|
| `[WCAG]` | WCAG 2.2 — https://www.w3.org/TR/WCAG22/ |
| `[WAI]` | WAI-ARIA Authoring Practices — https://www.w3.org/WAI/ARIA/apg/ |
| `[MDN]` | MDN Web Docs — https://developer.mozilla.org/ |
| `[REACT]` | React docs (19.x, Compiler, RSC) — https://react.dev/ |
| `[TS]` | TypeScript docs and release notes — https://www.typescriptlang.org/docs/ |
| `[VITE]` | Vite docs — https://vite.dev/ |
| `[VITEST]` | Vitest docs (browser mode) — https://vitest.dev/ |
| `[TL]` | Testing Library principles — https://testing-library.com/docs/ |
| `[ICU]` | Unicode ICU message format — https://unicode-org.github.io/icu/userguide/format_parse/messages/ |
| `[MSW]` | Mock Service Worker — https://mswjs.io/ |
| `[PW]` | Playwright docs — https://playwright.dev/ |
| `[SB]` | Storybook docs — https://storybook.js.org/ |
| `[CWV]` | web.dev Core Web Vitals — https://web.dev/articles/vitals |
| `[OWASP]` | OWASP ASVS / Cheat Sheets — https://owasp.org/www-project-application-security-verification-standard/ |
| `[AXE]` | axe-core rules — https://github.com/dequelabs/axe-core |
| `[ESLINT]` | typescript-eslint typed rules — https://typescript-eslint.io/rules/ |
| `[LH]` | Lighthouse CI — https://github.com/GoogleChrome/lighthouse-ci |
| `[TURBO]` | Turborepo docs — https://turborepo.com/docs |
| `[PNPM]` | pnpm workspaces — https://pnpm.io/workspaces |
| `[ZOD]` | Zod — https://zod.dev/ |
| `[TS7]` | Announcing TypeScript 7.0 — https://devblogs.microsoft.com/typescript/announcing-typescript-7-0 |
