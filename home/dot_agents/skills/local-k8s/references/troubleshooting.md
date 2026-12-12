# Troubleshooting the Local Loop

Load this reference when: kind will not create, a node is NotReady, a pod cannot pull its image, an issuer or certificate stays not ready, or TLS validation fails on the host.

## Triage order

Work outward from the layer that owns the failure. Each step is cheap and removes a whole class of cause.

1. **Host daemon** — `docker info`; containers can run.
2. **Cluster objects** — `kind get clusters`; `kubectl get nodes`.
3. **Kubernetes control plane** — `kube-system` pods; API reachable.
4. **Node runtime** — kubelet and containerd inside the node.
5. **Workload** — pod events, image reference, pull policy.
6. **TLS** — chain, SAN, trust store.

A failure at step 5 often originates at step 2. Read the first error, not the last one.

## Symptom table

| Symptom | Likely cause | Check | Fix |
|---|---|---|---|
| `kind create cluster` hangs at "Ensuring node image" | node image absent and registry slow | `docker image ls <node-image>` | pre-pull the exact reference; pin `nodes[].image` to it |
| `port is already allocated` | host 80/443 in use | `sudo ss -ltnp 'sport = :80 or sport = :443'` | free the port or change `extraPortMappings` |
| Nodes stay `NotReady` | no CNI, kubelet down, cgroup issue | `kubectl -n kube-system get pods`; `docker exec <node> systemctl status kubelet` | install the CNI; read `journalctl -u kubelet -n 100` |
| `ImagePullBackOff` / `ErrImagePull` | tag mismatch, wrong arch, `:latest`, no route | `kubectl describe pod`; `docker exec <node> crictl images` | correct the reference, use a unique tag, load the image |
| `content digest ...: not found` from `kind load` | Docker 29 containerd image store, multi-platform index | `docker info --format '{{.Driver}}'` | `docker image save --platform <node-platform>`, then `kind load image-archive` |
| Pod stuck `ContainerCreating`, event says "Pulling image" | image missing in that node or mirror miss | `docker exec <node> crictl images`; `docker exec <node> crictl ps -a` | load into that node, or fix containerd registry config |
| `exec format error` | image architecture differs from node | `docker image inspect -f '{{.Architecture}}'` | rebuild with `--platform` matching the node |
| `connection refused` applying a `Certificate` | cert-manager webhook not ready | `cmctl check api --wait=2m` | wait; reapply after it passes |
| `ClusterIssuer` `Ready=False` | bad Secret, missing CRD, ACME misconfig | `kubectl describe clusterissuer` | fix the referenced Secret or solver |
| Certificate never gets a Secret | issuer not ready or request pending | `kubectl get certificaterequest,order,challenge -A` | follow the pending object's events |
| `x509: certificate signed by unknown authority` | client lacks the root | `openssl verify -CAfile` | pass the CA or install it in the trust store |
| Browser warns, curl passes | browser uses its own trust store | compare stores | import the root into the browser |
| `localhost:5000` unreachable from a pod | registry bound to host loopback | `docker run --rm --network kind busybox:1.36 wget -qO- http://kind-registry:5000/v2/` | use the container name on the kind network or the host gateway |
| `Service type=LoadBalancer` has `EXTERNAL-IP` pending | cloud-provider-kind not running | `pgrep -a cloud-provider-kind`; `kubectl get svc` | start it; remove the `exclude-from-external-load-balancers` label if workloads run on the control-plane |
| Ingress has no address | no handler: cloud-provider-kind not running or no matching controller | `kubectl get ingress`; `pgrep -a cloud-provider-kind` | start cloud-provider-kind or set `ingressClassName` to the installed controller |
| `kubectl` discovery or version errors | client/server skew | `kubectl version` | match the client to the node's minor version |
| API connection refused after a working session | cluster deleted or context switched | `kind get clusters`; `kubectl config current-context` | recreate; select `kind-<name>` |

## Node-level inspection

```bash
docker exec dev-worker systemctl status kubelet --no-pager
docker exec dev-worker journalctl -u kubelet -n 100 --no-pager
docker exec dev-worker systemctl status containerd --no-pager
docker exec dev-worker journalctl -u containerd -n 100 --no-pager
docker exec dev-worker crictl ps -a
docker exec dev-worker crictl images
docker exec dev-worker crictl logs <container-id>
```

`crictl` talks to the node's containerd directly and bypasses the API server. It is the fastest way to tell "the cluster lost the pod" from "the node never had the image".

## Cluster-level evidence

```bash
kubectl get events -A --sort-by=.lastTimestamp | tail -40
kubectl describe pod <pod> -n <ns>
kubectl get pod <pod> -n <ns> -o jsonpath='{.status.containerStatuses[*].state}'
kubectl -n kube-system logs deploy/kube-proxy --tail=100
kubectl get nodes -o wide
kind export logs --name dev /tmp/kind-dev-logs
```

Events are sorted by time and expire. Capture them before recreating the cluster. `kind export logs` collects node journals, kubelet config, and container logs in one directory, which is what a bug report needs.

## Pull failures

Distinguish the layers before changing anything:

```bash
docker pull nginx:1.27-alpine                         # host network and mirror
docker exec dev-worker crictl pull docker.io/library/nginx:1.27-alpine   # node network and mirror
docker exec dev-worker crictl images | grep app:dev   # local image presence
kubectl run probe --image=app:dev --restart=Never -- sleep 3600
kubectl describe pod probe | sed -n '/Events/,$p'
```

- Host succeeds, node fails: containerd registry config, DNS, or proxy.
- Both fail: the registry path, not the local image store.
- `crictl images` lists `app:dev` but the pod still pulls: `imagePullPolicy: Always` forces a pull even when the image is present; use `IfNotPresent`.
- A mirror returns a redirect instead of a blob: a broken mirror entry; remove it and retry.

## Certificate failures

```bash
kubectl get clusterissuer -o wide
kubectl describe certificate <name> -n <ns>
kubectl get secret <name> -n <ns> -o jsonpath='{.data.tls\.crt}' | base64 -d > tls.crt
openssl x509 -in tls.crt -noout -issuer -subject -ext subjectAltName -dates
openssl verify -CAfile ca.crt tls.crt
openssl s_client -connect 127.0.0.1:443 -servername app.localhost \
  -verify_hostname app.localhost -CAfile ca.crt </dev/null
```

A certificate can be `Ready=True` and still be rejected by a client: readiness says issuance succeeded, not that the client trusts the chain or that the SAN matches what it dialed.

## Host and platform issues

- **WSL2 memory.** Nodes run real kubelets; a six-node cluster can exhaust a small default VM. Check `free -h` and the Windows `.wslconfig`.
- **WSL2 clock.** After sleep/resume, certificate `notBefore` can be in the future. Resync the clock (`sudo hwclock -s` where available) or restart WSL.
- **Port forwarding.** WSL localhost forwarding differs between mirrored and NAT modes; verify from the host that actually runs the browser.
- **cgroup v2.** A recent Docker and kernel are assumed; old cgroup v1 environments produce kubelet errors that look like cluster bugs.
- **Docker Desktop.** Its VM owns the Docker network and ports; check Desktop's resource limits before blaming kind.

## When to rebuild instead of repair

Recreate the cluster when a node container was edited by hand, the Docker network is wedged, or two experiments disagree about the config. The rebuild is the reproducible path and is faster than reconstructing the drift.

```bash
kind delete cluster --name dev
kind create cluster --name dev --config kind-cluster-config.yaml
```

Keep the evidence first: `kind export logs` and the failing pod's `describe` output.
