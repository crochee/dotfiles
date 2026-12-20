**Load this reference when:** setting up a monorepo, choosing a package manager or bundler, configuring lint and type-check in CI, or making a build reproducible.

## Toolchain baseline

| Concern | Default | Notes |
|---|---|---|
| Package manager | pnpm 11 (workspaces + catalog) | strict `node_modules`, fast, disk-efficient; npm workspaces are the fallback |
| Node | current LTS, pinned per repo | Node 26 active LTS / Node 24 maintenance (Dec 2026); from Node 27 one major per year, every release becomes LTS; `.nvmrc`/`mise`/`volta` + `engines`; CI reads the same file |
| Type check | `tsc --noEmit` (TS 7) | TS 7.0 stable since July 2026; 7.1 RC Dec 2026; no emit, fast enough for every PR |
| Bundler | Vite 8 for SPAs; Next 16 (Turbopack) for RSC/SSR | do not mix two app bundlers in one repo |
| Test | Vitest 5 (browser mode) + Playwright | Vitest 5 released Sep 2026; Vitest 5/jsdom 31 need Node 24.15+ |
| Lint | ESLint flat config, type-aware | Biome is a valid alternative — pick one per repo |
| Format | Prettier (or Biome) | formatting is not a review topic |

Current majors as of Dec 2026: Node 26 LTS, pnpm 11, TypeScript 7.0 (7.1 RC), React 19.3,
Next 16, Vite 8, Vitest 5. The repository's lockfile is authoritative; this table is the
baseline to compare a repo against, not a licence to upgrade without measurement.

```jsonc
// package.json — the scripts CI calls, so local and CI cannot drift
{
  "scripts": {
    "typecheck": "tsc -b --pretty false",
    "lint": "eslint . --max-warnings 0",
    "test": "vitest run",
    "test:e2e": "playwright test",
    "build": "vite build"
  },
  "engines": { "node": ">=24" },
  "packageManager": "pnpm@11"
}
```

`packageManager` pins the pnpm version for Corepack; without it, two developers run two lockfile formats.

## Monorepo shape

```text
apps/web/                 # deployable
apps/admin/
packages/ui/              # design system, published or internal
packages/config/          # eslint, tsconfig, tailwind presets
packages/api-client/      # generated + hand-written client
turbo.json                # task graph + cache inputs/outputs
pnpm-workspace.yaml
```

- **Task graph, not a shell script**: Turborepo or Nx declares `dependsOn` and cache inputs, so `build` for one app rebuilds its dependencies and nothing else.
- **Affected-only in PRs**: `pnpm turbo run test --filter=...[origin/main]` runs what the diff touches plus its dependents. On a large repo this is the difference between 2 and 20 minutes.
- **Remote cache** (Turborepo or Nx Cloud) makes a CI rerun of an unchanged package near-instant; the cache key must include the lockfile and env vars the build reads.
- **Shared config lives in a package** (`packages/config`), not copy-pasted `.eslintrc` files; a rule change should be one commit.
- **Workspace protocol** (`"@repo/ui": "workspace:*"`) so local packages resolve locally and a publish rewrites versions.

## ESLint flat config

```js
// eslint.config.js
import js from '@eslint/js'
import tseslint from 'typescript-eslint'
import react from 'eslint-plugin-react-hooks'

export default tseslint.config(
  js.configs.recommended,
  ...tseslint.configs.strictTypeChecked,
  {
    languageOptions: {
      parserOptions: { projectService: true, tsconfigRootDir: import.meta.dirname },
    },
    plugins: { 'react-hooks': react },
    rules: {
      ...react.configs.recommended.rules,
      '@typescript-eslint/no-floating-promises': 'error',
      '@typescript-eslint/no-misused-promises': 'error',
      '@typescript-eslint/switch-exhaustiveness-check': 'error',
      '@typescript-eslint/no-explicit-any': 'error',
    },
  },
  { ignores: ['dist/**', 'coverage/**', '**/*.gen.ts'] },
)
```

- **Type-aware linting requires `projectService`** and costs time; run it on changed files locally, full in CI.
- **`--max-warnings 0`** — a warning budget of zero is the only warning budget that survives.
- **Generated files are ignored**, not silenced rule by rule.
- **Do not enable every rule.** The curated typed set above catches the classes that matter; opinionated style rules generate churn and get disabled.

## Build

- **`--frozen-lockfile` in CI** (`pnpm install --frozen-lockfile`); a lockfile that changes during install is a non-reproducible build.
- **Build once per environment, promote the artifact.** Environment values come from runtime config where possible; a build that bakes in `prod` URLs cannot be tested as the artifact that ships.
- **Sourcemaps are emitted but not served publicly** (uploaded to the error tracker, or protected); a public `.map` file is a source-code leak.
- **Content-hashed filenames** for assets; the HTML is the only non-hashed entry.
- **Env vars are bundled.** `import.meta.env.VITE_*` is public by definition; anything secret belongs on the server. Validate env at build time and fail on a missing required key.

## CI pipeline

```yaml
name: ci
on: [pull_request]
concurrency: { group: ${{ github.ref }}, cancel-in-progress: true }
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
        with: { fetch-depth: 0 }
      - uses: pnpm/action-setup@v6
      - uses: actions/setup-node@v7
        with: { node-version-file: .nvmrc, cache: pnpm }
      - run: pnpm install --frozen-lockfile
      - run: pnpm turbo run typecheck lint test --filter=...[origin/main]
  e2e:
    needs: check
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: pnpm/action-setup@v6
      - uses: actions/setup-node@v7
        with: { node-version-file: .nvmrc, cache: pnpm }
      - run: pnpm install --frozen-lockfile
      - run: pnpm exec playwright install --with-deps chromium
      - run: pnpm turbo run e2e --filter=...[origin/main]
      - uses: actions/upload-artifact@v7
        if: failure()
        with: { name: playwright-trace, path: test-results/ }
```

- **`fetch-depth: 0`** so the affected filter can diff against the base branch.
- **Cache the package store**, not `node_modules`; a cached `node_modules` hides a broken lockfile.
- **E2E is its own job** with the browser installed explicitly; it is the only job that needs browsers.
- **Traces upload on failure** — the artifact is the debugging path, not a rerun.

## Reproducibility and release

- **Pin** Node (`engines` + `.nvmrc`), pnpm (`packageManager`), TypeScript, bundler and browsers (`playwright install` version follows the package lock).
- **`lockfileVersion`** and the lockfile are committed; a PR that changes it reviews as a dependency change, not noise.
- **Versioning**: Changesets for packages, the deployable's version from the commit SHA or a tag; the version appears in the asset manifest and the error tracker.
- **Provenance**: build in CI from a tagged commit, publish the source map hash with the artifact, and sign or attest the image if the pipeline supports it.

## Sources

| Tag | Source |
|---|---|
| `[VITE]` | Vite: build, env, base — https://vite.dev/guide/build.html |
| `[TS]` | Project references and `tsc -b` — https://www.typescriptlang.org/docs/handbook/project-references.html |
| `[ESLINT]` | ESLint flat config + typescript-eslint — https://typescript-eslint.io/getting-started/typed-linting |
| `[TURBO]` | Turborepo task graph and caching — https://turborepo.com/docs |
| `[PNPM]` | pnpm workspaces and catalogs — https://pnpm.io/workspaces |
