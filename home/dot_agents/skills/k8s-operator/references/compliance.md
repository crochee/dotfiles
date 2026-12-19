**Load this reference when:** configuring Kubernetes audit logging for an operator or its CRDs, building a compliance/evidence story (SOC 2, ISO 27001, CIS, NIST, internal controls), handling data protection and policy exceptions, or preparing an audit-ready release. Technical hardening, SLSA/Sigstore and admission verification are in [security.md](security.md); release artifacts are in [operations.md](operations.md).

# Compliance and Audit

Compliance for an operator has two deliverables: **records** that prove who did what (API server audit logs, shipped off-cluster and tamper-resistant) and **controls** that make the desired state enforced (least privilege, restricted Pod Security, admission policy, signed provenance). Status conditions, Events, metrics, traces, and controller logs are not substitutes for audit logs.

## Kubernetes audit logging

Audit records originate in `kube-apiserver` — every API request, including the controller's own writes, is evaluated against an ordered policy and written to a backend. `[AUDIT]`

- **Stages:** `RequestReceived`, `ResponseStarted` (long-running requests such as watch), `ResponseComplete`, `Panic`.
- **Levels:** `None` (drop), `Metadata` (who/what/when/where, no bodies), `Request` (metadata + request body), `RequestResponse` (metadata + request + response body). First matching rule wins. A policy with zero rules is rejected (`loaded illegal policy with 0 rules`) and fails API-server startup; omitting `--audit-policy-file` disables audit entirely. Use `rules: [{level: Metadata}]` for a catch-all.
- **Bodies are dangerous.** `RequestResponse` on Secrets, ConfigMaps, ServiceAccount token requests, or a CR whose `spec` carries credentials writes the secret into the audit log, where it outlives the Secret. Use `Metadata` for any resource that can contain sensitive data; use `Request` only where the body is needed for forensics and cannot hold secrets. The audit log is often the easiest credential exfiltration path in a cluster.
- **Omit `RequestReceived`** for high-volume/watch traffic where you only need completed outcomes (`omitStages: ["RequestReceived"]`); it halves noisy duplicate records.

### Audit policy shape for an operator

Design rules in this order (first match wins) and test them:

| Traffic | Level | Why |
|---|---|---|
| `secrets` (all verbs), `serviceaccounts/token`, `configmaps` that may hold credentials | `Metadata` | Never persist secret material; still record who accessed it |
| Writes to the operator's CRDs (`things.example.com`: create/update/patch/delete) | `Request` if schema is guaranteed non-sensitive, else `Metadata` | Who changed intent; `Request` lets you diff spec changes, but only if the CRD forbids secret material |
| Operator service account (`system:serviceaccount:op-system:op`) writes to children | `Metadata` (or `Request` for `pods`/`deployments` if policy allows and no secrets) | Distinguish controller actions from human actions; high volume, avoid bodies |
| RBAC (`roles`, `rolebindings`, `clusterroles`, `clusterrolebindings`), webhook configurations, CRDs, admission policies | `Request` | Privilege and enforcement changes are high-value; small volume |
| `pods/exec`, `pods/attach`, `portforward` (create) | `Request` | Interactive access; `Request` logs the request body, but command arguments in query parameters appear in `requestURI` even at `Metadata` — restrict RBAC and redact query values if commands can carry secrets |
| Token creation (`serviceaccounts/token`) | `Metadata` | Token issuance without persisting request bodies; `impersonate` is an authorization check, not a request verb — detect impersonation in the SIEM via non-empty `impersonatedUser`/`impersonatedUserGroups` |
| Controller-internal watch/list noise (leases, events, health) | `Metadata` with `omitStages: RequestReceived`, or `None` for very high-volume reads if policy permits | Cost control; keep writes |
| Default catch-all | `Metadata` | Baseline coverage; never `None` by default |

```yaml
apiVersion: audit.k8s.io/v1
kind: Policy
omitStages: ["RequestReceived"]
rules:
  - level: Metadata
    resources:
      - group: ""
        resources: ["secrets", "serviceaccounts/token"]
      - group: "authentication.k8s.io"
        resources: ["tokenreviews"]
  - level: Request
    resources:
      - group: "things.example.com"
        resources: ["things"]
        verbs: ["create", "update", "patch", "delete"]
      - group: "rbac.authorization.k8s.io"
        resources: ["roles", "rolebindings", "clusterroles", "clusterrolebindings"]
      - group: "admissionregistration.k8s.io"
        resources: ["validatingwebhookconfigurations", "mutatingwebhookconfigurations",
                    "validatingadmissionpolicies", "validatingadmissionpolicybindings",
                    "mutatingadmissionpolicies", "mutatingadmissionpolicybindings"]
      - group: "apiextensions.k8s.io"
        resources: ["customresourcedefinitions"]
      - group: ""
        resources: ["pods/exec", "pods/attach", "pods/portforward"]
        verbs: ["create"]
  - level: None
    verbs: ["get", "list", "watch"]
    resources:
      - group: "coordination.k8s.io"
        resources: ["leases"]
  - level: Metadata
    users: ["system:serviceaccount:op-system:op"]
  - level: Metadata
```

