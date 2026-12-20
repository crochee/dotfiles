---
name: local-k8s
description: "Builds a reproducible local Kubernetes loop: a pinned image built with BuildKit, loaded into every node of a multi-node kind cluster, and a working in-cluster TLS chain from a local issuer — each layer proven by a command. Use when standing up a local cluster, building or loading images into kind, installing cert-manager, issuing self-signed or private-CA certificates for local services, or diagnosing pull failures, NotReady nodes, webhook refusals, and image-store failures on a laptop or CI runner. Not for operator or controller authoring (k8s-operator), production cluster provisioning, or Helm chart design. 中文：本地 kind 集群、Docker 镜像构建与导入、cert-manager 与自签证书、拉取失败与网络排障。"
license: MIT
metadata:
  version: "1.2.0"
---

# Local Kubernetes

A local cluster is reproducible when the same image builds the same way, the same config yields the same nodes, and TLS is verified by a command rather than a browser exception. Build it in three layers and prove each:

| Layer | Artifact | Proof |
|---|---|---|
| Image | Dockerfile + buildx | the image runs; the node lists its tag |
| Cluster | kind config | every node is `Ready` |
| TLS | issuer + `Certificate` | `openssl verify` passes against `ca.crt` |

## When to Use

- Standing up a local or CI Kubernetes cluster for development, integration tests, or demos.
- Building an image locally and getting it into the cluster without a production registry.
- Installing cert-manager and issuing certificates for local ingress, webhooks, or services.
- Diagnosing a cluster that will not create, a pod stuck pulling, a node NotReady, or a certificate that will not validate.

Not for: authoring an operator or CRD (`k8s-operator`), production cluster provisioning, or Helm chart design.

## Prerequisites

- Docker Engine with BuildKit and buildx; `docker info` succeeds.
- `kind`, `kubectl`, and `cmctl` on `PATH`; `kubectl` within one minor of the node.
- `PLATFORM` set to the node architecture (`linux/amd64`, `linux/arm64`).
- Free host ports if ingress will publish 80/443.

Baseline used here: Docker Engine 29 + buildx, kind v0.33 with Kubernetes 1.37 nodes (default; the 1.38 node image landed on kind main for the next release), cert-manager v1.22, cloud-provider-kind v0.12+ for Ingress. Move the pinned node image and cert-manager manifest together when you upgrade.

## Workflow

1. **Freeze the versions.** Record `docker version`, `kind version`, `kubectl version --client`, the node image tag plus digest, and the cert-manager release in the cluster config or a small versions file. *Exit:* every versioned artifact has an exact tag plus digest, and no loop command uses `latest`.
2. **Build one image.** Multi-stage, base image pinned by digest, `.dockerignore` present, dependency layer before source, non-root runtime. Build for the node platform and load it: `docker buildx build --platform "$PLATFORM" --load -t app:dev .`. *Exit:* `docker image inspect --format '{{.Os}}/{{.Architecture}}' app:dev` matches `$PLATFORM`, and `docker run --rm app:dev` behaves.
3. **Create the cluster.** Pre-pull the node image, keep one topology file, create with a name, and wait for the API. *Exit:* every node is `Ready`, `kube-system` pods are ready, and the configured kube-proxy mode matches what the cluster reports.
4. **Deliver images.** Prefer build-on-host then load; use a unique tag and `imagePullPolicy: IfNotPresent`. When `kind load docker-image` fails on a containerd image store, export one platform and use `kind load image-archive`. *Exit:* `crictl images` inside a node lists the tag, and a pod runs with no pull event.
5. **Install the certificate baseline.** Apply the pinned cert-manager manifest, wait for its webhook, create a `ClusterIssuer`, then a smoke `Certificate`. *Exit:* the issuer reports `Ready=True` and `openssl verify` passes against the CA in the secret.
6. **Prove the surface.** Run a Deployment and Service, reach it with `kubectl port-forward`, then add ingress and TLS only after plain HTTP works. *Exit:* the service answers through `port-forward`, and an external TLS handshake validates with the exported CA.
7. **Delete and recreate.** Destroy the cluster and rebuild from the committed files. *Exit:* the second create reaches the same green state with no manual step, and the kubeconfig context is recreated.

## Quick Decisions

| Image path | Use when | Cost |
|---|---|---|
| `buildx --load` then load into kind | default local development | save/import cost grows with image size |
| Local registry (`registry:3`) | repeated loads, many nodes, CI | one extra container and registry config |
| In-cluster pull from a real registry | image already published | network and credentials |
| `kind load image-archive` | prebuilt tar, air-gapped, or `kind load` fails | manual export, single platform |

| Cluster shape | Setting |
|---|---|
| Single node | no config; `kind create cluster` is enough |
| Multi-node | `nodes[]` with one `control-plane` and one or more `worker` roles |
| Ingress / LoadBalancer | run `cloud-provider-kind` on the host; it provisions addresses for `Ingress`, `Gateway`, and `Service type=LoadBalancer` |
| Fixed host ports | `extraPortMappings` plus an ingress controller using `hostPort` |
| Modern packet path | `kubeProxyMode: nftables` after checking `nft >= 1.0.1` and kernel >= 5.13 (GA since 1.35; iptables remains the default) |
| Custom CNI | `disableDefaultCNI: true` and a `podSubnet` that matches the CNI |
| Registry mirrors | `certs.d` hosts files or `containerdConfigPatches`; see the registry reference |

