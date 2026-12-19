**Load this reference when:** adding or removing dependencies, configuring supply-chain cooldowns (`global-min-publish-age`), auditing with `cargo-audit`/`cargo-deny`/`cargo-vet`, pruning unused deps/features, proving semver compatibility, or publishing crates.

## Contents

- [Dependency hygiene with cargo built-ins](#dependency-hygiene-with-cargo-built-ins)
- [Dependency cooldowns (Rust 1.100+)](#dependency-cooldowns-rust-1100)
- [Auditing the dependency graph](#auditing-the-dependency-graph)
- [Licensing and attribution](#licensing-and-attribution)
- [Finding unused dependencies and features](#finding-unused-dependencies-and-features)
- [Proving a release is not breaking](#proving-a-release-is-not-breaking)
- [Publishing to a registry and workspace releases](#publishing-to-a-registry-and-workspace-releases)
- [Provenance, SBOM and signing](#provenance-sbom-and-signing)
- [Pre-release checklist](#pre-release-checklist)

## Dependency hygiene with cargo built-ins

Never hand-edit dependency tables: `cargo add` writes the manifest entry, feature flags, and lockfile together. In a workspace, centralize versions in `[workspace.dependencies]` with `default-features = false` and opt into features per member (`M-CARGO-WORKSPACE`). `[CARGO]` `[MSRG]`

```bash
cargo add serde --no-default-features --features derive
cargo remove serde_json
cargo update serde --precise 1.0.219   # pin one crate without disturbing the graph
```

Inspect transitive graphs and duplicate versions before approving any new dependency:

```bash
cargo tree -d                      # list duplicate crate versions (implies --invert)
cargo tree -i serde                # reverse edges pulling a crate in
cargo tree -e features -i serde    # which crate enabled each feature
```

## Dependency cooldowns (Rust 1.100+)

Malicious crate releases are frequently caught within hours or days of publication. Rust 1.100 stabilized minimum publish-age resolution (dependency cooldowns) directly in `.cargo/config.toml`: `[CARGO]`

```toml
# .cargo/config.toml
[registry]
global-min-publish-age = "3 days"
```

When an urgent security fix needs a fresher release, override a single update explicitly:

```bash
CARGO_RESOLVER_INCOMPATIBLE_PUBLISH_AGE=allow cargo update <crate> --precise <version>
```

`cargo install` ignores project-local `.cargo/config.toml` (including its cooldown); put the cooldown in `$CARGO_HOME/config.toml` if you want it to apply to installs. Pin tooling explicitly (`cargo install foo@1.2.3`); from Cargo 1.100 the published `.crate` lockfile is used by default, so `--locked` is a no-op.

## Auditing the dependency graph

- **`cargo audit`** checks `Cargo.lock` against the RustSec advisory database. Configuration lives in `.cargo/audit.toml` (current dir) or `$CARGO_HOME/audit.toml` — it does not walk parent directories and never reads `Cargo.toml`. Every ignored advisory must document *why* the vulnerable path is unreachable and when to re-evaluate: `[SEC]`

```toml
# .cargo/audit.toml
[advisories]
ignore = [
    # Unreachable: vulnerable code path is behind a feature we never enable.
    "RUSTSEC-2024-0001",
]
```

- **`cargo deny`** enforces advisories, banned crates, duplicate versions, sources, and license allow-lists (`deny.toml`, `.deny.toml`, `.cargo/deny.toml`, or `.config/deny.toml`, walking up parent directories): `[DENY]`

```toml
# deny.toml
[advisories]
unmaintained = "workspace"   # scope (`all`, `workspace`, `transitive`, `none`), NOT a severity

[bans]
multiple-versions = "warn"
wildcards = "deny"
deny = [{ crate = "openssl", reason = "use rustls instead" }]

[licenses]
allow = ["MIT", "Apache-2.0", "Apache-2.0 WITH LLVM-exception", "BSD-3-Clause", "ISC", "Unicode-3.0"]

[sources]
unknown-registry = "deny"
unknown-git = "deny"
```

- **`cargo vet`** adds human-signed audit verification for third-party crates, catching supply-chain compromises before a RustSec advisory exists. [cargo-vet](https://github.com/mozilla/cargo-vet)

## Licensing and attribution

`cargo deny check licenses` validates the allow-list; [`cargo-about`](https://github.com/EmbarkStudios/cargo-about) renders the full third-party attribution notice file shipped alongside binaries:

```bash
cargo install --locked cargo-about
cargo about init
cargo about generate about.hbs > THIRD_PARTY_LICENSES.html
```

## Finding unused dependencies and features

Unused crates and features still compile, bloat binaries, and expand the audit surface:

| Tool | Mechanism | Trade-off |
|---|---|---|
| `[lints.cargo] unused_dependencies = "warn"` *(Rust 1.100+)* | Built-in Cargo lint | Zero extra install; run with `--workspace --all-targets` so shared bin deps are seen `[CARGO]` |
| [`cargo-shear`](https://github.com/Boshen/cargo-shear) | Fast AST-based import scanner (with `--fix`) | Fast on stable; minor edge cases on macro-generated imports |
| [`cargo-machete`](https://github.com/bnjbvr/cargo-machete) | Fast heuristic manifest/source check | Fast CI drop-in; approximate |
| [`cargo-udeps`](https://github.com/est31/cargo-udeps) | Real rustc linkage analysis | Exact, but requires nightly and full compile |
| [`cargo-features-manager`](https://crates.io/crates/cargo-features-manager) | Prunes unused dependency features | Shrinks transitive graph; verify behavior/perf features manually |

## Proving a release is not breaking

- **`cargo semver-checks`** compares rustdoc JSON of the published baseline against the working crate to catch breaking public API changes (`0` = clean, `100` = semver violation, `101` = tool/build error — never treat `101` as a pass). [cargo-semver-checks](https://github.com/obi1kenobi/cargo-semver-checks)
- **`cargo public-api diff latest`** renders the entire public API surface as a diffable text snapshot (requires recent nightly) so reviewers verify API deltas directly. [cargo-public-api](https://github.com/cargo-public-api/cargo-public-api)

## Publishing to a registry and workspace releases

Always verify the packaged tarball — it can differ from the working tree if `build.rs` inputs, schemas, or templates are excluded: `[CARGO]`

```bash
cargo package --allow-dirty
cargo publish --dry-run --allow-dirty
```

- Set complete `[package]` metadata (`description`, `license`, `repository`, `readme`, `keywords`, `categories`, `rust-version`).
- Pin companion proc-macro crates to exact versions (`mycrate-proc = "=1.2.3"`) and publish them together (`M-MACRO-VERSION-PIN`). `[MSRG]`
- Use `CARGO_REGISTRY_TOKEN` in CI (avoid committing credentials); behind corporate registry mirrors, pass `--registry crates-io` to bypass source replacement.
- For multi-crate workspaces with interdependent published libraries, automate topological version bumping, changelogs, and ordered publishing with [`release-plz`](https://release-plz.dev/) or [`cargo-release`](https://github.com/crate-ci/cargo-release).

## Provenance, SBOM and signing

An audit of a running service starts from the artifact, not the repository: the lockfile is not in the container, and `Cargo.lock` proves nothing about the binary that is actually deployed. Produce evidence with the build.

- **`cargo auditable build`** embeds the dependency list in the executable, so `trivy`, `grype`, and `cargo audit bin` can report CVEs against a shipped binary with zero extra bookkeeping. On nightly, Cargo's own SBOM precursor records it more precisely.
- **`cargo cyclonedx`** (or `cargo sbom`) emits CycloneDX/SPDX for procurement and for the EU Cyber Resilience Act's SBOM expectation; ship it as a release asset and attach it to the image as an attestation.
- **Sign what you ship:** `cosign sign` keyless (OIDC identity) plus `cosign attest --predicate sbom.json`; verify signatures in the admission controller (Kyverno / policy-controller) so an unsigned image cannot start. Sign the crate tarball too if you publish tools.
- **Record the chain:** `--locked` + builder image digest + `--remap-path-prefix` (byte-stable paths) + SBOM + signature + build provenance (`actions/attest-build-provenance`). That bundle is what an auditor asks for, and it is reproducible from the tag.
- **`cargo geiger`** counts `unsafe` in the graph — trend it rather than reading one number; a jump is worth a review even with clean advisories.
- **`cargo vet`** is the only control here that catches a compromised-but-not-yet-advisory release: human-signed audits recorded per crate version.

## Pre-release checklist

The CI gate in [deployment.md](deployment.md#ci-pipeline) already covers format, clippy, tests, doctests, docs, and `audit`/`deny`. Release adds only what CI cannot answer:

```bash
cargo hack check --feature-powerset --no-dev-deps   # libraries with features
cargo semver-checks                                 # published libraries
cargo package --allow-dirty                         # published libraries: inspect the tarball
cargo build --release --locked
ldd target/release/myapp                            # static, or expected libc only
./target/release/myapp --version
```

If a bad crate reaches a registry, reverse it immediately with `cargo yank --version <ver>`.