This is a starting point, not a universal policy: if a `Thing` can carry credentials, its rule must be `Metadata`; if a namespace is excluded for cost, record why and keep writes/privileged operations.

### Backends, loss, and integrity

- **Log backend** writes JSONlines to a file (`--audit-log-path`, `--audit-log-maxage`, `--audit-log-maxbackup`, `--audit-log-maxsize`). In the default `blocking` mode a slow or full audit disk stalls API requests; batching is available but not recommended and can drop events under buffer overflow. Mount a persistent host path for API server pods, rotate, and ship immediately off-node.
- **Webhook backend** sends audit events to an authenticated remote API (kubeconfig-style config). It defaults to `batch` mode: events are buffered (default buffer 10,000, batch 400, batch throttle 10 batches/sec) and **dropped when the buffer overflows**; `blocking` trades availability for delivery, and `blocking-strict` fails the request if audit logging fails at `RequestReceived`. Choose the trade explicitly: compliance usually requires monitoring dropped events and an HA collector, not making the control plane fail open/closed unknowingly. Event truncation (`--audit-log-truncate-enabled` / `--audit-webhook-truncate-enabled`) is disabled by default; enable it with documented limits if payloads can be large.
- **Ship to an append-only/immutable store** with write-only credentials separate from the cluster's admin credentials (SIEM/object lock/WORM, restricted retention). An audit log on the API server host is deletable by anyone with host/cluster admin access.
- **Retention and time:** set retention per policy (days/years/legal hold), keep NTP/time sync, and record cluster, API server instance, and policy version. Kubernetes audit events identify the requesting user, SA, UID, source IP, user agent, verb, resource, request URI, response status, and stage; use them to separate human users from controller SAs.
- **Alert on gaps and forbidden access:** no audit events arriving from a cluster; `apiserver_audit_error_total` rising or `apiserver_audit_event_total` flat; backend buffer/queue drops; 401/403 spikes; unexpected subjects writing CRs; the operator SA calling `delete` on PVs/PVCs/namespaces or `list`/`get` on Secrets outside its design; RBAC/webhook/CRD changes; `impersonate`; token creation; and `pods/exec`. Audit policy files and API-server flags are host configuration, not API audit objects — monitor them with host file-integrity/config-drift controls, not kube-apiserver audit logs.

### What is not in the audit log

- **External side effects:** cloud API calls, DNS edits, database changes made by the controller are not API-server audit events. Enable the provider's own audit trail (cloud trail/Activity Log) and record operation IDs in status/logs if you need end-to-end attribution.
- **Business-level intent:** the audit log says "SA updated `Thing/sample`"; if you need a durable record of external actions, write a small append-only operation log or use the external system's audit trail. Never use Kubernetes Events (aggregated, TTL-expired) or status conditions as the audit record.
- **Controller internals:** reconcile decisions belong in structured logs/metrics/traces ([observability.md](observability.md)); correlate by timestamp, SA identity, and object. Audit records are not a debugging log; debug logs are not evidence.

### Audit tests

- Apply the policy to a kind cluster (or real API server config) and prove: a Secret read/write emits only `Metadata` (no `data`), a CR write by a human and by the operator SA are recorded with distinct `user`, an RBAC/webhook change is `Request`, and the operator's own writes are attributable.
- Break the audit sink and verify the chosen failure mode (drop + alert vs block) matches the compliance requirement; confirm the alert fires.
- Confirm node/Pod restart of an API server does not lose the host log path and that log rotation retention matches policy.
- Send an impersonated request (assert both `user` and `impersonatedUser` are recorded) and a `pods/exec` with a sentinel argument (confirm query-string redaction if commands may carry secrets).

## Controls as code and evidence

| Control area | Enforce with | Evidence to retain |
|---|---|---|
| Pod security | Pod Security Standards `restricted` (admission enforce; audit/warn during migration), Kyverno/validating policies | Namespace labels, policy bundle, admission denial reports |
| RBAC / least privilege | Generated Roles from markers, no wildcards, dedicated SA, periodic access review (`kubectl auth can-i --list`, `SubjectAccessReview`) | Rendered Role/ClusterRole, access-review sign-off, break-glass records |
| Network / tenancy | Default-deny NetworkPolicy, namespace isolation, ResourceQuota/LimitRange | NetworkPolicy manifests, quota policy, tenant isolation test |
| Supply chain | Signed digest-pinned images, SLSA provenance/VSA policy, SBOM, VEX, vulnerability gates ([security.md](security.md)) | Image digests, cosign verify output, VSA/provenance, SBOM, scan + VEX, declared SLSA levels |
| Admission / guardrails | `ValidatingAdmissionPolicy`/CEL, Kyverno/Gatekeeper; tamper-resistant baseline via manifest-based admission control ([security.md](security.md)) | Policy manifests at digest/commit, admission reports, exception approvals |
| Change management | GitOps source of truth, reviewed PRs/signed commits, no manual prod edits except break-glass | Merge/approval records, release diff, rollback record |
| Data protection | No secrets/PII in CR/status/events; encryption at rest (KMS v2); encrypted backup store; retention/erasure procedure | CRD data classification, KMS/encryption config, backup encryption + retention, deletion ticket/audit |
| Availability / recovery | HA + PDB, backup/restore drill, measured RTO/RPO ([operations.md](operations.md), [fleet-dr.md](fleet-dr.md)) | Drill report, alert rules, incident postmortems |
| Vulnerability management | SBOM + scanner, Kubernetes CVE feed, VEX decisions, rebuild SLA | Scan report, triage/VEX, remediation dates |
| Audit | Audit policy + immutable off-cluster sink, alerting | Policy version, retention config, log delivery SLO, sample evidence |

