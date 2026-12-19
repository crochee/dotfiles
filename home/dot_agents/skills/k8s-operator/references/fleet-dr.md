# Multi-Cluster Fleet and Disaster Recovery

**Load this reference when:** the operator must work across a fleet or survive disaster — choosing single-cluster vs hub-spoke vs fleet controllers, failure domains, placement, cluster lifecycle, per-cluster identity and RBAC, split-brain avoidance, backup/restore for CRs and managed resources, RPO/RTO, restore ordering, restore drills, or hub/cluster outage testing.



Every `controller-runtime` manager is bound to one API server and one etcd. A "multi-cluster operator" is not one API object watched in many places; it is an explicit distributed system with a topology, an ownership model, and a failure domain decision. Decide those before writing controller code.

## Choose the topology first

| Topology | How work runs | Failure domain | Best for |
|---|---|---|---|
| **Per-cluster operator** (default) | Same image deployed to every cluster; each manager reconciles only its local API server; fleet config via GitOps (pull-based Argo CD/Flux) | Each cluster independent; a dead cluster does not stop the rest | Most workloads and operators. Start here unless there is a concrete fleet-level need |
| **Hub-spoke control plane** (OCM, Karmada) | Hub stores placement/policy/desired work. OCM uses pull agents (klusterlets); Karmada defaults to push from its control plane using member-cluster credentials, with optional `karmada-agent` pull mode. Local agents keep state converging while a hub is unreachable | Hub is control-plane SPOF; pull spokes continue from last-known prescriptions during a hub outage; push execution loses convergence during hub outage | Many clusters, placement, policy, addon distribution, fleet visibility |
| **Fleet controller with `multicluster-runtime`** (Go) | One controller process (possibly HA) uses a provider to watch/reconcile N clusters; request carries `ClusterName`; cluster-local clients come from the provider | Controller process/hub credentials are shared fate; per-cluster reconciliation is still independent | A team already writing controller-runtime controllers that must run the same or coordinated reconcilers across a dynamic fleet |
| **Distributed shared-state API** (advanced, emerging) | Each cluster runs an API server backed by a shared stateful store across failure domains (aggregated API); controllers only talk to their local API server; leases/roles coordinate peers | Removes hub SPOF but requires east-west networking and a partition-aware consistent store; new, not the default | Multi-cluster stateful systems where hub SPOF is unacceptable and strong coordination is required |

**Run per-cluster operators by default.** A global controller that directly calls every cluster's API server concentrates credentials, latency, and availability into one process and turns every spoke outage into hub-side work. Use a hub only for what truly needs a global view (placement, fleet policy, aggregated status, cross-cluster failover), and keep execution local where possible.

## Per-cluster operator (baseline)

- **One CR per cluster, no cross-cluster evaluation.** The controller only reads its own cluster and writes its own children. Fleet config is replicated by GitOps or a hub, not by mutable cross-cluster API calls.
- **Cluster identity is explicit.** If an external system points several clusters at the same resource (DNS target, global load balancer, shared database), include the cluster name/ID in object names, labels, annotations, status, logs, and metrics. Two clusters will otherwise create two resources that claim the same global name.
- **Independent upgrades are a feature.** Pin the operator version per cluster (or via rollout waves); the previous CRD version must remain supported while the fleet is mixed. Never require every cluster to upgrade atomically.
- **Cross-cluster references are not owner references.** Kubernetes owner references and garbage collection do not cross API servers. A CR in cluster A naming an object in cluster B needs an explicit reference + finalizer + idempotent remote cleanup; the remote cluster being unreachable must be observable as a condition, not block deletion forever without a runbook (see [reconcile.md](reconcile.md)).

## Hub-spoke patterns

### Pull versus push execution

The major fleet frameworks differ on execution model — verify which one you are adopting:

