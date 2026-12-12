**Load this reference when:** building the controller image, choosing how users install the operator, applying or upgrading CRDs, cutting a release, or rolling back.

## Image

```dockerfile
ARG GO_VERSION=1.27
FROM golang:${GO_VERSION}-bookworm AS builder
WORKDIR /src
COPY go.* ./
RUN go mod download
COPY . .
RUN --mount=type=cache,target=/root/.cache/go-build \
	CGO_ENABLED=0 go build -trimpath \
	-ldflags="-s -w -X main.version=$(git describe --tags --always)" \
	-o /out/manager ./cmd/manager

FROM gcr.io/distroless/static-debian13:nonroot
COPY --from=builder /out/manager /manager
USER 65532:65532
ENTRYPOINT ["/manager"]
```

- **`CGO_ENABLED=0`** so the binary runs on distroless/scratch; `-trimpath` for reproducible paths.
- **Version at link time**, printed by `--version`: a support ticket without a build is unsolvable.
- **Pin by digest in the manifests** (`image: repo/thing@sha256:…`), not by a mutable tag; a controller with cluster-wide write access is the worst place for a silent upgrade.
- **Non-root, read-only root filesystem, `RuntimeDefault` seccomp, all capabilities dropped** — see [security.md](security.md#supply-chain-for-a-controller).
- **Multi-arch** via `docker buildx build --platform linux/amd64,linux/arm64`; a single-arch controller image surprises every ARM cluster.

## Packaging

| Channel | Best for | Gotchas |
|---|---|---|
| **Kustomize** (`config/`) | internal installs, GitOps | users must edit overlays; no values schema |
| **Helm** | distribution with configuration | `crds/` is **not templated and not upgraded** by `helm upgrade` — CRDs must be applied separately |
| **OLM bundle** | marketplaces, multi-tenant platforms, upgrade graphs | CSV permissions are reviewed by users; the bundle is the trust boundary |

- **Kustomize is the default** because it is what `kubebuilder` scaffolds and what `make deploy` uses; keep `config/default` installable with one command.
- **If you ship Helm**, apply CRDs in a separate step or a pre-install hook that is idempotent; a `helm upgrade` that skips the CRD leaves the controller expecting fields the API server rejects.
- **Deployment vs StatefulSet**: the manager is stateless — one `Deployment` with leader election, never a `StatefulSet` unless you have a real ordering requirement.

## Applying a CRD

- **`kubectl apply --server-side` for CRDs.** The client-side `last-applied-configuration` annotation has a size cap (~256 KiB), and a large OpenAPI schema exceeds it; SSA has no such annotation.
- **Order matters:** CRDs → RBAC → deployment. A controller that starts before its CRD exists fails its informer and retries; not fatal, but noisy and slow.
- **Keep the rendered CRD under version control and diff it in CI.** A schema change that is not in Git is drift; `controller-gen` output must match the committed file.
- **Never hand-edit a CRD in a cluster.** The next apply reverts it, and the window in between is an unpredictable API.

## Upgrade

The controller is stateless; the **CRD is the state**. Upgrades are therefore shaped by the storage schema, not the binary.

1. **Additive only within a served version.** New optional fields, new enum values, new printer columns. Removing a field or changing its type needs a new version.
2. **New version:** add it as served, keep the old one as storage until migration completes, ship conversion, test the round trip.
3. **Migrate storage:** rewrite objects (a one-shot job) or use `StorageVersionMigration` where available; then confirm `status.storedVersions` lists only the intended version.
4. **Then drop the old version** — in a later release, after stored objects are clean. Dropping first strands every object still persisted at the old version.

**Never combine "code stops using field X" and "schema removes field X" in one release.** Two releases: stop writing, then remove. That window is what makes rollback possible.

## Rollback

| Artifact | Rollback | Notes |
|---|---|---|
| Controller image | re-pin the previous digest | safe; the CRD did not change |
| Config/flags | revert the overlay | safe |
| CRD schema | **generally not possible** | objects may already carry new fields; removing them is data loss |
| Storage version | **not reversible** without a migration | plan the downgrade before migrating |

Write the rollback procedure down and exercise the image rollback in kind; a documented "CRD rollback is forward-only" is acceptable, an untested assumption is not.

## OLM

For distribution through OperatorHub or a platform's catalog:

- **Bundle**: `bundle/manifests/*.clusterserviceversion.yaml` plus the CRDs; validate with `operator-sdk bundle validate ./bundle`.
- **Channels**: `alpha`/`beta`/`stable` with explicit upgrade edges; `replaces`/`skipRange` decide what users can jump from, and a missing edge strands installs.
- **`InstallModes`**: declare `AllNamespaces`/`SingleNamespace`/`OwnNamespace` honestly; a CSV that claims a mode the controller does not implement fails at install.
- **CSV permissions are generated from markers**, not typed by hand; they are the RBAC a reviewer sees before install.
- **Upgrade testing** goes through the catalog (`opm index add`), not `kubectl apply` — the failure mode you want to catch is a bad upgrade edge.

## Release evidence

Keep these with the release, not in someone's shell history:

- The rendered manifests and the CRD schema hash.
- The image digest and its signature/SBOM.
- The kind E2E artifact and the `operator-chaos` report.
- The upgrade run's `storedVersions` output and the conditions of a CR created by the previous version.
- The compatibility statement: which Kubernetes minors and which CRD versions this release serves.

## Sources

| Tag | Source |
|---|---|
| `[K8SAPI]` | CRD versioning and storage migration — https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/ |
| `[OLM]` | OLM bundle, channels, upgrade graph — https://olm.operatorframework.io/docs/ |
| `[KUBEBUILDER]` | Deploy and distribute with kustomize — https://book.kubebuilder.io/quick-start |
| `[HELM]` | Helm CRD caveats — https://helm.sh/docs/chart_best_practices/custom_resource_definitions/ |
