**Load this reference when:** setting `tsconfig`, deciding how to handle `any`/`unknown`, typing an API boundary, shaping a public type, choosing between generics and unions, or adopting the TS 7 compiler.

## The config is the first test suite

```jsonc
{
  "compilerOptions": {
    "strict": true,                      // null checks + no implicit any + strict function types
    "noUncheckedIndexedAccess": true,    // arr[0] is T | undefined
    "exactOptionalPropertyTypes": true,  // {a: undefined} ≠ {}
    "noImplicitOverride": true,
    "noFallthroughCasesInSwitch": true,
    "noPropertyAccessFromIndexSignature": true,
    "verbatimModuleSyntax": true,        // erase-only imports; no import elision surprises
    "isolatedModules": true,             // every file must compile alone (bundler requirement)
    "moduleResolution": "bundler",
    "module": "esnext",
    "target": "es2022"
  }
}
```

- **`noUncheckedIndexedAccess` is the highest-value flag most projects skip.** It turns the entire class of `arr[i].field` crashes into a type error, at the cost of a few `??` at real boundaries.
- **`exactOptionalPropertyTypes`** distinguishes "the key is absent" from "the key is present and undefined" — the difference between a default applying and a default being overwritten.
- **`skipLibCheck: false`** is worth it on a monorepo with many internal packages; it catches incompatible library types instead of hiding them.
- **One base config, extended per package** (`extends: "../../tsconfig.base.json"`); per-package overrides are exceptions with a comment.

## `any` is a hole; `unknown` is a boundary

| Situation | Write | Not |
|---|---|---|
| Unparsed external value | `unknown` + a schema parse | `any` + a cast |
| A value you know is `T` by construction | a type guard or `satisfies` | `as T` |
| Generic that must accept anything | `<T>` constrained | `<T = any>` |
| A catch clause | `err: unknown` + narrowing | `err: any` |
| JSON from the network | schema at the edge | `as ResponseDto` |

`as` is an assertion, not a conversion: it silences the compiler and changes nothing at runtime. Every `as` in a diff is a question — "what proved this?" A type guard (`function isOrder(x: unknown): x is Order`) is the answer that survives a refactor.

```ts
// parse, do not assert
const Order = z.object({ id: z.string(), totalCents: z.number().int().nonnegative() })
type Order = z.infer<typeof Order>

export async function fetchOrder(id: string): Promise<Order> {
  const res = await fetch(`/api/orders/${id}`)
  if (!res.ok) throw new HttpError(res.status)
  return Order.parse(await res.json()) // throws at the edge, not deep in a component
}
```

## Boundary parsing, exhaustively

Parse at every edge where data enters the program: HTTP responses, `localStorage`, URL search params, `postMessage`, form submissions (`FormData`), environment variables (`import.meta.env` is `string | undefined`), and `JSON.parse` (which returns `any` by signature).

- **`zod`, `valibot`, or `arktype`** — any is fine; the rule is that unparsed data never becomes a typed value by declaration.
- **Parse once, at the edge**, and pass the typed value inward. Re-validating in three components means three sources of truth about the shape.
- **Env vars are strings**: parse booleans and numbers (`z.coerce.number()`), and fail at startup, not at first use.
- **URL params are strings**: a `?page=abc` must be a validation failure, not `NaN` inside a query key.

## Unions and exhaustive switches

Prefer a discriminated union to a bag of optional fields; the compiler then forces every branch.

```ts
type LoadState<T> =
  | { status: 'idle' }
  | { status: 'loading' }
  | { status: 'success'; data: T }
  | { status: 'error'; error: Error }

function assertNever(x: never): never {
  throw new Error(`unhandled case: ${JSON.stringify(x)}`)
}

switch (state.status) {
  case 'idle': return null
  case 'loading': return <Spinner />
  case 'success': return <List items={state.data} />
  case 'error': return <Retry error={state.error} />
  default: return assertNever(state) // adding a variant breaks the build here
}
```

`assertNever` in the `default` is what makes the guarantee real: a new variant becomes a compile error at every switch that forgot it. Without it, `default` silently swallows the new case.