- **OCM (pull):** a hub holds `ManagedCluster`, `Placement`, and `ManifestWork`; each spoke runs a **klusterlet** that pulls prescriptions from the hub, applies them locally, and reports health. A cluster has a dedicated hub namespace; registration is a **double opt-in** handshake (CSR + hub acceptance) with per-cluster credentials; a `cluster-proxy` addon can provide reverse access without inbound access to spokes. Klusterlets keep managing their local cluster while the hub is down or partitioned.
- **Karmada (push default, optional pull):** the Karmada control plane has its own API server, controller manager, and scheduler; `PropagationPolicy`/`ResourceBinding` become per-cluster `Work` objects. By default an execution controller in the Karmada control plane pushes them to member clusters using member credentials; an optional `karmada-agent` in member clusters provides pull mode. Policies select where a resource is placed.
- **Design consequence:** in either model the hub stores intent and status, not every child object. In pull mode, spokes continue converging to last-known work while the hub is down and new changes wait; in push mode, hub outage stops execution progress. Avoid designs where a missing hub heartbeat triggers destructive cleanup in spokes — a partition is not proof that the desired state was deleted.

### Hub failure and partition rules

- **Spoke autonomy:** the local agent/controller must keep reconciling from cached/last-applied work when the hub is unreachable. Define whether the spoke is fail-open (continue) or fail-safe (stop new changes) during partition; for most infrastructure operators, continue is correct.
- **Hub is a SPOF unless made HA:** etcd quorum, multiple API servers, leader election, and backups of the hub's own objects . Hub loss should not take down the data plane.
- **Stale work:** version/sequence work objects and reject out-of-order updates; include a generation and status `observedGeneration` so the hub can tell whether the spoke applied the latest desired state.
- **Status aggregation:** keep it small — a condition, a phase, a count, and an error summary, not full child objects copied upward (that is a status data bag and a write storm; see [review.md](review.md)). Watches of spoke status back to the hub need backpressure and bounded queues.
- **Placement is policy, not a hidden default:** new clusters should not silently inherit workloads unless policy says so; cluster labels/claims drive selection; record the placement decision for debugging.
- **Decommission and cluster loss:** a cluster deletion must run finalizers/cleanup on that cluster if it is reachable, remove its credentials and hub namespace, and either declare its resources orphaned or schedule them elsewhere. A permanently lost cluster must have an explicit takeover path — never let a finalizer wait forever on an unreachable spoke ([reconcile.md](reconcile.md)).
- **Registration security:** least-privilege per-cluster identity, rotation, revocation, and no cluster-admin kubeconfig copied into a CR or ConfigMap. Hub compromise should not automatically give every spoke's cluster-admin.

## Fleet controllers with `multicluster-runtime`

`kubernetes-sigs/multicluster-runtime` is a Go library that extends `controller-runtime` for a dynamic fleet without forking it:

