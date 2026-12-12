# Docker Build for Local Kubernetes

Load this reference when: writing or reviewing the Dockerfile and build command for an image that must run in a local kind cluster, choosing a platform or cache strategy, or exporting the result without a registry.

## What the node actually consumes

kubelet asks containerd for a reference such as `app:dev`. The image must exist in the node's image store, be built for the node's OS and CPU architecture, and carry a tag the manifest names exactly.

Three facts decide most failures:

- **Architecture.** A `linux/arm64` image on an `amd64` node pulls and then fails at exec. On the common 64-bit hosts, `uname -m` reports `x86_64` or `aarch64`; buildx names those `linux/amd64` and `linux/arm64`.
- **Reference.** `app:dev` is not `docker.io/library/app:dev`. Tag and manifest must agree character for character.
- **Pull policy.** A tag other than `latest` defaults to `IfNotPresent`; `latest` defaults to `Always`. A loaded image plus `Always` is `ImagePullBackOff` with no network involved.

## Dockerfile checklist

| Concern | Rule | Why |
|---|---|---|
| Build and runtime split | multi-stage; only the artifact enters the final stage | compiler, source, and package caches stay out |
| Base image | pinned by digest; a tag plus a comment is a starting point, not a pin | `latest` makes rebuilds a different program |
| Dependency layer | copy manifests first, install, then copy source | source edits do not redownload dependencies |
| Ignore file | `.dockerignore` excludes `.git`, build output, local env files | smaller context, no leaked secrets |
| Secrets | `RUN --mount=type=secret`; never `ARG` or `COPY` a key | layers are readable forever |
| Package cache | `RUN --mount=type=cache,target=...` | rebuilds reuse downloads |
| Runtime user | create a non-root user and `USER` it | container escape starts from UID 0 otherwise |
| Entrypoint | exec form (`["app"]`), one process, signals reach it | shell form swallows SIGTERM |
| Metadata | OCI labels for source, revision, and version | image provenance is queryable |
| Health | app-level probe endpoint; omit `HEALTHCHECK` if Kubernetes probes it | one owner for liveness |

A minimal shape is in [../assets/Dockerfile](../assets/Dockerfile).

## Build invocation

```bash
PLATFORM=linux/amd64                 # linux/arm64 on ARM hosts
docker buildx build \
  --platform "$PLATFORM" \
  --load \
  --tag app:dev \
  --label org.opencontainers.image.source="$PWD" \
  .
```

- `--load` writes the result into the local image store. Without an output flag, buildx's default output is cache-only.
- One `--platform` plus `--load` keeps a single-platform image. Multi-platform output belongs in a registry, not the local store.
- Attestations (SBOM, provenance) add manifests to the index. They are valuable on a registry push; when saving an image for kind, export a single platform (see below).
- `--pull` is a deliberate refresh, not a default. `--no-cache` is a diagnostic, not a build mode.
- `--progress=plain` when a build hangs with no useful layer output.
- The export blocks below reuse `PLATFORM`; set it once per shell.

## Reproducibility

Reproducible means two clean builds from the same commit produce the same image config and layers. The levers:

1. Pin every base image to a digest. A tag is a pointer that moves.
2. Lock dependencies (`go.sum`, `package-lock.json`, `uv.lock`, `Cargo.lock`) and copy the lockfile into the build.
3. Set `SOURCE_DATE_EPOCH` where the toolchain supports it, and avoid embedding wall-clock timestamps.
4. Sort generated file lists; do not `COPY` a directory whose order the filesystem chooses.
5. Keep the build context stable with `.dockerignore`.

Verify with a clean build, then compare the config digest:

```bash
docker buildx build --no-cache --platform "$PLATFORM" --load -t app:verify .
docker image inspect -f '{{.Id}}' app:verify
```

A changed image ID across identical inputs names the nondeterministic step. The fix is in the Dockerfile or the build args, not in the comparison.

## Image store and export for kind

Docker Engine 29 may use the containerd image store, where `docker save` writes an OCI index covering every platform. `kind load docker-image` imports with `--all-platforms`; when a foreign platform's blobs are absent, it fails with `content digest …: not found` ([KINDISSUE](https://github.com/kubernetes-sigs/kind/issues/3795)).

Use the documented single-platform path:

```bash
docker image save --platform "$PLATFORM" --output /tmp/app.tar app:dev
kind load image-archive /tmp/app.tar --name dev
```

If that still fails, import directly into each node:

```bash
for node in $(kind get nodes --name dev); do
  docker save --platform "$PLATFORM" app:dev |
    docker exec -i --privileged "$node" \
      ctr -n k8s.io images import --digests --snapshotter=overlayfs -
done
```

Check what the node sees, not what the host sees:

```bash
docker exec dev-worker crictl images | grep app:dev
```

## Local registry instead of loading

When the same image is loaded repeatedly or several nodes need it, run a registry on the kind network once and push to it. The cluster then pulls by reference, and image size stops mattering to the rebuild loop. The wiring, including the `certs.d` file that points the node at the registry container, is in [registry-and-network.md](registry-and-network.md).

## Verification

```bash
docker buildx version
docker image inspect -f '{{.Os}}/{{.Architecture}}' app:dev   # must equal $PLATFORM
docker run --rm app:dev --help
docker history --no-trunc app:dev | head
docker exec dev-worker crictl images | grep app:dev
```

`docker history` showing a secret, a compiler toolchain, or a shell in the final stage means the multi-stage boundary moved.
