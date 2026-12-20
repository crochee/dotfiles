# Operations: Ship, Upgrade, Day-2, Quotas, and Cost

**Load this reference when:** taking an operator from a test cluster to production and Day-2 operations — image and packaging, CRD apply/upgrade/rollback, HA/PDB/priority/probes/graceful shutdown, node drains, Kubernetes skew, support bundles, runbooks, quotas, capacity, cost allocation, cleanup, and release evidence.



Day-2 is what the operator does when nothing is being deployed: a node is drained, the API server is briefly unavailable, the cluster upgrades a minor version, a tenant exhausts a quota, the leader pod is evicted, or a cost report asks who owns a namespace. The operator must survive all of those without losing convergence or flooding the control plane.

## Pre-production operational readiness

Ship the operator only when a human on call can answer each of these from the repository and the cluster:

| Gate | Evidence |
|---|---|
| Install / upgrade / rollback | A tested sequence with the exact commands, expected output, and rollback limits (CRD rollback is forward-only; see Upgrade below) |
| Health model | Liveness, readiness, and a leader-lease drill (`kubectl delete pod <leader>` and a node drain) |
| Observability | Dashboard + alert rules + runbook link; the triage steps in [observability.md](observability.md) |
| Backup and recovery | A restore into a **clean** cluster that validates data and the user path, with measured RTO/RPO ([fleet-dr.md](fleet-dr.md)) |
| Capacity and quota | Requests/limits, namespace headroom, `ResourceQuota` failure behaviour, child-count cap |
| Support artifact | `--version` output and a redacting support-bundle command |
| Security maintenance | Image digest pinning, dependency/K8s CVE watch, supported version matrix, patch cadence |
| Ownership | Team, on-call rotation, escalation, and which CRs/namespaces are in scope |

## Running the controller