- A **provider** discovers/registers clusters (examples: Cluster API, kind, Gardener, kcp; third-party providers live in their repositories) and starts/stops reconciliation for the clusters it finds.
- Controllers use `mcbuilder`/`mcmanager`; `mcreconcile.Request` adds `ClusterName` to the normal namespace/name; the reconciler gets the cluster's client from `mgr.GetCluster(ctx, req.ClusterName)`.
- It supports **uniform reconcilers** (same logic against the local cluster and every spoke) and **multi-cluster-aware reconcilers** (read on one cluster, act on another). Existing single-cluster reconcilers can be adapted to run both ways.
- **Maturity:** the library tracks controller-runtime releases (`v0.25.x` aligns with controller-runtime v0.25), but its Cluster Inventory API (`ClusterProfile`) consumer integration is still listed **Alpha** (since `v0.21.0-alpha.9`) and provider maturity varies. Check provider maturity, cluster lifecycle behavior, credential isolation, and per-cluster queue limits before production.
- **Reuse cluster clients and discovery.** Build clients once per cluster/credential set and cache them (bounded, keyed by a digest of credential material); a fresh client on every reconcile triggers aggregated discovery, whose cost scales with the target cluster's CRD count. Crossplane's provider-kubernetes measured 614 discovery requests per round and gigabytes of peak memory before caching clients; see [performance.md](performance.md#clients-and-discovery-at-fleet-scale).
- **Share clients by identity and single-flight cold starts.** One client per CR/secret makes a pod restart re-authenticate every object at once (Infisical v1 hit this). Key by endpoint + identity + credential version, collapse concurrent token exchanges with `singleflight`, reuse transports, invalidate on rotation, and bound the cache; test cold-start token count per identity. `[AUTHSTORM]`
- **Still distributed:** a fleet controller process holds connections to many clusters. Scope caches per cluster, bound concurrent reconciles, handle one cluster's slow API server without starving the queue (per-cluster rate limiting/backoff), and use leader election so only one fleet controller instance reconciles a given cluster. Consider sharding by cluster/tenant with distinct leases.

## Distributed shared-state API (what it solves, what it costs)

An alternative to hub-and-spoke is to make shared multi-cluster state a **local Kubernetes API** in each cluster, served by the API aggregation layer and backed by a distributed stateful store (ScyllaDB, CockroachDB, YugabyteDB, etc.):

- Controllers watch a **single local API server** again, which removes the hub SPOF and makes existing controller-runtime code mostly reusable.
- It requires an **east-west data path** between clusters (cluster mesh/EVPN/localnet) and a store with the needed watch semantics, partition awareness, and consistency.
- **Consistency has a topology cost:** a quorum store needs a majority of replicas in independent failure domains (typically three, or a third witness/tie-breaker) to survive one-domain loss while remaining available. With only two domains, a partition forces a choice between unavailability and eventual consistency; two domains can still provide linearizability when available. Leader election in a shared store requires linearizable consistency.
- **Coordination patterns:** a lease in the shared store; per-controller roles (one path of the reconcile loop per role); each controller reports local conditions in its own section of status so a leader can make global decisions.
- **Do not reach for this by default.** It is a newer architecture with a heavier operational surface (store upgrades, backups, network partitions, fencing). Choose it only when hub SPOF/scaling is a real requirement and the team can operate the shared store.

## Correctness rules for any multi-cluster design

| Concern | Rule |
|---|---|
| Ownership | One writer per object/field. Cross-cluster copies are reconciled by one owner, not edited from both sides; use SSA field ownership locally and never share an owner reference across API servers |
| Split brain | Fencing before failover: lease in a linearizable store or a controller-side leader check; a partition must not let two clusters both run an active workload without fencing |
| Leader election | A distinct lease name per operator/shard/cluster as appropriate; a global leader must not reconcile a cluster another controller owns; test lease loss/overlap during rolling updates |
| Identity | Cluster name + UID in labels/status/references; API objects from another cluster carry stale `resourceVersion`, `uid`, `managedFields`, owner refs — never copy raw objects across clusters |
| Credentials | One least-privilege identity per cluster; short-lived tokens/certs; rotation and revocation; scoped kubeconfig secrets; no cluster-admin in CRs; avoid a hub secret that grants all clusters write without need |
| Network | Prefer outbound-from-spoke pull; tolerate disconnects with watch re-list/backoff; bound reconnect storms; do not assume clocks are synchronized |
| Status | Small, typed summaries + conditions + observedGeneration; no full-object copies; last-synced time only if it changes on transitions, not every pass |
| Upgrades | Fleet has mixed cluster/operator versions; support N-1 CRD schema and conversion; upgrade hub/agents in order with compatibility tests; keep the CRD served versions during the rollout |
| Cleanup | Remote finalizers are idempotent and bounded; an unreachable cluster gets an explicit `CleanupBlocked`/orphan policy rather than an infinite finalizer hang |

## Testing a multi-cluster operator

- **Local multi-cluster:** multiple kind clusters (or envtest instances) with a fake/real provider; assert that a CR in cluster A never writes to B unless the design says so.
- **Failure drills:** stop the hub API server (spokes keep reconciling from last-known work), partition the network (no destructive cleanup), kill the leader controller (no duplicate writers), delete a spoke then re-register it, and upgrade one cluster ahead of the rest.
- **Identity collisions:** create the same CR name in two clusters and verify generated external names/labels do not collide.
- **Scale:** a slow or down cluster must not delay queue processing for healthy clusters; measure per-cluster queue latency and API error rate.

## Checklist

- [ ] Topology is written down with why the alternatives lost; per-cluster operator is the default unless a fleet need is proven.
- [ ] Fleet-level state lives on the hub/local API; execution is local; hub outage does not stop local convergence or trigger destructive cleanup.
- [ ] Cluster identity appears in generated names/labels/status/logs/metrics; cross-cluster refs have explicit ownership and cleanup, never cross-cluster owner refs.
- [ ] Per-cluster credentials are least privilege, rotatable, revocable; registration requires explicit opt-in where the framework supports it.
- [ ] Split-brain is fenced; one writer per object/field; leases are unique and tested under rolling restart.
- [ ] Mixed-version fleet support (N-1) and upgrade order are tested; decommission and unreachable-cluster policies are documented.
- [ ] Hub outage, network partition, cluster deletion, and duplicate-name scenarios have tests.


## Backup, restore, and disaster recovery



A backup is an artifact. Disaster recovery is a **tested sequence** that brings back the four layers a cluster depends on — infrastructure, Kubernetes objects, persistent data, and external dependencies — and proves the user path works. Backup completion is not recovery evidence; a restore drill is.

### Start from RPO, RTO, and failure scenarios

Define, per application/CRD, before choosing tools:

- **RPO (acceptable data loss):** how many seconds/minutes of writes may vanish. Drives backup frequency, WAL/binlog shipping, and replication.
- **RTO (time to restore service):** from detection/decision through infrastructure, data, traffic cutover, and validation. Drives standby topology and automation.
- **Scenario table:** cluster/region loss, namespace deletion, accidental CR deletion, bad operator release, corrupted data, storage-class failure, compromised credentials, hub/cluster decommission (see). Each scenario restores a different slice.

| Topology | RPO | RTO | Cost | Use when |
|---|---|---|---|---|
| Backup + restore into new/empty cluster | time since last backup | hours (infra + data + validation) | lowest; backup storage only | internal tools, lower tiers, reproducible state |
| Pilot light (minimal pre-built target, data restored on demand) | backup cadence | tens of minutes to hours | low; small standby footprint | important services with a defined drill |
| Warm standby (scaled-down cluster, data replicated) | replication lag | minutes | moderate | higher tiers, frequent failover drills |
| Active-active / active-passive with fencing | near zero (depends on replication) | seconds-minutes; traffic + data cutover | highest; requires consistent replication and split-brain fencing | critically available stateful services |

Do not promise an RTO your drills have not measured, or an RPO that depends on a snapshot schedule you never verified.

### The four recovery layers (and what each misses)

| Layer | Examples | Protection | Not covered by this layer |
|---|---|---|---|
| **Declared state** | Git manifests, Helm values, CRs, operators | GitOps repo, versioned release | Persistent data, secrets not in Git, external resources |
| **Cluster object/control-plane state** | etcd objects, CRDs, RBAC, webhooks, namespaces, Services, Leases | `etcd` snapshots (encrypted), Velero/Kubernetes object backup of selected resources | Volume contents, cloud infrastructure, external DNS/IAM |
| **Persistent / stored state** | PV data, databases, object stores, queues | CSI VolumeSnapshot, file-system backup, app-native dump/WAL, `VolumeGroupSnapshot`, replication | K8s object definitions (unless the dump includes them), cross-volume consistency unless coordinated |
| **External dependencies** | Cluster/nodes/network, load balancers, DNS, TLS identities, IAM, external DBs/cloud resources | infrastructure as code/Cluster API, provider backup, DNS/IaC, secret manager, per-service DR plan | Kubernetes objects and volumes |

**GitOps restores declarations, not data.** A sync into a clean cluster reports `Synced`, the StatefulSet becomes Ready, and the database is empty — the operator then provisions a fresh empty volume. The working sequence is usually: remove the empty app created by GitOps, restore the backed-up objects and volumes, validate data, then resume GitOps. Suspend GitOps controllers during a restore so they do not recreate resources while the restore tool populates them.

**The backup store must survive both clusters.** Put backups in an external S3-compatible bucket/account/region with separate credentials and retention/immutability policy; a backup stored in the cluster it protects is not a backup. Keep a read-only backup storage location (or equivalent) during a restore to prevent accidental overwrites/GC. **Object-lock caveat:** Velero warns that immutability can break backups (it writes a `Finalizing` object, then rewrites metadata to `Complete`); verify finalization and repository maintenance still work with your lock/versioning design, and test backup + restore before enforcing it. Velero treats object storage as the source of truth and syncs backup metadata from it, which makes cross-cluster restore possible — verify the same behavior in whatever tool you use.

**Backup is not atomic.** Velero's own documentation notes that cluster backups are not strictly atomic if objects are changing; for stateful apps, consistency comes from hooks/quiescing, coordinated snapshots, or application-native backup/replication.

### What to back up for an operator-managed system

- **CRDs and CRs** in scope, including owned child resources (label-select by managed-by/part-of) and cluster-scoped objects the operator creates (webhooks, RBAC, storage classes, CRDs).
- **Operator deployment artifacts:** image digest (not just a mutable tag), Deployment/ConfigMap/ServiceAccount/RBAC, feature flags, webhook configuration, certificate secrets (or the ability to reissue them).
- **CRD schema versions:** backups are taken through an API version — Velero records the server's preferred version per group/resource, and the target cluster must serve that version for restore. Keep the old served version during DR upgrades, or migrate records before relying on the backup. `StorageVersionMigration` is GA since 1.37 ([operations.md](operations.md)).
- **Secrets and credentials:** encrypted at rest and in the backup store; secret access limited to the backup identity. Never put secrets in Git or in a support bundle. If a secret is generated by the operator and not stored in a CR, restoring a cluster may re-mint it; know which external systems expect the old value.
- **Ephemeral objects:** exclude `Lease` and `Event` from application/DR backups where possible. Restoring an old leader lease record is at best noise; events are not state. Recreate lease coordination cleanly on the target cluster.
- **External resources:** an operator that provisions cloud load balancers/databases/DNS has state outside etcd. Either the operator can re-derive/reconcile it from the restored CRs idempotently, or that system needs its own backup/export. Deleting the source cluster does not delete those resources; conversely, losing the CR without a finalizer may orphan and bill them ([operations.md](operations.md)).
- **Application data:** database-native backups with restore tests (including WAL/point-in-time where the database supports it), CSI snapshots, or file-system data movers. For a multi-volume application (database + WAL + message partitions), snapshots taken at different times can each be `ReadyToUse` and still produce an inconsistent pair.

#### Multi-volume consistency

- **`VolumeGroupSnapshot` reached GA in Kubernetes 1.36** (`groupsnapshot.storage.k8s.io/v1`): one snapshot request cuts a selection of PVCs at one point in time. Check that the CSI driver actually implements the group RPCs — ordinary VolumeSnapshot support does not imply it, and most major cloud drivers had not implemented group snapshots as of mid-2026. Snapshot controller/sidecar setup must enable the feature.
- **Group snapshots are crash-consistent, not application-consistent.** They remove cross-volume time skew; they do not flush or quiesce a database. Use application hooks/pre-snapshot commands when the app requires point-in-time consistency.
- **If group snapshots are unavailable:** fall back to quiescing/freezing the application during the snapshot window, application-native backup (dump + WAL/binlog to external storage), or storage-level replication — and document the expected inconsistency window in the RPO.

### Restore mechanics

#### General sequence

1. **Prepare a clean target first.** The backup tool restores objects into an existing cluster; it does not create nodes, networks, load balancers, DNS, or node pools. Recreate the cluster with infrastructure as code/Cluster API, matching the required Kubernetes minor/version and storage classes/network. Have the target cluster ready before the disaster (the CNCF lab keeps a recovery cluster standing).
2. **Restore identity and access:** cluster credentials, CA/secrets, DNS names, TLS certs, service accounts, webhook `caBundle`/serving certs. Without these, the API server/webhooks/workloads cannot become healthy.
3. **Restore CRDs before CRs, and wait for CRD availability.** Restore tools have a default priority order (Velero's is: CRDs, Namespaces, StorageClasses, VolumeAttributesClasses, VolumeSnapshotClass, VolumeSnapshotContents, VolumeSnapshots, DataUploads, PersistentVolumes, PersistentVolumeClaims, ClusterRoles, Roles, ServiceAccounts, ClusterRoleBindings, RoleBindings, Secrets, ConfigMaps, LimitRanges, PriorityClasses, Pods, ReplicaSets, ClusterClasses, Endpoints, Services, then the low-priority tail; resources not listed, including custom resources, are restored alphabetically between high- and low-priority groups). CRDs are high-priority with a wait for availability; if your custom resources are not in the right portion, change the server flag `--restore-resource-priorities` rather than relying on a per-restore setting.
4. **Choose the operator's start timing.** If CRs are restored with the operator running, the controller may start reconciling while restore is incomplete and create children or overwrite fields. Two safe patterns: restore objects with the operator scaled to 0, then start it and let it converge from specs; or restore into an empty cluster and let the operator create/repair children from CR specs, with existing resources handled deliberately. Avoid running two writers during restore.
5. **Preserve or rebuild status deliberately.** Velero removes `status` by default because controllers recompute it; status restoration is opt-in (`--status-include-resources` or the `velero.io/restore-status` annotation since Velero 1.16). Status is usually derived; restore it only for CRDs whose status contains non-rebuildable environment data. Never restore `resourceVersion`, `uid`, `managedFields`, `generation`, or stale owner-reference UIDs by hand; verify the tool strips/remaps cluster-specific metadata.
6. **Finalizers and deleted objects:** restored CRs may carry finalizers from the backup. If the operator is not present or the external resource is already gone, cleanup must be idempotent and must not block deletion forever. Decide whether to restore with finalizer cleanup running or strip finalizers for intentionally orphaned restored objects; document which resources are guaranteed to be cleaned.
7. **Restore data and run restore hooks.** For database/PVC restores, create PVCs and bind restored volumes before starting consuming pods; run restore hooks before app containers start if needed. Existing resources: Velero's default `existing-resource-policy=none` skips what already exists; `update` patches best-effort (not for PVC data). In-place volume data restore uses `--existing-volume-data-policy=full|incremental`, requires consuming pods removed and their controllers prevented from recreating them. Restoring over a live app is a different operation from restoring into a clean target — treat in-place restore as a maintenance action.
8. **Validate before saying "recovered":**
   - expected application data (row counts/content/checksums) and the user path (DNS/TLS/HTTP/queue),
   - every CR reaches the expected conditions with `observedGeneration` current,
   - no duplicate/orphaned children, no stuck finalizer, no write storm (`reconcile_total`, resource version churn),
   - leader lease elected, webhook serving, `storedVersions` clean, backups resuming to the expected location,
   - measured clock from start to validated service — the actual RTO.

Velero defaults worth knowing: default non-destructive restore skips existing resources; ServiceAccounts merge; namespace mapping (`--namespace-mappings`) renames references including PV claimRef; storage-class/image mapping uses labeled ConfigMaps (`velero.io/change-storage-class`, `velero.io/change-image-name`), not generic flags; restore hooks support ordering; backup TTL defaults to 30 days and GC runs periodically; `--existing-volume-data-policy=full|incremental` handles in-place data restore separately from object restore (pods must be quiesced/removed).

### Disaster-recovery-specific concerns

#### Split brain and fencing

Multi-site active/active or active/passive state must not be driven by two controllers that both believe they are active after a partition. Use a linearizable lease/fencing token from a consistent store (three or more failure domains for full consistency), or a single cluster's API server as the arbiter. Before promoting a standby: fence the old primary, confirm it cannot write, promote data replication, then switch traffic. "Last writer wins" on Kubernetes status or a shared database is not a DR strategy.

#### Operator state in DR

- Deploy the same operator image digest (and CRDs) in the recovery cluster before/with the restored CRs; do not rely on the failed cluster's running operator.
- The operator itself must be recoverable from release artifacts, not only from a running cluster: image, CRDs, RBAC, webhook configs, flags, and CRs are release artifacts.
- If a hub/fleet control plane hosts the operator, losing that hub must not prevent local DR runbooks ; keep restore credentials and runbooks outside the failed cluster.
- After restore, the operator's cache warms and may repair children; make sure it does not delete freshly restored data because labels/owner refs differ. Test with the real operator, not only the backup tool.

#### Alerting and evidence

Monitor what tells you a backup is unusable, not just that it exists:

- backup age since last successful run, failures/partial failures, storage bytes/objects and checksum, snapshot readiness;
- a backup with zero data moved is a failure condition (e.g. Velero data uploader progress bytes completed);
- restore-drill last success date, measured RTO, and RPO gap; stale drills are an alert, not a report;
- capacity and quota headroom in the recovery cluster (a DR cluster that cannot schedule the restored workloads is not a recovery target);
- backup storage retention/GC failures and BSL read-only/errors.

### Restore drills: the proof

A recovery test is **not** deleting a pod and watching it return; that proves workload reconciliation. A DR drill:

1. Restores a complete stateful application into a clean target that has never run it (a different cluster/infrastructure when possible; storage-class mapping included).
2. Validates data and the user path against known expected contents, not just pod `Ready` or a green dashboard.
3. Measures the end-to-end clock and records the actual RTO/RPO.
4. Tests the operator's reconciliation after restore: conditions settle, no duplicate children, no stuck finalizers, and drift repair still works.
5. Cleans up the drill environment and records the result as release evidence.

Run drills on a schedule and before releases that change CRDs, backup format, operator topology, or storage. Include at least: namespace/CR restore, full cluster rebuild, cross-cluster migration, multi-volume app consistency (if stateful), hub/spoke failover (if multi-cluster), and restore of a CR created by the previous operator version.

**CNCF's three reproducible failure scenarios** are a good minimum matrix: verify bytes/data actually moved and restored; restore stored state, not only Git declarations; and use a coordinated snapshot for multi-volume state. They also highlight gaps no single tool closes: no standard cross-cluster failover contract, no standard "application recovery unit" in core Kubernetes, and backup-success metrics being mistaken for recovery evidence.

### Checklist

- [ ] RPO/RTO and failure scenarios are written down; backup schedule, retention, encryption, off-cluster storage, and access control match them.
- [ ] Backups cover CRDs, CRs, owned child objects, operator artifacts, secrets safely, external state (or re-provisioning), and PV/application data.
- [ ] Multi-volume state uses coordinated snapshots (`VolumeGroupSnapshot` where the CSI driver supports it) or application-native backup; crash-consistency is not called application-consistency.
- [ ] Restore order (CRD → namespace/RBAC/secrets → operator → CRs/children → data), existing-resource policy, status/finalizer handling, and operator start timing are decided and tested.
- [ ] GitOps is paused during restore; restore does not fight the reconciler or create duplicate/empty volumes.
- [ ] Restore target infrastructure, DNS/TLS/identity, storage classes, and quota capacity are pre-planned and created outside the backup tool.
- [ ] A restore into a clean cluster validates data and the user path and measures RTO; the drill is repeatable and recorded.
- [ ] Split-brain is fenced with a linearizable lease/token for active-passive/active-active; standby promotion is tested.
- [ ] Backup freshness, failures, bytes moved, drill age, and recovery capacity are alerted on.


## Sources

| Tag | Source |
|---|---|
| `[MCAST]` | "Multicluster operators: A distributed approach" (Red Hat, 2026) — https://developers.redhat.com/articles/2026/10/multicluster-operators-a-distributed-approach |
| `[OCM]` | Open Cluster Management architecture (hub-agent, klusterlet, registration, placement) — https://open-cluster-management.io/docs/concepts/architecture/ |
| `[KARMADA]` | Karmada architecture (API server, controller manager, scheduler, member clusters) — https://karmada.io/docs/core-concepts/architecture/ |
| `[MCRT]` | multicluster-runtime (controller-runtime multi-cluster controllers) — https://github.com/kubernetes-sigs/multicluster-runtime |
| `[AUTHSTORM]` | Infisical operator rebuild: shared client per identity — https://infisical.com/blog/kubernetes-operator-rebuild |
| `[DR]` | CNCF, "Kubernetes disaster recovery: Guidance from three reproducible failure scenarios" — https://www.cncf.io/blog/2026/09/10/kubernetes-disaster-recovery-guidance-from-three-reproducible-failure-scenarios/ |
| `[VELERO]` | Velero docs: how it works, restore reference, backup reference, hooks — https://velero.io/docs/main/how-velero-works/ |
| `[VELERO-RESTORE]` | Velero restore reference (ordering, existing-resource policy, status, namespace mapping) — https://velero.io/docs/main/restore-reference/ |
| `[VGSNAP]` | Kubernetes v1.36: VolumeGroupSnapshot GA — https://kubernetes.io/blog/2026/05/08/kubernetes-v1-36-volume-group-snapshot-ga/ |
| `[ETCD]` | Operating etcd: backup and restore — https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/ |
| `[K8SAPI]` | CRD versioning and storage migration — https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/ |
