**Load this reference when:** adding or reviewing a dependency, configuring the linter, running vulnerability or licence checks, deciding whether to vendor, or preparing an artifact that must be auditable.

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
| Checksum database (`sum.golang.org`) | the module was not rewritten after publication | default; `GONOSUMDB`/`GOPRIVATE` only for private modules |
| `GOPROXY` | where modules come from | corporate proxy or `proxy.golang.org,direct` |
| `GOPRIVATE`/`GONOSUMDB` | private modules bypass the public proxy | set scoped to the private host, not `*` |
| Vendoring | the build needs no network and no proxy | `go mod vendor` + commit `vendor/`; required by some regulated builds |

`GOFLAGS=-mod=readonly` in CI fails the build when `go.mod` would change, so a missing `go.sum` entry cannot be papered over by an implicit update.

**Version cooldowns:** Go has no built-in minimum-publish-age (unlike Cargo's `min-publish-age`). Enforce it in the update bot — Renovate's `minimumReleaseAge`, Dependabot with a delay — so a compromised release is not adopted within hours of publication.

## Vulnerability scanning

`govulncheck` walks the call graph: it reports a CVE only when your code can actually reach the vulnerable symbol, and prints the path. That is why it beats a flat dependency scan.

```bash
go run golang.org/x/vuln/cmd/govulncheck@latest ./...
govulncheck -mode=binary ./bin/server   # the exact artifact you ship
```

- **Run it on every PR and on the release binary.** Source and artifact can disagree when a build tag or generated file changes what is linked.
- **A finding is a bug with an owner and a deadline**; "accepted risk" needs the why and an expiry, not a silenced check.
- **`osv-scanner`/Trivy** complement it for the container base image; they over-report Go modules because they cannot see reachability, so they are a second opinion, not the gate.

## Static analysis for security patterns

`gosec` catches the high-confidence classes: hard-coded credentials (`G101`), SQL built with formatting (`G201`), weak crypto (`G401`), `math/rand` for secrets (`G404`), permissive file permissions (`G302`), and unhandled errors on security-relevant calls.

Run it through `golangci-lint` (one binary, one config) rather than a second pipeline. It does not prove authorization correctness — only tests with two tenants do (see [security.md](security.md#authentication-authorization-and-tokens)).

## A curated linter configuration

`golangci-lint` v2 reads a `version: "2"` config; a v1 config fails to load, so migrate with `golangci-lint migrate` and check with `golangci-lint config verify`. `[LINT]`

```yaml
version: "2"
linters:
  default: standard        # errcheck, govet, ineffassign, staticcheck, unused
  enable:
    - bodyclose            # an unclosed HTTP response leaks the connection
    - contextcheck         # a context not derived from the caller's
    - errorlint            # %v on an error instead of %w; == instead of errors.Is
    - gosec                # security patterns
    - misspell
    - noctx                # a request without a context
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

- **`go-licenses check ./...`** (or `go-licenses report` to CSV) fails on a licence your policy forbids (GPL in a proprietary binary, AGPL over a network boundary).
- **Record the licence of every new dependency in the PR**, the way you record its version; a transitive AGPL arrives without a review otherwise.
- **`cargo-about` has no exact Go equivalent**; `go-licenses report` output plus a committed `THIRD_PARTY_NOTICES` file is the usual substitute.

## Artifact provenance

- **`go version -m ./bin/server`** prints the main module, its version, and every dependency with sum — an embedded SBOM that needs no extra tooling.
- **`syft scan ./bin/server -o cyclonedx-json`** produces a CycloneDX SBOM for procurement; attach it to the release.
- **`cosign sign` keyless** in CI, verified by the admission controller; a digest-pinned image plus a signature is the only way to prove what runs in production.
- **Builder provenance** (`actions/attest-build-provenance`, SLSA level 3) ties the artifact to the workflow and the commit. `[SLSA]`

## Supply-chain incidents: the response

- **A CVE lands:** check reachability with `govulncheck`; if reachable, patch or upgrade the module, and if neither exists, mitigate at the boundary and record the decision with an expiry.
- **A module is compromised** (a maintainer pushed a malicious version): pin to the last known-good version, `GONOSUMDB`-free rebuild from the proxy with `go mod verify`, rotate any secret the build could reach, and audit `init`-time behaviour — Go runs package `init` on import, so a malicious dependency executes before `main`.
- **A dependency is abandoned:** fork under your org with a `replace`, or vendor it; a direct dependency on an unmaintained module is a vulnerability with a date.

## Sources

| Tag | Source |
|---|---|
| `[GOVULN]` | govulncheck — https://go.dev/doc/security/vuln/ |
| `[LINT]` | golangci-lint configuration — https://golangci-lint.run/docs/configuration/ |
| `[MOD]` | Go Modules Reference — https://go.dev/ref/mod |
| `[SEC]` | Go Security Best Practices — https://go.dev/doc/security/best-practices |
| `[SLSA]` | SLSA supply-chain levels — https://slsa.dev/ |
