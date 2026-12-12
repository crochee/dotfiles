# Registry and Network

Load this reference when: configuring Docker or containerd registry mirrors, pulling through a proxy, moving images into a cluster without a registry, or making a local cluster work offline.

## Three pull paths

A local cluster has three independent network clients. Fix the one that is failing, not all three at once.

| Path | Configures | Proves it with |
|---|---|---|
| Host Docker daemon | `/etc/docker/daemon.json`, systemd proxy drop-in | `docker pull <ref>` |
| Node containerd | `certs.d` hosts files or `containerdConfigPatches` | `docker exec <node> crictl pull <ref>` |
| kubelet | image reference plus pull policy | pod events and `crictl images` |

A mirror that speeds the host does nothing for kubelet. A mirror that works inside one node may not be mounted in the others.

## Host Docker mirrors

Registry mirrors only redirect Docker Hub pulls. They do not make ghcr.io, quay.io, or registry.k8s.io faster.

```json
{
  "registry-mirrors": [
    "https://mirror-a.example",
    "https://mirror-b.example"
  ],
  "features": { "buildkit": true }
}
```

```bash
sudo mkdir -p /etc/docker
sudo cp daemon.json /etc/docker/daemon.json
sudo systemctl restart docker
docker info --format '{{json .RegistryConfig.Mirrors}}'
```

Two properties decide whether a mirror helps:

- **Liveness.** A dead mirror delays every pull until the fallback.
- **Cache state.** A hit serves from local storage; a miss proxies upstream, so it is only as fast as that path. Measure both before recommending one.

Verify with a real pull, not the config file:

```bash
docker pull nginx:1.27-alpine                           # daemon uses the mirror for Docker Hub
docker pull <mirror-host>/library/nginx:1.27-alpine     # direct endpoint check
```

## Node containerd mirrors

### Preferred: `certs.d` hosts files

kind v0.27.0 and later configure containerd to read `/etc/containerd/certs.d`. Mount a directory of hosts files into every node with `extraMounts`:

```yaml
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0
    extraMounts:
      - hostPath: ./containerd-certs.d
        containerPath: /etc/containerd/certs.d
        readOnly: true
  - role: worker
    image: kindest/node:v1.37.0
    extraMounts:
      - hostPath: ./containerd-certs.d
        containerPath: /etc/containerd/certs.d
        readOnly: true
```

```text
containerd-certs.d/
└── docker.io/
    └── hosts.toml
```

```toml
server = "https://registry-1.docker.io"

[host."https://mirror-a.example"]
  capabilities = ["pull", "resolve"]

[host."https://mirror-b.example"]
  capabilities = ["pull", "resolve"]
```

`server` is the canonical upstream; `host.*` entries are candidate endpoints for pulls. Mount the same directory in every node. Verify inside a node:

```bash
docker exec dev-worker cat /etc/containerd/certs.d/docker.io/hosts.toml
docker exec dev-worker crictl pull docker.io/library/nginx:1.27-alpine
```

### Alternative: `containerdConfigPatches`

Patches are appended to the node's `/etc/containerd/config.toml`. Match the file's config version and plugin IDs exactly; containerd 2.x moved registry settings from the CRI plugin to `io.containerd.cri.v1.images`. The `registry.mirrors` form is deprecated in containerd 2.x; use these patches only when you cannot mount a `certs.d` directory.

Check the node first:

```bash
docker run --rm --entrypoint head -n 5 <node-image> /etc/containerd/config.toml
docker exec dev-control-plane head -n 5 /etc/containerd/config.toml
```

containerd 1.x (config version 2):

```yaml
containerdConfigPatches:
  - |-
    [plugins."io.containerd.grpc.v1.cri".registry.mirrors."docker.io"]
      endpoint = ["https://mirror-a.example", "https://registry-1.docker.io"]
```

containerd 2.x native config (version 3):

```yaml
containerdConfigPatches:
  - |-
    [plugins."io.containerd.cri.v1.images".registry.mirrors."docker.io"]
      endpoint = ["https://mirror-a.example", "https://registry-1.docker.io"]
```

A patch with the wrong version or plugin ID is ignored or rejected at startup. If containerd rejects it, kubelet fails and the node is `NotReady`; if it is ignored, pulls silently miss the mirror. Prefer `certs.d` when the node image supports it, because it is version-stable and can be changed without editing containerd's main config.

## Pre-pulling the node image

