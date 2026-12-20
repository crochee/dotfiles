# Go Delivery: Builds, CI, Supply Chain, and Releases

**Load this reference when:** building an image/binary, pinning the toolchain, declaring a support matrix, wiring CI gates, running vulnerability/licence/SAST checks, curating a linter, managing dependencies/proxies/vendor/tools/codegen, or shipping a canary, rollback, SBOM, signature, or SLSA provenance.

## Static build

```bash
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
	go build -trimpath -ldflags="-s -w -X main.version=$(git rev-parse --short HEAD)" \
	-o bin/server ./cmd/server
```

- **`CGO_ENABLED=0`** removes the dynamic loader, so the binary runs on `scratch`/distroless; it also disables the race detector (see [testing.md](testing.md#race-discipline) — the race job is a different build).
- **`-trimpath`** drops local paths, which makes builds reproducible and stops leaking the builder's home directory.
- **`-s -w`** strips the symbol table and DWARF; keep a separate build with symbols for profiling and core dumps.
- **`-buildvcs=true`** (the default) embeds the commit in the binary; `go version -m ./bin/server` then prints the module, version, and every dependency with its version and sum. That is a module/build inventory, not a full SPDX/CycloneDX SBOM — generate one with `cyclonedx-gomod` or `syft` for procurement.

## Container

```dockerfile
ARG GO_VERSION=1.27.5
FROM golang:${GO_VERSION}-bookworm@sha256:<builder-digest> AS builder
WORKDIR /src
COPY go.* ./
RUN go mod download
COPY . .
RUN --mount=type=cache,target=/root/.cache/go-build \
	CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/server ./cmd/server

FROM gcr.io/distroless/static-debian13:nonroot@sha256:<runtime-digest>
COPY --from=builder /out/server /server
ENV GOMEMLIMIT=900MiB
ENTRYPOINT ["/server"]
```

- **bookworm, not alpine:** a glibc builder avoids musl-only behaviour in `net` and `os/user`; the runtime image is static, so the base stays minimal.
- **`COPY go.*` before `COPY . .`** keeps the dependency layer cached.
- **Exec-form `ENTRYPOINT`** — no shell, so the binary is PID 1 and receives `SIGTERM` directly. A shell wrapper (`CMD server`) does not forward the signal.
- **`nonroot`** is uid 65532; there is no `USER` line to forget.
- **`GOMEMLIMIT` belongs in the image or the deployment**, one source of truth; see below.
- **Know what the runtime image carries.** `distroless/static` includes CA certificates and tzdata, so it is the easy default; `scratch` and other minimal images may omit them. Go needs both for outbound TLS and `time.LoadLocation`. Either assert them at startup (one `--selftest` call that dials a known TLS host and loads a zone), copy `/etc/ssl/certs/ca-certificates.crt` into `scratch`, or embed zones with `-tags timetzdata` (~450 KB).

## Compatibility matrix

A support claim is real only if CI runs it. Every axis has an owner and a gate; an axis nobody runs is hoped for.

| Axis | Dimensions | How | Gate |
|---|---|---|---|
| **Target OS/arch** | `linux/amd64`, `linux/arm64`, `darwin/arm64`, `windows/amd64` where shipped | `GOOS`/`GOARCH` matrix with `go build`; `go vet` for each | Release |
| **Go version** | the two supported releases (Go supports N and N−1; currently 1.27.x and 1.26.x) | `go` directive in `go.mod` + a CI job on the older toolchain with `setup-go` `go-version: '1.26.x'` and `GOTOOLCHAIN=local` (current patch e.g. `go1.26.12`) | Every PR |
| **Database** | the majors you support (e.g. Postgres 16/17/18) | `testcontainers-go` image tag from an env var; integration suite per version | Merge/nightly |
| **libc / cgo** | static (`CGO_ENABLED=0`) plus a cgo build if any dependency needs it | Two build jobs; the cgo one runs `-race` | Release |
| **Wire schema** | previous release's payloads | Golden fixtures + `buf breaking` (proto) / `oasdiff` (OpenAPI) | Every PR |

Drop a version in the same change that drops the claim. Record the matrix result with the release so "supported" has evidence.

## CI pipeline

```yaml
name: ci
on: [push, pull_request]
permissions: { contents: read }
concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
env:
  CGO_ENABLED: "1"        # the race detector needs cgo; the Docker build sets 0 for the release binary
jobs:
  gate:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: actions/setup-go@v7
        with: { go-version-file: go.mod, cache: true }
      - run: test -z "$(gofmt -l .)"
      - run: go vet ./...
      - uses: golangci/golangci-lint-action@v10
        with: { version: "v2.16.0" }   # pin the exact release; a linter upgrade is its own PR
      - run: go test -race -shuffle=on -count=1 ./...
      - run: go mod tidy -diff
  msrv:
    runs-on: ubuntu-latest
    env: { GOTOOLCHAIN: local }   # do not let the go.mod toolchain override the MSRV job
    steps:
      - uses: actions/checkout@v7
      - uses: actions/setup-go@v7
        with: { go-version: "1.26.x", cache: true }
      - run: go build ./... && go test -short ./...
  security:
    runs-on: ubuntu-latest
    permissions: { contents: read }
    steps:
      - uses: actions/checkout@v7
      - uses: actions/setup-go@v7
        with: { go-version-file: go.mod, cache: true }
      - run: go run golang.org/x/vuln/cmd/govulncheck@v1.11.0 -test ./...
  integration:
    if: github.event_name != 'pull_request'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: actions/setup-go@v7
        with: { go-version-file: go.mod, cache: true }
      - run: go test -tags integration ./...
```

- **`-count=1`** defeats the test cache; without it a re-run can pass on a stale result.
- **The race job keeps `CGO_ENABLED=1`**; the release job sets `CGO_ENABLED=0` explicitly.
- **`go mod tidy -diff`** (1.23+) fails when `go.mod` and `go.sum` are not tidy, so lockfile drift cannot merge.
- **Pin the toolchain, not just the version:** a concrete `toolchain go1.27.5` line (or a patch-pinned exact `GOTOOLCHAIN=go1.27.5`; wildcards like `go1.27.x` are invalid), so a runner's preinstalled Go cannot change the build. `setup-go` reads the `toolchain` directive before `go`, so an MSRV job must use `GOTOOLCHAIN=local` plus an explicit `go-version`.
- **Cancel superseded PR runs** and merge through a queue so a green PR plus a green main cannot produce a red main.

Tier policy (what runs when) is in [testing.md](testing.md#ci-tiers-what-runs-when); this file owns the mechanics.

## Smoke, canary and rollback

```mermaid
flowchart LR
  A[Migration expand] --> B[Deploy canary<br/>1 replica / 1% route]
  B --> C[Smoke gate]
  C -->|fail| R[Rollback to previous digest]
  C -->|ok| D[SLO gate 1%→10%→50%→100%]
  D -->|burn| R
  D --> E[Observe one window]
  E --> F[Migration contract]
```

1. **Expand first.** Add nullable columns, tables and indexes; ship code that tolerates both shapes. The new binary must run against the schema the previous binary also understands, or rollback is impossible.
2. **Canary small.** One replica or a 1% weighted route, with the previous image digest pinned. A rollback that needs a rebuild is not a rollback.
3. **Smoke gate before traffic moves** — the list in [testing.md](testing.md#smoke-regression-and-the-flaky-policy).
4. **Shift behind SLO gates:** each step gated on error rate, p99, saturation, and burn rate. Automate the abort.
5. **Rollback is first class.** Re-point to the previous digest; feature flags default off so a bad path can be disabled without a deploy. Because migrations are forward-only, rollback usually means rolling forward the fix — the expand/contract window is what buys you a working previous binary.
6. **Drill it.** In staging, deploy a build that fails its smoke gate and confirm the pipeline aborts; then roll back a healthy canary against the current schema and record it like a test result.
7. **Contract last.** Drop the old shape in a separate release after a full observation window, never in the same change that stopped using it.

## Running in a container

- **`GOMAXPROCS` is container-aware since 1.25** (cgroup CPU limit); do not set it to the node's CPU count, and do not set it at all unless a measured workload needs it.
- **`GOMEMLIMIT`** below the cgroup memory limit (≈90%): a soft limit that trades CPU for not being OOM-killed.
- **`GODEBUG` and TLS/security defaults are pinned by the `go` directive in `go.mod`**, not by the toolchain — a released binary keeps old defaults across a toolchain upgrade. Raising the toolchain alone does not adopt new TLS/PQC/SHA-1 defaults; raise the `go` directive or set the specific `GODEBUG` settings explicitly.
- **Grace period > drain deadline**, and a `preStop` sleep long enough for the load balancer to stop routing before `SIGTERM`.

## Version milestones (gate on the `go` directive)

| Version | Capability worth using |
|---|---|
| **1.24** | `os.Root`, `weak`, `testing.B.Loop`, `t.Context()`, `runtime.AddCleanup`, `crypto/mlkem`, FIPS 140-3 mode |
| **1.25** | `testing/synctest` GA, container-aware `GOMAXPROCS`, `sync.WaitGroup.Go`, `encoding/json/v2` behind `GOEXPERIMENT` |
| **1.26** | `errors.AsType`, `new(expr)`, Green Tea GC default, `go fix` modernizers, `crypto/hpke`, `testing/cryptotest.SetGlobalRandom`, `io.ReadAll` faster, `B.Loop` inlining fix, experimental `goroutineleak` profile |
| **1.27** | Generic methods, `encoding/json/v2` GA and `encoding/json` on the v2 engine, size-specialized malloc (≤80 B), `strings.CutLast`/`bytes.CutLast`, `uuid`, `crypto/mldsa`, `tls.MLDSA*`, `goroutineleak` GA, `stdversion` vet check in `go test`, `go doc pkg@version`, `Server.MaxHeaderValueCount`, `synctest.Sleep`, `httptest.NewTestServer`, HTTP/2 client priority, HTTP/1 response auto-drain, faster/larger default flate |
| **1.24–1.27 security helpers** | `crypto/rand.Text`, `crypto/cipher.NewGCMWithRandomNonce` (1.24); `net/http.CrossOriginProtection` (1.25); `crypto/fips140.Enforced`/`WithoutEnforcement` (1.26); `crypto/mldsa` (1.27) |

`runtime/secret` (introduced 1.26; still experimental in 1.27, linux/amd64 and linux/arm64) and `simd` (1.26/1.27; `simd/archsimd` and portable `simd`) are experiments behind `GOEXPERIMENT`; do not build a production dependency on them.

**Go 1.28 (RC as of December 2026, release target February 2027)** is preview, not a support claim: run `GOTOOLCHAIN=go1.28rc1 go test ./...` without touching `go.mod`. Even on a `go 1.27` line the 1.28 toolchain enforces `go 1.24` for generic type aliases, lets lowercase `http_proxy` beat `HTTP_PROXY`, validates ECDSA hash lengths, and changes `strconv.Unquote` for escaped rune literals above 0x7F. Raising to `go 1.28` adds the `string(int)` compile error (run `go fix`'s `stringintconv`), makes `Transport.CancelRequest` a no-op (use `NewRequestWithContext`), enables TLS UPKI revocation checks when a local cache exists, and allows untyped composite literals. `maps.Grow` and non-experimental `simd` arrive in that release. `[RC]`

After raising the floor, run `go fix -diff ./...` from a clean tree and review the patch; modernizers only fire where the module/build-tag floor permits the feature, and `//go:fix inline` migrates deprecated APIs (see [design.md](design.md#modern-go-helpers)).

**Upgrade in two commits.** Change the `toolchain` line first, keep the `go` line, and run the tests: toolchain-only behaviour changes surface alone. Then raise the `go` line and test again, so GODEBUG-default and vet changes have few suspects. Before the first commit, search `go.mod` and `//go:debug` for removed GODEBUG settings — Go 1.27 removed `asynctimerchan`, `gotypesalias`, `tlsunsafeekm`, `tlsrsakex`, `tls3des`, `tls10server`, and `x509keypairleaf`, and pinning one to an old value fails the `go` command. `[REL]`


## The module graph is the attack surface

`go.mod` is a short file with a long reach: every `require` pulls a tree, and every tree entry contributes code that runs in your process, in your CI, or in an init function.

- **Standard library first.** It is the only dependency with the language's own release and security process; a helper module is a maintenance bet, not a convenience.
- **Add with an explicit version** — `go get example.com/pkg@v1.4.2` — then read the diff of `go.mod`/`go.sum` in review. A floating `latest` is an unreviewed upgrade.
- **`go mod why -m example.com/pkg`** before arguing about a dependency: it prints the import chain that needs it. `go mod graph | grep` finds who pulls a transitive module.
- **One test-double library per repository**, one HTTP framework, one config library. Duplicate capability is duplicate audit surface.
- **`replace` directives** belong in `go.work` for local development; a `replace` to a local path in a released `go.mod` makes the module unbuildable for everyone else.

## Integrity: proxy, checksum database, vendor

| Control | What it proves | Command/config |
|---|---|---|
| `go.sum` | the bytes you build match what was first fetched | committed; `go mod verify` |
| `go mod tidy` | lockfile matches imports | run it in the change that adds/removes imports — never a separate cleanup commit |
| Checksum database (`sum.golang.org`) | the module was not rewritten after publication | default; `GONOSUMDB`/`GOPRIVATE` only for private modules |
| `GOPROXY` | where modules come from | corporate proxy or `proxy.golang.org,direct` |
| `GONOPROXY` / `GONOSUMDB` / `GOPRIVATE` | `GONOPROXY` bypasses the public proxy; `GONOSUMDB` skips the public checksum DB; `GOPRIVATE` sets both | scope to the private host, never `*` |
| Vendoring | the build needs no network and no proxy | `go mod vendor` + commit `vendor/`; required by some regulated builds |

`GOFLAGS=-mod=readonly` in CI fails the build when `go.mod` would change, so a missing `go.sum` entry cannot be papered over by an implicit update.

**Version cooldowns:** Go has no built-in minimum-publish-age. Enforce it in the update bot — Renovate's `minimumReleaseAge` for the `go` datasource, or Dependabot's `cooldown:` (default 3 days for version updates) — so a compromised release is not adopted within hours of publication.

## Vulnerability scanning

`govulncheck` walks the call graph: it reports a CVE only when your code can actually reach the vulnerable symbol, and prints the path. That is why it beats a flat dependency scan.

```bash
go get -tool golang.org/x/vuln/cmd/govulncheck@v1.11.0
go tool govulncheck -test ./...             # include test-only reachable vulns
go tool govulncheck -mode=binary ./bin/server   # the exact artifact you ship
```

- **Run it on every PR and on the release binary.** Source and artifact can disagree when a build tag or generated file changes what is linked.
- **A finding is a bug with an owner and a deadline**; "accepted risk" needs the why and an expiry, not a silenced check.
- **`osv-scanner`/Trivy** complement it for the container base image; they over-report Go modules because they cannot see reachability, so they are a second opinion, not the gate.

## Static analysis for security patterns

`gosec` catches high-confidence classes; the canonical rule list and audit checklist live in [security.md](security.md#auditing-the-surface). Run it through `golangci-lint` (one binary, one config) rather than a second pipeline. It does not prove authorization correctness — only tests with two tenants do (see [security.md](security.md#authentication-authorization-and-tokens)).

## A curated linter configuration

`golangci-lint` v2 reads a `version: "2"` config; a v1 config fails to load, so migrate with `golangci-lint migrate` and check with `golangci-lint config verify`. `[LINT]`

```yaml
version: "2"
linters:
  default: standard        # errcheck, govet, ineffassign, staticcheck, unused
  enable:
    - bodyclose            # an unclosed HTTP response leaks the connection
    - contextcheck         # a context not derived from the caller's
    - copyloopvar          # redundant pre-1.22 loop-variable copies
    - errorlint            # %v on an error instead of %w; == instead of errors.Is
    - gosec                # security patterns
    - intrange             # 3-clause loops -> range over int (floor permitting)
    - misspell
    - modernize            # Go 1.26+ modernizers; tracks the module's go directive
    - noctx                # a request without a context
    - perfsprint           # fmt.Sprintf without verbs -> concat/strconv
    - rowserrcheck         # rows.Err() never checked
    - sqlclosecheck        # rows/stmt not closed
    - unparam              # an always-constant parameter or ignored result
  settings:
    errcheck:
      check-type-assertions: true
  exclusions:
    generated: lax
    paths:
      - third_party$
      - vendor$
formatters:
  enable:
    - gofmt
    - goimports
```

- **Do not use `linters.default: all`.** It floods a real repository with stylistic findings, and the team learns to ignore the gate. Curate, with one reason per linter in the commit that adds it.
- **A disable needs a reason next to it** (`//nolint:errcheck // best-effort telemetry flush`), and `nolintlint` can enforce the reason's presence.
- **Pin the binary version in CI.** A linter upgrade that adds rules turns a green branch red without a code change; upgrade it in a dedicated PR.
- **`staticcheck` is the highest-value analyzer in the set** — unused values, impossible conditions, deprecated API use. If only two linters run, they are `staticcheck` and `errcheck`.

## Licences and attribution

- **`go-licenses` v2** (`go get -tool github.com/google/go-licenses/v2@v2.0.1`): `go tool go-licenses check --include_tests ./...` (or `report` to CSV; `--disallowed_types` for custom licence types) fails on a licence your policy forbids (GPL in a proprietary binary, AGPL over a network boundary).
- **Record the licence of every new dependency in the PR**, the way you record its version; a transitive AGPL arrives without a review otherwise.
- **`cargo-about` has no exact Go equivalent**; `go-licenses report` output plus a committed `THIRD_PARTY_NOTICES` file is the usual substitute.

## Artifact provenance

- **Embed the version** at link time (`-X main.version=…`) and print it from `--version`; a support ticket without a build id is unsolvable.
- **Scan and inventory the artifact, not just the source** — `govulncheck -mode=binary`, `go version -m`, SBOM and signing; `go version -m ./bin/server` prints the main module, version, and every dependency with sum — a module/build inventory, not a full SBOM; pair it with a real SBOM generator.
- **`syft scan ./bin/server -o cyclonedx-json`** produces a CycloneDX SBOM for procurement; attach it to the release.
- **`cosign sign` keyless** in CI, verified by the admission controller; a digest-pinned image plus a signature is the only way to prove what runs in production.
- **Builder provenance** (`actions/attest-build-provenance@v4.2.2`) ties the artifact to the workflow and commit. Reaching **SLSA v1 Build Level 3** requires building in a reusable workflow with `id-token: write` and `attestations: write` in both caller and reusable workflow, and verifying with `gh attestation verify --repo/--owner`; a plain workflow attestation is not automatically L3. `[SLSA]`

## Tools and code generation

- **Pin tools in `go.mod` with the `tool` directive** (`go get -tool example.com/cmd@vX.Y.Z`), invoke through `go tool <name>`, and put `//go:generate go tool <name> …` in the package. Commit `go.mod`/`go.sum`; a tool version is part of the build inputs.
- **Gate generated-code drift:** run `go generate ./...` in CI and fail on `git diff --exit-code`; never edit generated files by hand.
- **Review tool bumps like dependencies** — an unpinned `@latest` in a CI command defeats `go.sum` and reproducibility.

## Supply-chain incidents: the response

- **A CVE lands:** check reachability with `govulncheck`; if reachable, patch or upgrade the module, and if neither exists, mitigate at the boundary and record the decision with an expiry.
- **A module is compromised** (a maintainer pushed a malicious version): pin to the last known-good version, rebuild from the module proxy with checksum verification (`GONOSUMDB` unset) and `go mod verify`, rotate any secret the build could reach, and audit `init`-time behaviour — Go runs package `init` on import, so a malicious dependency executes before `main`.
- **A dependency is abandoned:** fork under your org with a `replace`, or vendor it; a direct dependency on an unmaintained module is a vulnerability with a date.


## Sources

| Tag | Source |
|---|---|
| `[DOC]` | `go` command and standard library docs — https://pkg.go.dev/ |
| `[GOVULN]` | govulncheck — https://go.dev/doc/security/vuln/ |
| `[MOD]` | Go Modules Reference — https://go.dev/ref/mod |
| `[REL]` | Go release notes — https://go.dev/doc/devel/release |
| `[SEC]` | Go Security Best Practices — https://go.dev/doc/security/best-practices |
| `[SLSA]` | SLSA supply-chain levels — https://slsa.dev/ |
| `[LINT]` | golangci-lint configuration — https://golangci-lint.run/docs/configuration/ |
| `[RC]` | Go 1.28 draft release notes (RC, December 2026) — https://go.dev/doc/go1.28 |
