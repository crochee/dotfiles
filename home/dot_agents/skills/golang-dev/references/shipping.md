**Load this reference when:** building a release binary, writing the Dockerfile, pinning the toolchain and declaring a support matrix, wiring the CI gate, shipping a canary with rollback, or proving what is inside a released artifact.

## Static build

```bash
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
	go build -trimpath -ldflags="-s -w -X main.version=$(git rev-parse --short HEAD)" \
	-o bin/server ./cmd/server
```

- **`CGO_ENABLED=0`** removes the dynamic loader, so the binary runs on `scratch`/distroless; it also disables the race detector (see [testing.md](testing.md#race-discipline) — the race job is a different build).
- **`-trimpath`** drops local paths, which makes builds reproducible and stops leaking the builder's home directory.
- **`-s -w`** strips the symbol table and DWARF; keep a separate build with symbols for profiling and core dumps.
- **`-buildvcs=true`** (the default) embeds the commit in the binary; `go version -m ./bin/server` then prints the module, the version, and every dependency with its version and sum. That is the cheapest SBOM a Go binary can carry.

## Container

```dockerfile
ARG GO_VERSION=1.27
FROM golang:${GO_VERSION}-bookworm AS builder
WORKDIR /src
COPY go.* ./
RUN go mod download
COPY . .
RUN --mount=type=cache,target=/root/.cache/go-build \
	CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/server ./cmd/server

FROM gcr.io/distroless/static-debian13:nonroot
COPY --from=builder /out/server /server
ENV GOMEMLIMIT=900MiB
ENTRYPOINT ["/server"]
```

- **bookworm, not alpine:** a glibc builder avoids musl-only behaviour in `net` and `os/user`; the runtime image is static, so the base stays minimal.
- **`COPY go.*` before `COPY . .`** keeps the dependency layer cached.
- **Exec-form `ENTRYPOINT`** — no shell, so the binary is PID 1 and receives `SIGTERM` directly. A shell wrapper (`CMD server`) does not forward the signal.
- **`nonroot`** is uid 65532; there is no `USER` line to forget.
- **`GOMEMLIMIT` belongs in the image or the deployment**, one source of truth; see below.
- **Do not assume what the runtime image carries.** Go needs two host resources that a minimal image may omit: CA roots for outbound TLS, and zoneinfo for `time.LoadLocation`. Both fail at first use, in production. Either assert them at startup (one `--selftest` call that dials a known TLS host and loads a zone) or remove the dependency — embed zones with `-tags timetzdata` (~450 KB), and never `FROM scratch` if the binary ever makes a TLS connection.

## Compatibility matrix

A support claim is real only if CI runs it. Every axis has an owner and a gate; an axis nobody runs is hoped for.

| Axis | Dimensions | How | Gate |
|---|---|---|---|
| **Target OS/arch** | `linux/amd64`, `linux/arm64`, `darwin/arm64`, `windows/amd64` where shipped | `GOOS`/`GOARCH` matrix with `go build`; `go vet` for each | Release |
| **Go version** | the two supported releases (Go supports N and N−1) | `go` directive in `go.mod` + a CI job on the older toolchain via `GOTOOLCHAIN=go1.26.x` | Every PR |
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
      - uses: actions/checkout@v4
      - uses: actions/setup-go@v5
        with: { go-version-file: go.mod, cache: true }
      - run: test -z "$(gofmt -l .)"
      - run: go vet ./...
      - uses: golangci/golangci-lint-action@v7
        with: { version: "<v2.x.y>" }   # pin the exact release; a linter upgrade is its own PR
      - run: go test -race -shuffle=on -count=1 ./...
      - run: go mod tidy -diff
  msrv:
    runs-on: ubuntu-latest
    env: { GOTOOLCHAIN: "go1.26.0" }   # the older supported release; pin the patch level your policy requires
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-go@v5
        with: { go-version-file: go.mod, cache: true }
      - run: go build ./... && go test -short ./...
  security:
    runs-on: ubuntu-latest
    permissions: { contents: read, security-events: write }
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-go@v5
        with: { go-version-file: go.mod, cache: true }
      - run: go run golang.org/x/vuln/cmd/govulncheck@latest ./...
  integration:
    if: github.event_name != 'pull_request'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-go@v5
        with: { go-version-file: go.mod, cache: true }
      - run: go test -tags integration ./...
```

- **`-count=1`** defeats the test cache; without it a re-run can pass on a stale result.
- **The race job keeps `CGO_ENABLED=1`**; the release job sets `CGO_ENABLED=0` explicitly.
- **`go mod tidy -diff`** (1.23+) fails when `go.mod` and `go.sum` are not tidy, so lockfile drift cannot merge.
- **Pin the toolchain, not just the version:** a `toolchain go1.27.x` line in `go.mod`, or `GOTOOLCHAIN=go1.27.x` in CI, so a runner's preinstalled Go cannot change the build.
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
- **`GODEBUG` defaults are pinned by the `go` directive in `go.mod`**, not by the toolchain — a released binary keeps its language/runtime defaults across a toolchain upgrade.
- **Grace period > drain deadline**, and a `preStop` sleep long enough for the load balancer to stop routing before `SIGTERM`.

## Module and tool hygiene

- `go get example.com/pkg@v1.2.3` adds a dependency; `go mod why -m pkg` explains why one exists.
- `go mod verify` checks the module cache against `go.sum` (commit it; never edit it by hand).
- Tools belong in `go.mod` via the `tool` directive: `go get -tool golang.org/x/tools/cmd/stringer@latest`, then `go tool stringer …`. A `tools.go` with a build tag is the older idiom, still fine.
- `go mod tidy` in the change that adds or removes an import — never as a separate "cleanup" commit that hides an accidental dependency.

## Release provenance

- **Embed the version** at link time (`-X main.version=…`) and print it from `--version`; a support ticket without a build id is unsolvable.
- **Scan and inventory the artifact, not just the source** — `govulncheck -mode=binary`, `go version -m`, SBOM and signing are detailed in [supply-chain.md](supply-chain.md#artifact-provenance).

## Version milestones (gate on the `go` directive)

| Version | Capability worth using |
|---|---|
| **1.24** | `os.Root`, `weak`, `testing.B.Loop`, `t.Context()`, `runtime.AddCleanup`, `crypto/mlkem`, FIPS 140-3 mode |
| **1.25** | `testing/synctest` GA, container-aware `GOMAXPROCS`, `sync.WaitGroup.Go`, `encoding/json/v2` behind `GOEXPERIMENT` |
| **1.26** | `errors.AsType`, `new(expr)`, Green Tea GC default, `go fix` modernizers, `crypto/hpke`, experimental `goroutineleak` profile |
| **1.27** | Generic methods, `encoding/json/v2` GA, `uuid`, `crypto/mldsa`, `goroutineleak` GA, `stdversion` vet check in `go test`, `go doc pkg@version` |

`runtime/secret` (1.26) and `simd` (1.26/1.27) are experiments behind `GOEXPERIMENT`; do not build a production dependency on them.

## Sources

| Tag | Source |
|---|---|
| `[DOC]` | `go` command and standard library docs — https://pkg.go.dev/ |
| `[GOVULN]` | govulncheck — https://go.dev/doc/security/vuln/ |
| `[MOD]` | Go Modules Reference — https://go.dev/ref/mod |
| `[REL]` | Go release notes — https://go.dev/doc/devel/release |
| `[SEC]` | Go Security Best Practices — https://go.dev/doc/security/best-practices |
| `[SLSA]` | SLSA supply-chain levels — https://slsa.dev/ |