- **Policy exceptions must expire.** Every waiver needs owner, reason, scope, approval, and expiry; it produces an audit record when created/used, is re-evaluated periodically, and is never a silent namespace exemption. Kyverno v1.20+ `PolicyException` supports `spec.expiresAt` (plus metadata and compensating `spec.validations` for validating policies); set an explicit expiry and track `PolicyReport` skips. On older Kyverno or engines without an expiry field (e.g. Gatekeeper constraints), enforce expiry through GitOps deletion, a reconciler annotation, or an admission policy. Gatekeeper audit and Kyverno policy reports provide drift evidence; test that a violation is blocked and visible.
- **Manifest-based admission control (beta 1.37, gate `ManifestBasedAdmissionControlConfig`)** is the tamper-resistant baseline when `staticManifestsDir` is configured: static policies are active at API server startup, operate independently of etcd, and can protect API-based admission objects from modification/deletion. `staticOrder` only exists from Kubernetes 1.38 — do not set it while any 1.37 API server remains. Use it for a narrow, reviewed baseline; tenant policies stay API-based. Control of API server manifests/flags is part of the trusted computing base and must be in change management. `[MBAC]`
- **Data protection and deletion:** avoid storing PII/credentials in CRs/status/backups; if you must, classify the field, encrypt at rest, restrict RBAC/backups, and document retention. Right-to-erasure/deletion must cover child resources, external resources cleaned by finalizers, backups/snapshots per retention, and audit records per legal-hold rules; audit logs may retain metadata even when payloads are removed, so keep payloads out in the first place.
- **Multi-cluster evidence:** aggregate audit logs from every cluster into the same immutable store with cluster identity; policy bundles and admission reports must match across clusters; hub/agent access needs its own audit trail; record cluster registration/approval events.
- **Release evidence bundle:** for each release (and at least per audit period), retain image digest + signature verification output, provenance/VSA and verified SLSA level, SBOM + scan/VEX, CRD schema hash, rendered RBAC, admission-policy bundle hash, audit-policy config, upgrade/rollback record, last restore-drill result, and open exceptions. It should be reproducible from the repo and CI artifacts, not assembled by hand from shell history.

## Checklist

- [ ] An audit policy exists, has rules in the right order, and never records bodies for Secrets or secret-bearing CRDs.
- [ ] Audit records leave the cluster immediately to an append-only/immutable store with separate credentials and documented retention.
- [ ] Audit backend loss/overflow is monitored and its failure mode (drop vs block) is a documented decision.
- [ ] Audit tests prove Secret body exclusion, human vs operator-SA attribution, and RBAC/webhook/CRD changes at `Request`.
- [ ] Events, conditions, traces and logs are not presented as audit evidence; external API calls have provider audit logs.
- [ ] Pod Security restricted, least-privilege RBAC/access review, NetworkPolicy, resource limits, and policy exceptions with expiry are in place.
- [ ] SBOM, signed provenance/VSA, verified SLSA level, vulnerability scan/VEX, and image digests are retained and enforced at admission.
- [ ] Data classification, encryption at rest, backup retention/encryption, and deletion procedure cover children and external resources.
- [ ] A release evidence bundle can be reproduced from repository/CI artifacts; manifest-based baseline policies are protected by host config change control.

## Sources

| Tag | Source |
|---|---|
| `[AUDIT]` | Kubernetes Auditing (levels, stages, backends, batching) — https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/ |
| `[SLSA]` | SLSA specification v1.2 (build/source tracks, provenance, VSA) — https://slsa.dev/spec/v1.2/ |
| `[VSA]` | SLSA Verification Summaries for registry.k8s.io images (2026) — https://www.kubernetes.dev/blog/2026/10/28/registry-k8s-io-verification-summaries/ |
| `[SIGSTORE]` | Sigstore security model — https://docs.sigstore.dev/about/security/ |
| `[K8SAPI]` | Validating admission policy — https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/ |
| `[MBAC]` | Manifest-based admission control — https://kubernetes.io/docs/reference/access-authn-authz/manifest-admission-control/ |
| `[PODSEC]` | Pod Security Standards — https://kubernetes.io/docs/concepts/security/pod-security-standards/ |
| `[RBAC]` | RBAC good practices — https://kubernetes.io/docs/concepts/security/rbac-good-practices/ |
| `[OWASP]` | OWASP Kubernetes Top 10: inadequate logging and monitoring — https://kubernetes-top10.owasp.org/2025/en/src/K10-Inadequate-Logging-And-Monitoring.html |
