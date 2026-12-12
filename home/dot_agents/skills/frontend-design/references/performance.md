**Load this reference when:** a page is slow, a budget must be enforced in CI, LCP/INP/CLS regress, the bundle grows, or a motion sequence needs to stay off the main thread.

## Targets and where they come from

| Metric | Good | What it measures | Common cause of failure |
|---|---|---|---|
| LCP | ≤ 2.5 s | when the largest visible element rendered | render-blocking CSS/JS, slow TTFB, unoptimised hero image, font swap |
| INP | ≤ 200 ms | responsiveness across the visit | long tasks, heavy hydration, synchronous work in handlers |
| CLS | ≤ 0.1 | unexpected layout movement | images without dimensions, late fonts, injected banners, skeletons of the wrong size |
| TTFB | ≤ 800 ms | server/edge response | uncached SSR, slow upstream, no CDN |

**Field data beats lab data.** Lighthouse tells you what a clean laptop on fast Wi-Fi sees; `web-vitals` in production tells you what users get. Track both: field for truth, lab for reproducibility in CI.

## Budgets enforced, not aspirational

```jsonc
// lighthouserc.json — CI assertions on a production build
{
  "ci": {
    "collect": { "staticDistDir": "./dist", "numberOfRuns": 3 },
    "assert": {
      "assertions": {
        "categories:performance": ["error", { "minScore": 0.9 }],
        "largest-contentful-paint": ["error", { "maxNumericValue": 2500 }],
        "cumulative-layout-shift": ["error", { "maxNumericValue": 0.1 }],
        "total-blocking-time": ["warn", { "maxNumericValue": 200 }]
      }
    }
  }
}
```

- **A budget is a CI failure**, on a built artifact served like production (`staticDistDir`, throttled, mobile profile). A budget in a doc is a wish.
- **Watch the JS budget per route**, not only the total: `size-limit` or `rollup-plugin-visualizer` in CI, failing when a route's initial JS crosses the line.
- **Run it on the real build with real fonts and real images.** A Lighthouse run against the dev server measures the dev server.

## LCP

- **Preload the hero image** and set `fetchpriority="high"`; do not lazy-load the element that defines LCP.
- **Serve AVIF/WebP with `srcset`/`sizes`** so a phone does not download a 2400 px JPEG.
- **Inline critical CSS, defer the rest.** A render-blocking stylesheet from a third-party CDN is an LCP cliff.
- **Fonts:** `font-display: swap` plus preload for the one face above the fold; self-host and subset. A 300 KB webfont blocks text and often the LCP element.
- **TTFB first.** If the HTML arrives in 2 s, no amount of image optimisation saves the metric: cache the route, stream the shell, or move rendering to the edge.

## INP

INP measures the interaction, not the page load; it fails on main-thread work that runs *during* an interaction.

- **Break long tasks.** Yield before non-urgent work: `await scheduler.yield()` where supported, `setTimeout(0)` as the fallback. A 600 ms render on click is a 600 ms INP.
- **Start transitions instead of blocking.** `startTransition` (and React 19's async transitions) let urgent input render first; a filter that freezes typing is a transition waiting to happen.
- **Virtualise long lists**; rendering 5 000 rows on mount is a long task no memoisation fixes.
- **Hydration is a long task.** Ship less client JS: server components for static content, `"use client"` only around the interactive island, dynamic import for heavy widgets (editors, charts, maps).
- **Third parties run on your thread.** A tag manager, chat widget or A/B tool is a long task you did not write; load it after interaction or use a facade.
- **Debounce is not a fix** for a slow render; it hides the first interaction's cost and delays the last.

## CLS

- **Reserve space**: `width`/`height` or `aspect-ratio` on every image and video, `min-height` on ad/embed slots.
- **Skeletons match the final layout**; a 40 px spinner replaced by a 300 px card is a shift.
- **Fonts**: `size-adjust`/`ascent-override` on the fallback stack so the swap does not reflow.
- **Never inject a banner above existing content** after render; use a fixed overlay or reserve the space.
- **Animate `transform`/`opacity`**, never `top`/`height`/`width` in a transition that runs on a real interaction.

## Bundle and dependency cost

| Lever | Effect |
|---|---|
| Route-level splitting | the initial bundle is one route, not the app |
| Avoid barrels (`index.ts` re-exporting a feature) | prevents pulling half the app into a chunk |
| `import { x } from 'lodash-es'` vs `from 'lodash'` | tree-shaking works only with ESM |
| Dynamic `import()` for heavy widgets | editor, chart, map, PDF — load on demand |
| Check the dependency before adding it | a date library for one format is 20 KB of your budget |
| `"use client"` at the leaf | each boundary ships its subtree to the browser |
| Compress with Brotli at the CDN | 20–30% smaller than gzip |

Measure with `rollup-plugin-visualizer` (Vite) or the framework bundle analyzer; a number in a PR comment is what makes growth visible.

## React Compiler

The compiler memoises components and hooks automatically, removing most hand-written `useMemo`/`useCallback`.

- **It does not make slow code fast.** It removes re-render work; it does not shrink bundles, cut network, or split routes.
- **Do not add manual memoisation by default.** Keep `memo`/`useMemo` only where a profile shows a cost the compiler did not remove, and delete it when the compiler covers the case.
- **Opt out locally** (`"use no memo"`) for a component whose behaviour depends on referential identity in a way the compiler changes; document why.
- **Verify with a profile**, not with a hunch: React DevTools Profiler before/after on the same interaction.

## Motion that stays cheap

- Animate `transform` and `opacity` only; both run on the compositor. Animating `width`, `top`, `filter` or `box-shadow` triggers layout or paint every frame.
- **`will-change` sparingly** — it promotes a layer and costs memory; a page with fifty promoted layers is slower.
- **Respect `prefers-reduced-motion`** and keep durations in tokens; a 600 ms entrance on every navigation is perceived as lag.
- **View Transitions** (React 19.3 `<ViewTransition>`, or the CSS API) for route-level continuity, with a non-animated fallback.

## Measurement and monitoring

- **RUM from real users**: `web-vitals` reporting LCP/INP/CLS with attribution (element, route, device class), sampled.
- **Alert on the p75, per route**, not on the average of the whole site — one heavy route hides behind the homepage.
- **Track bundle size per release** and diff it; a 40 KB regression per PR is how a 300 KB app becomes 1 MB.
- **Performance review is part of the PR**, not a quarterly audit: the budget check is the enforcement.

## Sources

| Tag | Source |
|---|---|
| `[CWV]` | web.dev Core Web Vitals — https://web.dev/articles/vitals |
| `[MDN]` | MDN: resource hints, image formats, `prefers-reduced-motion` — https://developer.mozilla.org/ |
| `[REACT]` | React docs: transitions, Suspense, compiler — https://react.dev/ |
| `[LH]` | Lighthouse CI assertions — https://github.com/GoogleChrome/lighthouse-ci |