| Certificate need | Issuer |
|---|---|
| Ephemeral in-cluster TLS (webhook, test ingress) | `SelfSigned` ClusterIssuer |
| Leaf certificates from one local root | bootstrap a CA `Certificate`, then a `CA` ClusterIssuer |
| Host browser or CLI must trust it | a local CA (mkcert, step-ca, openssl) or export the cluster CA into the host trust store |
| A real public domain | ACME with HTTP-01 or DNS-01; not on a laptop |

## Guardrails

- **Pin the node image and the cert-manager release.** A floating tag makes the rebuild non-reproducible.
- **One CNI.** `disableDefaultCNI: true` without a replacement leaves every node NotReady.
- **Check host port bindings before create.** `extraPortMappings` fails when 80 or 443 is already taken.
- **Change config and recreate.** Editing a running node hides the step a teammate would need.
- **Load per cluster and per node.** Named clusters need `--name`; a loaded image exists in no other cluster.
- **Unique tag plus `IfNotPresent`.** `:latest` defaults to `Always`, which turns a loaded image into `ImagePullBackOff`.
- **Wait for the cert-manager webhook before applying a `Certificate`.** CRDs exist before the webhook can answer.
- **A self-signed certificate is its own issuer.** Clients need that certificate as a root or an explicit `ca.crt`.
- **Verify from inside the node.** Host-side mirror speed says nothing about kubelet's pull path.
- **Mirrors are caches.** A miss proxies upstream, so it is only as fast as that path.

## Verification Checklist

```bash
PLATFORM=linux/amd64                 # linux/arm64 on ARM hosts
docker info --format '{{.Driver}} {{.Architecture}}'
docker buildx build --platform "$PLATFORM" --load -t app:dev .
kind create cluster --name dev --config kind-cluster-config.yaml
kubectl wait --for=condition=Ready node --all --timeout=180s
kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' | grep '^mode:'   # if set
docker exec dev-worker crictl images | grep app:dev
kubectl apply -f cert-manager.yaml          # pinned release manifest
kubectl -n cert-manager wait --for=condition=Available deploy --all --timeout=300s
cmctl check api --wait=2m
kubectl apply -f clusterissuer-selfsigned.yaml
kubectl get clusterissuer selfsigned -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'   # True
kubectl apply -f certificate-smoke.yaml
kubectl -n default wait --for=condition=Ready certificate/smoke --timeout=60s
kubectl -n default get secret smoke-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > ca.crt
kubectl -n default get secret smoke-tls -o jsonpath='{.data.tls\.crt}' | base64 -d > tls.crt
openssl verify -CAfile ca.crt tls.crt
```

Before calling the environment done:

- [ ] `kind get clusters` lists the cluster and `kubectl config current-context` names it.
- [ ] Every node is `Ready`; `kube-system` has no pending pod.
- [ ] The app pod runs the loaded tag and its events show no pull.
- [ ] The issuer and certificate report `Ready=True`.
- [ ] The certificate's SANs include every hostname you will dial.
- [ ] If using cloud-provider-kind, a `LoadBalancer` or `Ingress` receives an address.
- [ ] A second create from the same files succeeds.

## References

| File | Load when |
|---|---|
| [references/docker-build.md](references/docker-build.md) | Choosing a Dockerfile shape, BuildKit cache, platform and attestation settings, reproducible tags, or exporting an image for kind. |
| [references/kind-lifecycle.md](references/kind-lifecycle.md) | Writing or reviewing a kind config: node images, multi-node topology, ports, CNI, kube-proxy, feature gates, kubeconfig, delete and recreate. |
| [references/certificates.md](references/certificates.md) | Installing cert-manager, choosing an issuer, bootstrapping a local CA, wiring ingress TLS, or verifying a chain against a trust store. |
| [references/registry-and-network.md](references/registry-and-network.md) | Configuring dockerd or containerd mirrors, pulling through a proxy, working offline, or moving images into nodes when a pull is not viable. |
| [references/troubleshooting.md](references/troubleshooting.md) | A cluster that will not create, a node NotReady, `ImagePullBackOff`, `content digest not found`, a webhook refusal, or an untrusted certificate. |

Assets: [assets/Dockerfile](assets/Dockerfile), [assets/kind-cluster-config.yaml](assets/kind-cluster-config.yaml), [assets/clusterissuer-selfsigned.yaml](assets/clusterissuer-selfsigned.yaml), [assets/certificate-smoke.yaml](assets/certificate-smoke.yaml), [assets/local-ca-chain.yaml](assets/local-ca-chain.yaml).

## Sources

| Topic | Source |
|---|---|
| kind configuration | https://kind.sigs.k8s.io/docs/user/configuration/ |
| kind local registry | https://kind.sigs.k8s.io/docs/user/local-registry/ |
| kind ingress | https://kind.sigs.k8s.io/docs/user/ingress/ |
| cloud-provider-kind | https://github.com/kubernetes-sigs/cloud-provider-kind |
| kind image-store failure | https://github.com/kubernetes-sigs/kind/issues/3795 |
| Docker build best practices | https://docs.docker.com/build/building/best-practices/ |
| Reproducible builds | https://docs.docker.com/build/building/reproducible-builds/ |
| containerd registry configuration | https://containerd.io/docs/main/cri/registry/ |
| cert-manager installation | https://cert-manager.io/docs/installation/kubectl/ |
| cert-manager SelfSigned | https://cert-manager.io/docs/configuration/selfsigned/ |
| cert-manager CA | https://cert-manager.io/docs/configuration/ca/ |
| kube-proxy modes | https://kubernetes.io/docs/reference/networking/virtual-ips/ |
| Linux kernel requirements | https://kubernetes.io/docs/reference/node/kernel-version-requirements/ |
