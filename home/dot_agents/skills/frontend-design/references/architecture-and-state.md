**Load this reference when:** choosing a rendering model, laying out a large app, deciding where state lives, wiring data fetching, defining feature boundaries, or splitting into micro-frontends.

## Rendering model first

Everything downstream — data fetching, caching, auth, tests — depends on where the HTML is produced.

| Model | Content rendered | Best for | Cost |
|---|---|---|---|
| Static (SSG/ISR) | build time | marketing, docs, catalogues | rebuild or revalidate to change |
| Server components (RSC) | per request on the server | content routes, dashboards with server data | server runtime; client boundary discipline |
| SSR (classic) | per request, hydrated | SEO + interactivity without RSC | hydration cost; server load |
| Client-only SPA | in the browser | logged-in tools, no SEO, offline-first | slow first paint; JS required |

- **A product usually needs two models**, not one: public pages static or RSC, the authenticated app client-rendered (or RSC with a thin client shell). Decide per route group, not per app.
- **The boundary is explicit in RSC.** `"use client"` marks the edge of the interactive tree; everything imported below it ships to the browser. A server component cannot hold state, effects, or browser APIs; a client component cannot `await` a database.
- **State the choice in a sentence** in the repo (`docs/architecture.md`): "marketing: SSG; /app: RSC with client islands; no SPA fallback."

## Layout: features, not layers

```text
src/
├── app/                      # routes only: layout, page, loading, error, not-found
│   ├── (marketing)/page.tsx
│   └── app/(dashboard)/orders/[id]/page.tsx
├── features/orders/          # one folder per capability
│   ├── api.ts                # queries, mutations, keys
│   ├── components/
│   ├── model.ts              # types + pure logic
│   ├── index.ts              # the only public entry
│   └── orders.test.tsx
├── components/ui/            # design-system primitives, no business logic
├── lib/                      # http client, env, formatting, analytics
└── test/                     # setup, msw handlers, factories
```

- **Routes compose; features own behaviour.** A page file imports a feature; it does not contain business logic that another route also needs.
- **`components/ui` is presentation only** — it takes props and renders; it never fetches, never reads a global store.
- **A feature exposes `index.ts`** and nothing else: deep imports (`features/orders/internal/...`) turn every internal file into an accidental API.
- **Colocation beats a type-based tree.** `orders/api.ts` next to `orders/components/` beats `services/`, `hooks/`, `types/` directories that force a five-file walk per change.
- **Barrel files cost.** An `index.ts` that re-exports a whole feature defeats code splitting and creates cycles; export the public surface, not everything.

## The state taxonomy

Most "state management" bugs are a value stored in two places, or stored where it cannot survive the event that needs it.

| Kind | Owner | Lifetime | Wrong placement |
|---|---|---|---|
| Server data | query cache (TanStack Query) or RSC props | until invalidated | `useState` copy, global store duplicate |
| URL | search params / path | reload, share, back | component state for filters |
| Form draft | form library, keyed by entity id | the flow | global store |
| Transient UI | component state | unmount | a global store because "it might be needed" |
| Cross-island UI | Zustand/Jotai slice | session | React context across the whole app |
| Preferences | store + `localStorage` | sessions | server round-trip per read |

Rules:

- **Server data has one owner: the cache.** Copying a query result into `useState` creates a second truth that never refetches; derive with `select` instead.
- **If it should survive a refresh or a share, it belongs in the URL.** Filters, sort, tab, pagination, selected id.
- **Lift state only to the lowest common ancestor** that needs it; a context at the app root re-renders everything below it when it changes.
- **A global store is for cross-island client state**, not a parking lot for server responses. If a value comes from an API, it is query state.
- **Derive, do not sync.** `useEffect` that mirrors one state into another is a bug with a name (`setState` in an effect); compute during render or use `useSyncExternalStore`.

## Data fetching

```ts
// features/orders/api.ts
import { queryOptions, useQuery } from '@tanstack/react-query'
import { z } from 'zod'
import { http } from '@/lib/http'

const Order = z.object({ id: z.string(), total: z.number(), status: z.enum(['open', 'paid']) })

export const orderQuery = (id: string) =>
  queryOptions({
    queryKey: ['order', id],
    queryFn: async () => Order.parse(await http.get(`/orders/${id}`)),
    staleTime: 30_000,
  })

export function useOrder(id: string) {
  return useQuery(orderQuery(id))
}
```

- **Keys are hierarchical and serialisable** (`['orders', { status }]`); every mutation invalidates by prefix (`['orders']`), never by a hand-listed set that drifts.
- **`staleTime` is a product decision.** Zero means "always refetch on mount"; a screen that flashes a spinner on every tab switch has a caching bug, not a loading bug.
- **Parse at the boundary.** `Order.parse` turns a shape mismatch into an error at the edge instead of `undefined` inside a component three layers down.
- **Mutations own their invalidation**: `onSuccess` invalidates the affected keys; optimistic updates roll back in `onError`.
- **RSC fetches share the request** (dedupe via cache); do not fetch the same data again in a client component on mount — pass it down as the initial value.
- **No `useEffect` fetching.** An effect that sets state from a fetch is a waterfall with a race condition; the query library exists precisely to encode the retry, abort and cache semantics.