kind pulls `nodes[].image` when the reference is absent on the host. On a slow network, do that step separately so a failure is unambiguous:

```bash
docker pull kindest/node:v1.37.0
docker image inspect kindest/node:v1.37.0 --format '{{json .RepoDigests}}'
```

If you pull through a mirror, the `nodes[].image` value must be the same mirror reference. A tag from one registry is not the same image as the tag from another; compare digests when correctness matters.

## Proxies

Docker daemon (systemd):

```ini
# /etc/systemd/system/docker.service.d/http-proxy.conf
[Service]
Environment="HTTP_PROXY=http://proxy.example:3128"
Environment="HTTPS_PROXY=http://proxy.example:3128"
Environment="NO_PROXY=localhost,127.0.0.1,172.18.0.0/16,10.244.0.0/16,10.96.0.0/12"
# 172.18.0.0/16 is the default kind network; check `docker network inspect kind`.
```

kind can pass proxy settings from the Docker client config into node containers, where the entrypoint writes them for containerd and kubelet. Keep `NO_PROXY` generous: pod, service, and node subnets must bypass the proxy, or cluster-internal traffic takes a detour it cannot survive.

```bash
docker exec dev-worker systemctl show-environment | grep -i proxy
docker exec dev-worker env | grep -i proxy
```

## Moving images without a registry

| Method | Command shape | Trade-off |
|---|---|---|
| Build and load | `buildx --load`, then `kind load docker-image` | simplest; breaks on Docker 29's containerd store |
| Single-platform archive | `docker image save --platform`, then `kind load image-archive` | documented workaround; one platform |
| Direct import | `docker save`, then `docker exec <node> ctr -n k8s.io images import` | explicit per node; good for scripts |
| Local registry | run `registry:3`, push, pull | best for repeated loads and several nodes |

Local registry on the kind network, after the cluster exists:

```bash
docker run -d --restart=always --name kind-registry \
  -p 127.0.0.1:5001:5000 --network bridge registry:3

docker network connect kind kind-registry    # once; skip if already connected
```

The host pushes to `localhost:5001`; the nodes must map that reference to the registry container on the kind network:

```toml
# containerd-certs.d/localhost:5001/hosts.toml
[host."http://kind-registry:5000"]
  capabilities = ["pull", "resolve"]
```

```bash
docker tag app:dev localhost:5001/app:dev
docker push localhost:5001/app:dev
```

The manifest references `localhost:5001/app:dev`. The node's containerd reads the hosts file and pulls from `kind-registry:5000`; the pod never dials that address. Mount the same `certs.d` directory into every node.

## Private registries

`docker login` on the host does not authenticate kubelet. For a private registry, create a `kubernetes.io/dockerconfigjson` Secret in the workload namespace and reference it from the pod or its ServiceAccount:

```bash
kubectl create secret docker-registry regcred \
  --docker-server=registry.example \
  --docker-username="$USER" \
  --docker-password="$TOKEN"
```

```yaml
spec:
  imagePullSecrets:
    - name: regcred
```

Node-level containerd credentials are a separate configuration; use them only when every workload on the node needs the same access. Keep credentials out of images and manifests.

## Air-gapped checklist

1. Pre-pull the exact node image on the host.
2. Pre-pull every addon image (CNI, ingress, cert-manager) and load or push it.
3. Load the application images into every node, or run a local registry.
4. Set `imagePullPolicy: IfNotPresent` on every local workload, and never deploy with `:latest`.
5. Do not use ACME or any issuer that needs outbound DNS or HTTP.
6. If using cloud-provider-kind, use `cloud-provider-kind list-images` to find its proxy image and pre-pull it, or point `CLOUD_PROVIDER_KIND_REGISTRY_URL` at a mirror.
7. Disconnect the network and rebuild once to prove nothing reaches out.

## Verification

```bash
docker info --format '{{json .RegistryConfig.Mirrors}}'
docker exec dev-control-plane cat /etc/containerd/config.toml | head -n 20
docker exec dev-worker crictl pull docker.io/library/nginx:1.27-alpine
docker exec dev-worker crictl images
kubectl run netcheck --image=busybox:1.36 --restart=Never -- sleep 3600
kubectl describe pod netcheck | sed -n '/Events/,$p'
```

A pull that succeeds on the host and fails in the node narrows the fault to containerd's configuration, DNS, or the proxy path. Test the node as a separate machine.
