# Kind cluster (6 nodes, 1.37)

Kindnet CNI, kube-proxy `nftables`. cert-manager is deployed after — see `k8s/cert-manager/README.md`.

## Prerequisites

- Docker installed; host registry mirrors at `/etc/docker/daemon.json` (archived in `k8s/host/daemon.json`):

  ```bash
  sudo mkdir -p /etc/docker
  sudo cp "$DOTFILES_DIR/k8s/host/daemon.json" /etc/docker/daemon.json
  sudo systemctl restart docker
  docker info --format '{{json .RegistryConfig.Mirrors}}'   # must not be []
  ```

- Node image pre-pulled from the DaoCloud mirror. `kind create cluster` only
  pulls when the ref is missing locally, and Docker Hub layer downloads do not
  finish on this network (see [Network](#network)):

  ```bash
  docker pull docker.m.daocloud.io/kindest/node:v1.37.0
  docker image inspect docker.m.daocloud.io/kindest/node:v1.37.0 \
      --format '{{json .RepoDigests}}'   # must contain sha256:a1ed56cf… (kind v0.33.0 default)
  ```

- `kind`, `kubectl` (mise-managed), `$DOTFILES_DIR/bin` on PATH.

## Create

```bash
kind create cluster --config=$DOTFILES_DIR/k8s/kind-cluster-config.yaml

kubectl get nodes                                                   # 6x Ready
kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' | grep ^mode:    # mode: nftables
```

The config pins `nodes[].image` to the mirror ref, so no Docker Hub access
happens at create time. Node IPs come from the docker network subnet (default
`172.18.0.0/16`).

## In-cluster image pulls

`containerdConfigPatches` in `kind-cluster-config.yaml` maps docker.io,
registry.k8s.io, gcr.io, ghcr.io and quay.io to the DaoCloud mirrors, so a pod
pulling `nginx:1.27-alpine` resolves through `docker.m.daocloud.io`. Verify
inside a node:

```bash
docker exec kind-worker crictl pull docker.io/library/nginx:1.27-alpine
```

Mirror speed depends on cache state; a cold image can take minutes at ~0.3 KB/s.
For images that must be instant, or that the mirror does not carry, load them
from the host instead:

```bash
docker pull nginx:1.28-alpine       # once, on the host, via the mirror
bin/kind-load nginx:1.28-alpine     # into every node
```

`bin/kind-load` exists because `kind load docker-image` is broken with Docker
29's containerd image store (`docker save` writes a multi-platform OCI index,
`ctr import --all-platforms` then fails with `content digest …: not found`,
[kind#3795](https://github.com/kubernetes-sigs/kind/issues/3795)). The script
saves a single platform and imports it node by node.

## Network

Measured from this host on 2026-12-12 (WSL2, Windows TUN proxy with fake-ip DNS
`198.18.0.0/16`):

| target | throughput |
| --- | --- |
| domestic (`mirrors.aliyun.com`) | 9.8 MB/s |
| international (cloudflare, github, ovh) | 28–134 KB/s |
| Docker Hub blob CDN (`production.cloudfront.docker.com`) | 0.3–1 KB/s |
| `docker.m.daocloud.io`, cache hit | 330–640 KB/s |
| `docker.m.daocloud.io`, cache miss | 0.3 KB/s |

So the bottleneck is the proxy's international egress, not Docker: a domestic
registry pull of a 60 MB image takes 4 s (`registry.cn-hangzhou.aliyuncs.com`)
while a 388 MB node image from Docker Hub never completes. Mirrors only help
when they already cache the blob.

If the proxy is fixed (a node with real bandwidth), fall back to direct pulls
and drop the mirror refs:

- dockerd itself: systemd drop-in
  `/etc/systemd/system/docker.service.d/http-proxy.conf` with
  `Environment="HTTP_PROXY=http://<windows-lan-ip>:<port>"` etc. The proxy must
  listen on the LAN address, not just `127.0.0.1` inside Windows; nothing on the
  WSL gateway is reachable today. `NO_PROXY` must include the kind subnets.
- kind nodes: kind v0.33.0 reads `proxies` from `~/.docker/config.json` and
  passes it into the node containers, where the entrypoint writes it to
  `/etc/systemd/system.conf.d/proxy-default-environment.conf` so containerd and
  kubelet inherit it (`NO_PROXY` for pod/service subnets is appended
  automatically).

## cert-manager

安装与验收（install.yaml → wait → ClusterIssuer → smoke）见 `k8s/cert-manager/README.md`。

## Smoke test

```bash
kubectl create deployment nginx --image=nginx:1.28-alpine
kubectl expose deployment nginx --port=80 --target-port=80
kubectl get svc nginx    # ClusterIP only (no LB in kind)
kubectl port-forward svc/nginx 8080:80    # from the host
```

## Troubleshooting

- **`kind create cluster` hangs at "Ensuring node image"**: the node image is
  not local and Docker Hub is throttled. Pre-pull the mirror ref (Prerequisites)
  and check that `nodes[].image` matches it exactly.
- **Pods stuck in `ContainerCreating`, `kubelet` reports `Pulling image`**:
  in-cluster mirror miss. Load the image with `bin/kind-load` or retry later
  when the mirror has the blob cached.
- **`kind load docker-image` → `content digest …: not found`**: Docker 29
  containerd image store, use `bin/kind-load`.
- **`short read: … 301 bytes`**: an old mirror returned an HTTP redirect
  instead of the blob; the current mirror list replaces those endpoints.
- **`kubectl` cannot reach the cluster / nodes NotReady after create**: give
  the workers ~40 s to register, then check
  `docker exec kind-worker systemctl status kubelet` and
  `journalctl -u kubelet -n 50`.
- **No pod network**: confirm `kubectl get pods -n kube-system -l app=kindnet`.