## Routing and boundaries

- **Route-level `loading`, `error`, `not-found`** files are the framework's composition seam; implement all three per route group, or the app has one global spinner and one global crash page.
- **Error boundaries per region**, not one at the root: a broken sidebar must not blank the page.
- **Suspense boundaries where a skeleton is acceptable**; a `fallback` that shifts layout is a CLS bug.
- **Route loaders/RSC prefetch** warm the cache before navigation; without it, every navigation is a request waterfall.
- **Deep links are part of the contract**: every list state (filter, sort, page) reproducible from the URL; a screen that cannot be linked cannot be debugged or shared.

## Component API design

| Need | API |
|---|---|
| Content and structure vary | `children` + slots, not a `type` prop |
| Finite visual variants from the design system | a `variant` union, typed, not free strings |
| Controlled + uncontrolled | `value`/`onChange` plus a documented uncontrolled default |
| Render as a different element | `asChild`/`as` with the right generic constraint, not a wrapper soup |
| Async action state | a single `status` union (`idle | pending | success | error`) instead of three booleans |

Three booleans that can contradict each other (`isLoading`, `isError`, `isEmpty`) are a state machine written as flags. A discriminated union makes the impossible states unrepresentable and the component's branches exhaustive.

## Micro-frontends

Adopt only when independent deployment is a real requirement — separate teams with separate release cadences — not because the codebase is large.

- **Module Federation** shares a runtime and lets a host load remotes; the host owns the shell, routing and cross-cutting concerns.
- **Each remote must run standalone**: its own dev server, its own tests, its own deploy. A remote that only renders inside the host cannot be owned by a team.
- **Shared dependencies** (React, the design system) are declared as shared singletons; two React copies in one page break hooks in ways that look like a component bug.
- **Cross-boundary behaviour needs its own tests** — see [testing.md](testing.md#micro-frontend-boundaries).
- **Style isolation**: CSS Modules or a scoped layer; global resets in a remote leak into the host.

## Internationalisation and bidirectional layout

A string table added late touches every component; a logical-property migration added late touches every stylesheet. Decide both before the first screen ships.

- **Message catalogues, not concatenation.** ICU messages (`react-intl`/FormatJS, or i18next with the ICU plugin) express plurals and gender: `{count, plural, one {# item} other {# items}}`. `count === 1 ? 'item' : 'items'` is wrong in most languages, and interpolating fragments breaks word order.
- **`Intl` for every date, number, currency and relative time.** `new Intl.NumberFormat(locale, { style: 'currency', currency }).format(cents / 100)` — a hand-rolled formatter is a locale bug waiting for the first user abroad. Store timestamps in UTC, render in the user's zone.
- **Keys are stable identifiers**, colocated with the feature (`features/orders/messages.en.json`), not the English sentence: using source text as a key makes a copy edit a breaking change.
- **Missing keys fail the build**, at least in CI; falling back to the key name in production is a visible defect.
- **Pseudo-localisation** (`[!!! Ŝéñd !!!]`) in a dev locale catches truncation, hardcoded strings and unwrapped literals before a translator sees them.
- **Layout must expand ~40%.** German and Russian are longer; fixed-width buttons and `white-space: nowrap` on labels break first.
- **RTL is a layout mode, not a translation.** Use logical properties (`margin-inline-start`, `padding-inline`, `inset-inline-start`), set `dir` on `<html>`, and mirror only directional icons (chevrons, arrows) — never logos or media controls.
- **Fonts per script**: a Latin-only display face falls back badly for CJK or Arabic; subset and declare fallbacks.
- **Hydration must agree on locale and timezone** between server and client, or the first render mismatches; read them from a cookie or the request, not `navigator` during render.
- **Test one non-English, RTL locale** in the integration suite: it catches hardcoded strings, wrong direction and layout overflow in a single test.

## Anti-patterns worth naming

| Smell | Why it hurts |
|---|---|
| `useEffect` that syncs state A into state B | double renders, stale closures, loops |
| Server data mirrored into a store | two truths, no refetch, stale after mutation |
| A context at the root holding fast-changing state | every consumer re-renders |
| `index.ts` barrels across a feature | cycles and broken code splitting |
| `components/ui` importing a feature | the design system becomes unshippable on its own |
| One error boundary at the root | one failure blanks the app |
| Filters in `useState` | unshareable, unreproducible, back button broken |

## Sources

| Tag | Source |
|---|---|
| `[REACT]` | React docs: server components, Suspense, state — https://react.dev/ |
| `[MDN]` | MDN: URL, history, storage APIs — https://developer.mozilla.org/ |
| `[VITE]` | Vite: code splitting and module graph — https://vite.dev/guide/ |
| `[ICU]` | Unicode ICU message format — https://unicode-org.github.io/icu/userguide/format_parse/messages/ |
