# kind Cluster Lifecycle

Load this reference when: writing or reviewing a kind configuration, choosing node topology, exposing host ports, switching CNI or kube-proxy mode, or rebuilding a cluster that drifted.

## Shape of a cluster

kind runs each node as a Docker container running kubelet and containerd. `kind create cluster` bootstraps a control-plane node with kubeadm and joins workers to it. The Docker network is the node network.

Consequences that drive every rule below:

- Node containers are disposable; a manual edit inside one is lost on recreate.
- Pod IPs come from `podSubnet`; service IPs come from `serviceSubnet`; neither is a stable host-side address. Use `kubectl port-forward` or a host port mapping.
- `localhost` inside a node is the node's own namespace, not the host.
- Images exist per node. Loading into one worker does not load the other.

## Configuration skeleton

Start from [../assets/kind-cluster-config.yaml](../assets/kind-cluster-config.yaml). The fields that matter:

| Field | Use |
|---|---|
| `nodes[].role` | `control-plane` exactly once for a simple cluster; `worker` for the rest |
| `nodes[].image` | exact `kindest/node` tag plus `@sha256` digest from your kind release notes |
| `nodes[].extraPortMappings` | host port to node port; only on nodes that run the ingress controller |
| `nodes[].extraMounts` | host files into a node, e.g. a `certs.d` directory |
| `nodes[].kubeadmConfigPatches` | labels, taints, kubelet args, feature gates |
| `networking.disableDefaultCNI` | disable kindnet only when installing another CNI |
| `networking.podSubnet` | must match the replacement CNI's pod CIDR |
| `networking.kubeProxyMode` | `iptables` (default) or `nftables` |
| `containerdConfigPatches` | registry mirrors, config paths, containerd tuning |

The node image tag is not the kind version. `kind version` names the tool; the release notes name the node images it supports. Keep the two in one file so an upgrade changes both together. Run a tagged kind release in CI; HEAD is for Kubernetes development.

## Pre-pull and create

```bash
docker pull kindest/node:v1.37.0@sha256:<digest>   # tag@digest from your release notes
kind create cluster --name dev --config kind-cluster-config.yaml
kubectl config current-context           # kind-dev
kubectl wait --for=condition=Ready node --all --timeout=180s
```

`kind create cluster` pulls the node image only when the reference is absent locally. A pre-pull makes creation fast and turns a network failure into an explicit earlier step. If creation stalls on "Ensuring node image", the image is not local and the registry path is slow.

On failure, keep the containers for inspection and export logs:

```bash
kind create cluster --name dev --config kind-cluster-config.yaml --retain
kind export logs --name dev /tmp/kind-dev-logs
```

## Multi-node and ingress

Three nodes are enough to exercise scheduling and anti-affinity on a laptop. Add workers only for a workload that needs them.

There are two current ways to expose traffic:

**Default: cloud-provider-kind.** kind's own guide uses it for `Ingress`, `Gateway`, and `Service type=LoadBalancer`; no third-party controller is required.

```bash
go install sigs.k8s.io/cloud-provider-kind@v0.9.0   # or a newer pinned release
cloud-provider-kind                                 # keep it running in its own terminal
kubectl label node dev-control-plane \
  node.kubernetes.io/exclude-from-external-load-balancers-
kubectl get ingress,svc
```

It runs on the host, needs Docker access and privileges to bind ports, and provisions addresses for the cluster. The label removal lets a load balancer reach workloads on the control-plane, which is where kind schedules them by default; reapply that label change after every recreate, or script it into the create step.

**Fixed host ports: a port-mapped controller.** Use this when you need 80/443 on the host and do not want an extra host process.

1. Map host 80/443 to the node that runs the controller with `extraPortMappings`.
2. Label that node `ingress-ready=true` with a `kubeadmConfigPatches` label.
3. Install a controller whose node selector uses the label, whose container uses `hostPort` 80/443, and which tolerates the control-plane taint if it runs there.

Both host ports must be free before create. A bind failure at create time is `port is already allocated`; a bind failure after create is the controller's pod event.

Verify what is actually exposed:

```bash
docker port dev-control-plane
kubectl get ingress,svc
kubectl get pods -A -o wide | grep -i ingress
```

## CNI

kindnet is installed by default and is sufficient for local development. Two rules:

- Run exactly one CNI. Installing a second over kindnet produces duplicate routes and pods that resolve sometimes.
- `disableDefaultCNI: true` requires a replacement installed before workloads schedule, plus a `podSubnet` matching that CNI. A cluster with the default disabled and no CNI has every node `NotReady` for a reason that reads like a kubelet failure.

```bash
kubectl get pods -n kube-system -l app=kindnet
kubectl get pods -A -o wide | grep -Ei 'calico|cilium|flannel'
```

## kube-proxy mode

`iptables` remains the default and is the safest compatibility choice. `nftables` is GA since Kubernetes 1.35 and is the modern path, but it requires the `nft` CLI 1.0.1 or later and Linux kernel 5.13 or later. Check the node before selecting it:

```bash
docker exec dev-control-plane nft --version
docker exec dev-control-plane uname -r
kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' | grep '^mode:'   # if set via kubeadm
kubectl -n kube-system get ds kube-proxy -o yaml | grep -i -- '--mode'
```

A kernel older than 5.13 can be forced for development with `nftables.skipKernelVersionCheck`, but that is not a production answer.

## Feature gates and API knobs

Feature gates belong in `kubeadmConfigPatches`, with one patch per component:

```yaml
kubeadmConfigPatches:
  - |
    kind: ClusterConfiguration
    apiServer:
      extraArgs:
        "feature-gates": "SomeGate=true"
  - |
    kind: InitConfiguration
    nodeRegistration:
      kubeletExtraArgs:
        "feature-gates": "SomeGate=true"
```

Apply a gate to every component that reads it. A gate set only on the API server produces a control plane that accepts an object the kubelet cannot act on. Prefer a kind node image whose Kubernetes version already has the feature, and drop the gate from the config once it graduates.

## Kubeconfig and names

```bash
kind get clusters
kind export kubeconfig --name dev
kubectl config use-context kind-dev
kind get kubeconfig --name dev > /tmp/dev.kubeconfig
```

Named clusters get `kind-<name>` contexts. Two clusters with the same node names do not collide because containers are prefixed by cluster name. `kubectl` skew beyond one minor version from the API server produces confusing discovery errors; keep `kubectl` within the documented skew.

## Delete and recreate

```bash
kind delete cluster --name dev
kind delete clusters --all
```

Deletion removes the node containers and the kubeconfig context; the Docker network goes away with the last cluster using it. Data inside the cluster is gone; anything worth keeping belongs outside the cluster.

Recreate from the same config in CI:

```bash
kind create cluster --name ci --config kind-cluster-config.yaml
kubectl wait --for=condition=Ready node --all --timeout=180s
kubectl -n kube-system wait --for=condition=Available deploy --all --timeout=180s
```

A recreate that needs a command not in the config or the repo is a missing step, not a cluster quirk.

## Verification

```bash
kind get clusters
kubectl get nodes -o wide
kubectl -n kube-system get pods
docker exec dev-control-plane systemctl status kubelet --no-pager
docker exec dev-control-plane crictl ps
```

Nodes `Ready` plus `kube-system` healthy is the minimum. The node's own kubelet and containerd state explain anything below that.