| Concern | Practice |
|---|---|
| Availability | `replicas: 2+` across zones (`topologySpreadConstraints` or anti-affinity), leader election with a unique stable lease name; standby replicas still serve webhooks and `/readyz` |
| Disruption | `PodDisruptionBudget` with `maxUnavailable: 1` (or `minAvailable: replicas-1`) so a drain can proceed one pod at a time. Do **not** set `maxUnavailable: 0` / `minAvailable: replicas` — it blocks `kubectl drain` forever. PDB applies to API-initiated eviction, not node failure, and overlapping selectors are unsupported |
| Stuck-pod eviction | Set `unhealthyPodEvictionPolicy: AlwaysAllow` on the operator PDB so a crash-looping pod does not block node drains; the default `IfHealthyBudget` protects unhealthy pods at the cost of stuck drains |
| Scheduling | Keep the operator off spot/preemptible capacity unless failover is fast and tested; pin to a node pool with headroom. Do not reuse `system-node-critical`/`system-cluster-critical` (values 2,000,000,000 and 2,000,001,000, reserved for system components; user priority values top out at 1,000,000,000); use a dedicated PriorityClass at or below 1e9 so the operator is not evicted before ordinary workloads. Preemption defaults to `PreemptLowerPriority`; set `preemptionPolicy: Never` if it must never preempt them |
| Resources | Requests and memory limits on the manager pod (Guaranteed QoS, requests = limits, is the safest under node pressure); size from measured cache + reconcile memory, not a template |
| Probes | Liveness checks the process only (`/healthz`); readiness must explicitly wait for cache sync (`AddReadyzCheck`; the scaffold's `healthz.Ping` does not) — never make a probe call the API server during a control-plane outage |
| Graceful shutdown | Set a reconcile context budget shorter than `GracefulShutdownTimeout` (controller-runtime manager default 30s; 0 disables, negative waits forever) and `terminationGracePeriodSeconds` longer than both. The manager skips graceful shutdown when the leader lease is lost — deliberate, to avoid split-brain writes. Use `LeaderElectionReleaseOnCancel: true` only if the process exits promptly after stop, so a rolling update hands over the lease without waiting the full lease duration |
| Webhooks | Webhook replicas must stay ready on standby; keep `failurePolicy` and `timeoutSeconds` chosen and written down; see [security.md](security.md) and [architecture.md](architecture.md) |
| Namespace isolation | Install the operator in its own namespace with its own quota headroom; do not put the controller under a tenant's tight `ResourceQuota` that can starve its own pods, lease, or events |

### Maintenance and node drain

- **The operator is a workload too.** A drain evicts its pods through the PDB; the new leader must acquire the lease before the old leader's in-flight reconcile can write. `LeaderElectionReleaseOnCancel` reduces the dead window; idempotent writes make the overlap harmless.
- **Managed workloads' PDBs are the operator's job.** If a CR manages a multi-replica workload, create a PDB only when replicas > 1 and the disruption is meaningful; never create a PDB for a singleton or a Job. A PDB with zero allowed disruptions is a node-drain outage.
- **Custom-resource PDBs** with a `scale` subresource and a selector exactly matching the Pods' owning CR get `scale.spec.replicas` from the disruption controller, so percentages and `maxUnavailable` work like built-ins. Without a `scale` subresource (or with a subset/superset selector), the PDB follows arbitrary-workload rules: only an **integer** `minAvailable`, no percentage and no `maxUnavailable`; see [crd.md](crd.md).
- **Test a drain and a node failure** (kind or real cluster). A PDB test only proves voluntary eviction; node failure bypasses PDBs and relies on rescheduling and restart.
- **Kubernetes 1.38 adds an alpha `EvictionRequest` API** (gate `EvictionRequestAPI`) for pod-specific pre-eviction responders: Pods carry `.spec.evictionResponders`, the highest-priority responder runs first, and with no responder or no progress eviction falls back to API-initiated eviction subject to PDBs. Treat it as optional future-facing behavior; do not build a requirement on an alpha gate.
- **Kubernetes 1.38 adds alpha leader-election recovery** for built-in controller managers (`LeaderElectionRecovery`): losing the lease no longer exits the process; a transport write gate blocks non-safe requests until leadership returns. This is upstream controller-manager behaviour, not an automatic controller-runtime feature — keep your manager's exit-and-restart semantics unless you implement and test an equivalent gate.

## Upgrades and version skew

Upgrades happen at three layers: the Kubernetes cluster, the operator/CRDs, and the managed workloads. Plan each separately.

### Kubernetes skew (current policy)

- Kubernetes supports the most recent three minor releases; 1.38/1.37/1.36 at the time of writing. Patch support is about one year per minor.
- `kube-apiserver` instances in HA must be within one minor of each other; skew between API servers narrows the allowed kubelet/kube-proxy versions. `kubelet` must not be newer than any `kube-apiserver` and may be up to **three minors older**. `kube-proxy` must not be newer than `kube-apiserver` and may be up to three minors older; against the `kubelet` it runs beside, it may be up to **three minors older or newer**. `kube-controller-manager`/`kube-scheduler`/`cloud-controller-manager` must not be newer than any API server they talk to and may be at most one minor older. `kubectl` may be within one minor older or newer than the API server.
- Upgrade order: `kube-apiserver` → control-plane controllers/scheduler/cloud-controller-manager → `kubelet` (drain before a minor kubelet upgrade; never run kubelet newer than an API server) → `kube-proxy`.
- **Admission webhooks are part of the upgrade contract.** Update `MutatingWebhookConfiguration`/`ValidatingWebhookConfiguration` to include new REST versions added in the target release, or use `matchPolicy: Equivalent`. A webhook that cannot decode a new version blocks the upgrade and every write to its resources.
- **Operator libraries track cluster skew.** Pin `controller-runtime`/client-go/k8s.io libraries; as of Dec 2026 controller-runtime v0.25.3 ships Kubernetes 1.37 libraries and no 1.38-aligned release has shipped yet (check `[CRTREL]` before assuming new client-go APIs). In Rust, kube-rs 5.3.x pairs with k8s-openapi 0.29 (Kubernetes 1.37). Test the oldest supported cluster, not only the newest.

### Operator and CRD upgrades

1. **Before:** backup objects and external state; check `status.storedVersions`; scan for deprecated/removed APIs; verify webhook readiness and certificates; confirm the new image's RBAC is a superset only where intended; run the previous-version upgrade test from [testing.md](testing.md). For a Kubernetes 1.38 upgrade, remove feature gates deleted in 1.38 (`CustomResourceFieldSelectors`, `CRDValidationRatcheting`, `DynamicResourceAllocation`, `NodeSwap`, `PodSchedulingReadiness`, `MatchLabelKeysInPodAffinity`, `RelaxedEnvironmentVariableValidation`, `SeparateTaintEvictionController`, `ExecProbeTimeout`, `SystemdWatchdog`, `KubeletTracing`, `SupplementalGroupsPolicy`) and canonicalize IP/CIDR values your controller writes: `StrictIPCIDRValidation` is stable in 1.38 and rejects leading-zero IPv4, IPv4-mapped IPv6, and non-canonical CIDR network addresses (existing objects remain until updated; Endpoints/EndpointSlices are stricter).
2. **CRD first, then controller, then workloads** (or keep the old served version during rollout), never remove a stored version until migration is complete. `StorageVersionMigration` is GA and enabled by default since Kubernetes 1.37.
3. **Rolling update:** with leader election, the old leader and new leader overlap only across a lease handoff. `LeaderElectionReleaseOnCancel` plus PDB make it clean. Two versions must tolerate each other's CR schema (additive change, conversion, or a served old version).
4. **After:** check `storedVersions`, lease holder, reconcile success/time metrics, condition `observedGeneration` advancing, and no unexpected write rate (status storm or re-apply loop).
5. **Rollback the image if CRDs did not change.** Schema rollback is generally forward-only; write that limit into the runbook instead of implying a rollback path that does not exist.

### Support bundles

Ship a reproducible support artifact instead of asking users for ad-hoc `kubectl` output:

- **Contents:** operator `--version`/image digest, Deployment/ConfigMap/RBAC/CRD manifests (or a `kubectl get -o yaml` export), the CRs in scope, owned resources' metadata/status, recent Events, pod logs including previous container logs, leader `Lease`, relevant quotas/limit ranges, and a metrics snapshot.
- **Redaction is mandatory:** never collect Secret `data`/`stringData`, tokens, kubeconfigs, cloud credentials, or full pod specs that embed credentials. Replace values with `<redacted>`, list which fields were dropped, and keep the redaction rules in code with a test.
- **Least privilege and consent:** collecting should need only cluster read access for the listed resources; no automatic upload, no arbitrary script execution, no credentials in the filename or archive metadata.
- **Usable by a downstream engineer:** deterministic layout, a top-level `README`/manifest of included files, timestamps in UTC, and the exact command to reproduce the bundle creation.

## Quotas, capacity, and admission

### ResourceQuota and LimitRange

- **`ResourceQuota` is namespace-scoped and admission-time.** It can cap aggregate CPU/memory/storage requests and limits, and object counts with `count/<resource>` (core) or `count/<resource>.<group>` — including CRDs (aggregated APIs are not covered by the core quota controller and must enforce their own).
- **Scopes:** `Terminating` (`activeDeadlineSeconds >= 0`) vs `NotTerminating` (`nil`), `BestEffort` vs `NotBestEffort`, `PriorityClass`, and `CrossNamespacePodAffinity`. Use a `PriorityClass` scope to reserve quota for the operator or critical workloads instead of letting any pod consume the namespace budget.
- **Count quotas on your CRD** protect etcd and the controller from object explosion: `count/things.example.com: "50"`. Combine with schema `maxItems` for list-shaped specs — do not use quota as input validation.
- **A rejected create is not an invalid spec.** Inspect quota failures in reconcile (`Forbidden`/quota-exceeded), set a condition (stable reason such as `QuotaExceeded`) with the quota/resource in the message, emit one Warning event, and retry with bounded backoff (or a long `RequeueAfter`), because a human can raise the quota out of band. Do not turn quota exhaustion into a hot loop or a permanent failure. Some children may exist before the first quota rejection; the loop must be idempotent and continue with the rest when quota appears.
- **Leave controller headroom.** The operator namespace needs room for manager pods, leader lease, events, and any per-CR children it creates. A tenant quota that blocks the controller's own Deployment or status writes is a platform bug.
- **`LimitRange` supplies defaults/min/max for containers and PVCs** in a namespace. It does not check that defaults are mutually consistent — set valid `defaultRequest`/`default`, or Pods are rejected at admission. Do not assume it adds requests to objects created before the LimitRange existed.
- **Watch quota changes** only if your design needs immediate recovery; usually error backoff plus the quota-rejection condition is enough and avoids a new watch/cache.

### Capacity and autoscaling

- **Size from demand, not guesses.** Use VPA recommendations/Goldilocks and queue latency for the operator; use HPA or KEDA (including scale-to-zero for idle consumers) for managed workloads where the API supports it.
- **Node autoscaling** (Cluster Autoscaler/Karpenter) reacts to pending pods' requests. Accurate requests are therefore both a cost and a capacity decision. Spot/preemptible nodes are fine for interruption-tolerant replicas; keep the operator leader and stateful quorums on stable capacity with PDBs.
- **Do not create zero-disruption PDBs** or `minAvailable: 100%`; they convert a rolling node upgrade into an incident.
- **Guard the child fan-out.** A CR with an unbounded item list creates an unbounded number of children; cap it in the CRD and in the controller, and test with a maximum-size CR.

### Resource requests and QoS

- Requests drive scheduling and cost allocation; limits cap runtime. For the operator, Guaranteed (requests = limits) avoids memory-pressure eviction surprises; leave burst room for caches/reconcile spikes based on measured heap.
- Remember the cache is the largest memory line: scope high-cardinality kinds ([performance.md](performance.md)) before raising the limit.

## Cost allocation and cleanup

### Make cost attributable

- **Label every managed resource from the CR:** `app.kubernetes.io/managed-by`, `app.kubernetes.io/part-of`, `app.kubernetes.io/instance`, plus organization labels (`team`, `environment`, `cost-center`) copied from the CR with validation/allowlist. Propagate on create and keep them stable; do not let user labels silently overwrite controller labels.
- **Use namespace boundaries where teams need chargeback**, and include the operator namespace and shared system costs in the allocation model. Document whether you do **showback** (visibility) or **chargeback** (billing), and which shared/idle costs are distributed and how.
- **OpenCost's vendor-neutral model** is a useful accounting baseline: total cluster cost = workload costs + idle costs + cluster overhead; workload cost is `max(request, usage)` per container (plus storage/network/LB), and idle cost is asset cost not allocated to workloads. Requests are therefore a billing input — over-requesting shows up as cost even when usage is low.
- **Label cardinality is a cost too.** Do not put user IDs or arbitrary values in metric labels; use bounded labels for cost dimensions and push detailed attribution to labels/annotations with a retention policy.

### Operator-specific cost drivers

| Driver | Control |
|---|---|
| Cached objects in memory | Manager-level cache scope, `Transform`, metadata-only watches, `DisableFor`; memory you do not hold is node cost you do not pay |
| Orphaned children | Finalizers for external resources, owner refs for in-cluster resources, deterministic names, deletion of children no longer desired, tested uninstall |
| Idle CRs and completed Jobs | TTL on finished Jobs (`ttlSecondsAfterFinished`), idle/scaledown policy for unused CRs, KEDA scale-to-zero where valid |
| Over-requested replicas | Right-size requests from VPA/Goldilocks; do not pin replicas far above measured need |
| API/control-plane load | Indexed lists, watch scope, no cache-miss-to-API fallback, batching/dedup; API calls are a platform cost and an SLO risk |
| Logs, metrics, events | Structured logs with levels; no per-child/per-pass logging; bounded metric labels; events on transitions only |
| Network | Cross-zone traffic from caches/backups/replication; keep scrape and backup paths local where possible |
| Backups and DR | Retention/immutability policy, snapshot vs file backup cost, cross-region replication, warm-standby capacity; match spend to the required RPO/RTO ([fleet-dr.md](fleet-dr.md)) |
| External resources | Cloud resources created per CR must be deleted on cleanup; an operator that leaks a load balancer per deleted CR has a permanent bill |

**Optimize in this order:** remove orphans/idle resources, right-size requests, scope caches, then tune concurrency and storage tiers. Do not trade correctness for cost — never drop the operator's own replicas, PDBs, or backup retention below the recovery contract you published.

## Checklist

- [ ] Two or more replicas across zones, unique leader lease, PDB that allows one disruption, dedicated PriorityClass, requests/limits, and probes that never call the API server.
- [ ] Graceful shutdown timeout shorter than `terminationGracePeriodSeconds`; reconcile has a context budget; `LeaderElectionReleaseOnCancel` used only with prompt exit.
- [ ] A node drain and a leader kill are tested and the new leader converges within the budget.
- [ ] Kubernetes skew matrix and upgrade order are documented; webhooks use `matchPolicy: Equivalent` or list the new versions; `storedVersions` is checked after upgrade.
- [ ] Support bundle collects version, manifests, CRs, events, logs and metrics, and redacts secrets with a test.
- [ ] Quota exhaustion produces a stable condition/event and bounded retry; the controller namespace has headroom; child fan-out is capped in the CRD.
- [ ] Cost labels propagate and are validated; orphan and idle cleanup is automated; backup/DR spend matches the stated RPO/RTO.


## Shipping and release packaging


### Image

```dockerfile
ARG GO_VERSION=1.27
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-bookworm@sha256:<builder-digest> AS builder
ARG TARGETOS TARGETARCH VERSION
WORKDIR /src
COPY go.* ./
RUN go mod download
COPY . .
RUN --mount=type=cache,target=/root/.cache/go-build \
	CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath \
	-ldflags="-s -w -X main.version=${VERSION}" \
	-o /out/manager ./cmd/main

FROM gcr.io/distroless/static-debian13:nonroot@sha256:<runtime-digest>
COPY --from=builder /out/manager /manager
USER 65532:65532
ENTRYPOINT ["/manager"]
```

- **`CGO_ENABLED=0`** so the binary runs on distroless/scratch; `-trimpath` for reproducible paths.
- **Pin both base images by digest** in the Dockerfile (as well as pinning the controller image by digest in manifests). A mutable base tag can change the binary without a source change.
- **Version at link time**, passed as `--build-arg VERSION=$(git describe --tags --always --dirty)` and printed by `--version`: a support ticket without a build is unsolvable, and git metadata may be absent from a source tarball build.
- **Pin the controller image by digest in the manifests** (`image: repo/thing@sha256:…`), not by a mutable tag; a controller with cluster-wide write access is the worst place for a silent upgrade.
- **Non-root, read-only root filesystem, `RuntimeDefault` seccomp, all capabilities dropped** — see [security.md](security.md#supply-chain-source-build-artifacts-admission).
- **Multi-arch** via `docker buildx build --platform linux/amd64,linux/arm64`; use `FROM --platform=$BUILDPLATFORM` with `GOOS`/`GOARCH` so both architectures compile natively instead of running the compiler under QEMU. A single-arch controller image surprises every ARM cluster.

### Packaging

| Channel | Best for | Gotchas |
|---|---|---|
| **Kustomize** (`config/`) | internal installs, GitOps | users must edit overlays; no values schema |
| **Helm** | distribution with configuration | `crds/` is **not templated and not upgraded** by `helm upgrade` — CRDs must be applied separately |
| **OLM bundle** | marketplaces, multi-tenant platforms, upgrade graphs | CSV permissions are reviewed by users; the bundle is the trust boundary |

- **Kustomize is the default** because it is what `kubebuilder` scaffolds and what `make deploy` uses; keep `config/default` installable with one command.
- **If you ship Helm**, put CRDs in `crds/` for initial install and apply CRD manifests separately before every `helm install`/`helm upgrade` (or use a separate CRD chart applied first). Do not rely on a `pre-install` hook: it does not run on `helm upgrade`, and Helm does not upgrade or delete CRDs. Note that `--dry-run` does not process CRDs either.
- **Deployment vs StatefulSet**: the manager is stateless — one `Deployment` with leader election, never a `StatefulSet` unless you have a real ordering requirement.

Day-2 resilience and release mechanics are above; restore ordering and recovery evidence are in [fleet-dr.md](fleet-dr.md).

### Applying a CRD

- **`kubectl apply --server-side` for CRDs.** The client-side `last-applied-configuration` annotation has a size cap (~256 KiB), and a large OpenAPI schema exceeds it; SSA has no such annotation.
- **Order matters:** CRDs → RBAC → deployment. A controller that starts before its CRD exists fails its informer and retries; not fatal, but noisy and slow.
- **Keep the rendered CRD under version control and diff it in CI.** A schema change that is not in Git is drift; `controller-gen` output must match the committed file.
- **Never hand-edit a CRD in a cluster.** The next apply reverts it, and the window in between is an unpredictable API.

### Upgrade

The controller is stateless; the **CRD is the state**. Upgrades are therefore shaped by the storage schema, not the binary.

1. **Additive only within a served version.** New optional fields, new enum values, new printer columns. Removing a field or changing its type needs a new version.
2. **New version:** add it as served and set `storage: true` on it (keep the old version served with conversion), ship conversion, test the round trip.
3. **Migrate storage:** use `StorageVersionMigration` (GA and enabled by default since Kubernetes 1.37) or a one-shot rewrite job on older clusters; then confirm `status.storedVersions` lists only the intended version.
4. **Then drop the old version** — in a later release, after stored objects are clean. Dropping first strands every object still persisted at the old version.

**Never combine "code stops using field X" and "schema removes field X" in one release.** Two releases: stop writing, then remove. That window is what makes rollback possible.

### Rollback

| Artifact | Rollback | Notes |
|---|---|---|
| Controller image | re-pin the previous digest | safe only if the current CRD schema and `storedVersions` remain compatible with the old binary; after a CRD/storage/status-schema change, forward-compatible schema or a restore is required |
| Config/flags | revert the overlay | safe |
| CRD schema | **generally not possible** | objects may already carry new fields; removing them is data loss |
| Storage version | **not reversible** without a migration | plan the downgrade before migrating |

Write the rollback procedure down and exercise the image rollback in kind; a documented "CRD rollback is forward-only" is acceptable, an untested assumption is not. Before any schema or storage migration, verify a backup restore into a clean target ([fleet-dr.md](fleet-dr.md)).

### OLM

For distribution through OperatorHub or a platform's catalog:

- **OLM v1 (current):** publish a bundle image and a File-Based Catalog served by `catalogd`; users install/upgrade through an `operator-controller` `ClusterExtension` (package + channel/version range). Test resolution and upgrade through `ClusterExtension`. The CSV/channel/`opm index add` steps below describe the OLM v0 OperatorHub path and remain only for platforms still on OLM v0.
- **Bundle**: `bundle/manifests/*.clusterserviceversion.yaml` plus the CRDs; validate with `operator-sdk bundle validate ./bundle`.
- **Channels**: `alpha`/`beta`/`stable` with explicit upgrade edges; `replaces`/`skipRange` decide what users can jump from, and a missing edge strands installs.
- **`InstallModes`**: declare `AllNamespaces`/`SingleNamespace`/`OwnNamespace` honestly; a CSV that claims a mode the controller does not implement fails at install.
- **CSV permissions are generated from markers**, not typed by hand; they are the RBAC a reviewer sees before install.
- **Upgrade testing** goes through the catalog (`opm index add`), not `kubectl apply` — the failure mode you want to catch is a bad upgrade edge.

### Release evidence

Keep these with the release (and in the audit evidence bundle, [compliance.md](compliance.md)), not in someone's shell history:

- The rendered manifests and the CRD schema hash.
- The image digest, Sigstore signature verification output (pinned identity and issuer), SLSA provenance/VSA and verified build level, SBOM, vulnerability scan + VEX.
- The admission verification result: the signed digest is allowed; unsigned, wrong-signer and below-level images are denied.
- The kind E2E artifact and the `operator-chaos` report.
- The upgrade run's `storedVersions` output and the conditions of a CR created by the previous version.
- The audit-policy version/config and the last audit-policy verification; latest restore-drill result; open policy exceptions with expiry.
- The compatibility statement: which Kubernetes minors and which CRD versions this release serves.


## Sources

| Tag | Source |
|---|---|
| `[SKEW]` | Kubernetes version skew and upgrade order — https://kubernetes.io/releases/version-skew-policy/ |
| `[QUOTA]` | Resource quotas, scopes and `count/` — https://kubernetes.io/docs/concepts/policy/resource-quotas/ |
| `[LIMIT]` | LimitRange — https://kubernetes.io/docs/concepts/policy/limit-range/ |
| `[PDB]` | PodDisruptionBudget and unhealthy pod eviction policy — https://kubernetes.io/docs/tasks/run-application/configure-pdb/ |
| `[PRIO]` | Pod priority and preemption — https://kubernetes.io/docs/concepts/scheduling-eviction/pod-priority-preemption/ |
| `[OPENCOST]` | OpenCost specification (allocation, idle, shared costs) — https://opencost.io/docs/specification/ |
| `[CRTREL]` | controller-runtime manager options and releases — https://github.com/kubernetes-sigs/controller-runtime/releases |
| `[K8S138]` | Kubernetes v1.38 release notes (streaming list stable, EvictionRequest alpha, leader election recovery) — https://kubernetes.io/blog/2026/12/16/kubernetes-v1-38-release/ |
| `[K8SAPI]` | CRD versioning and storage migration — https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/ |
| `[OLM]` | OLM bundle, channels, upgrade graph — https://olm.operatorframework.io/docs/ |
| `[KUBEBUILDER]` | Deploy and distribute with kustomize — https://book.kubebuilder.io/quick-start |
| `[HELM]` | Helm CRD caveats — https://helm.sh/docs/chart_best_practices/custom_resource_definitions/ |