## Branded types for units and identities

`string` for both a user id and an order id, `number` for both cents and dollars: the compiler cannot help, and the bug ships.

```ts
declare const brand: unique symbol
type Brand<T, B> = T & { readonly [brand]: B }

type UserId = Brand<string, 'UserId'>
type OrderId = Brand<string, 'OrderId'>
type Cents = Brand<number, 'Cents'>

const asUserId = (s: string) => s as UserId // one unchecked constructor, at the edge
```

Use brands where a mix-up is plausible and costly (ids, money, timezones, HTML fragments). Everywhere else they are ceremony.

## Generics: constrain, do not decorate

- **Two real instantiations or it is not generic**; a `useThing<T = any>` that is always called with one type is an `any` with extra steps.
- **Constrain to what you use** (`<T extends { id: string }>`), not to `unknown` with a cast inside.
- **`const` type parameters** (TS 5.0) keep literal types: `function tuple<const T extends readonly unknown[]>(...xs: T): T`.
- **Prefer a union of props over a generic component** when the variants are finite; the error messages and inference are better.
- **Variance is a design decision**: a `Consumer<T>` is contravariant, a `Producer<T>` covariant; a mutable `Box<T>` is invariant. `strictFunctionTypes` makes the compiler enforce it.

## Module and package boundaries

- **`import type { X } from './x'`** for types; with `verbatimModuleSyntax` the distinction is enforced and runtime imports stay predictable.
- **A package's `exports` map is its API.** Deep imports (`pkg/src/internal`) bypass the boundary and break on refactor with no type error at the consumer until they upgrade.
- **Declare types for untyped JS** (`declare module 'legacy-chart'`) rather than sprinkling `any` at every call.
- **Public types are semver.** Removing a property, narrowing a union, making a parameter required, or dropping an overload is a breaking change even when the JS is identical — see [testing.md](testing.md#type-tests).

## TS 7 (the native compiler)

TypeScript 7 is the Go port; `tsc` is the CLI and semantics are unchanged — this is a compiler performance release, not a language change. TS 7.0 shipped stable on 2026-07-08 (7.0.x is current); TS 7.1 is in RC as of Dec 2026.

- **Full-project type-checking is fast enough to run on every save and every PR**, which removes the main reason teams weakened `strict` or skipped `noEmit`.
- **The compiler API is reimplemented**; tools that patch the old TypeScript internal API (some codemods, frameworks, type-aware linters) need a version that supports 7. Pin the toolchain in one place and upgrade the ecosystem together.
- **Project references** (`tsc -b`) keep a monorepo incremental; with TS 7, `--watch` is usable across the whole graph.
- **Do not mix compilers** between editor, lint and CI. Different versions report different errors, and "works in my editor" becomes a real failure mode.

## Type-aware lint rules worth enabling

| Rule | Catches |
|---|---|
| `@typescript-eslint/no-floating-promises` | an async call nobody awaited |
| `@typescript-eslint/no-misused-promises` | a promise passed where a void handler is expected |
| `@typescript-eslint/await-thenable` | `await` on a non-promise (a missing call) |
| `@typescript-eslint/switch-exhaustiveness-check` | a union branch not handled |
| `@typescript-eslint/no-unnecessary-condition` | a check that cannot be false (dead branch, stale guard) |
| `@typescript-eslint/consistent-type-imports` | runtime imports of types |

These require type information; a lint pass without it misses exactly the promise and exhaustiveness bugs that types were supposed to catch.

## Sources

| Tag | Source |
|---|---|
| `[TS]` | TypeScript handbook and release notes — https://www.typescriptlang.org/docs/ |
| `[TS7]` | Announcing TypeScript 7.0 — https://devblogs.microsoft.com/typescript/announcing-typescript-7-0 |
| `[ESLINT]` | typescript-eslint typed rules — https://typescript-eslint.io/rules/ |
| `[ZOD]` | Zod docs — https://zod.dev/ |
| `[MDN]` | MDN: Fetch, URL, Storage — https://developer.mozilla.org/ |
