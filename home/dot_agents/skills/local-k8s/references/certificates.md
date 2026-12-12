# Certificates for a Local Cluster

Load this reference when: installing cert-manager, choosing between self-signed and CA issuers, bootstrapping a local root, wiring TLS into ingress, or debugging a certificate a client refuses.

## The chain in one page

A certificate is a public key plus an identity plus a signature. The signature comes from a CA; the client decides whether to trust that CA.

- **Leaf** — the certificate a server presents. Its `subjectAltName` (SAN) must contain every name the client dials. Common Name alone is not enough for modern clients.
- **CA** — a certificate with `basicConstraints: CA:TRUE` and, usually, `keyCertSign`. It can sign other certificates.
- **Chain** — leaf, then intermediates, ending at a root the client already trusts.
- **Trust store** — the client's list of roots. A chain that verifies to an unknown root fails as `x509: certificate signed by unknown authority`, regardless of how correct the leaf is.

Validation checks four things: signature chain, hostname (SAN), usage (`serverAuth` for a server), and validity window. Debug in that order.

## What cert-manager installs

| Component | Role |
|---|---|
| controller | watches `Certificate`, `CertificateRequest`, `Order`, `Challenge`; issues and renews |
| webhook | validates and mutates cert-manager resources before the API server stores them |
| cainjector | injects CA bundles into webhook configurations and API services |
| startupapicheck | one-shot wait for the API and webhook to serve |

Install a pinned static manifest for a local cluster, or a pinned chart when you already run Helm:

```bash
kubectl apply -f cert-manager.yaml
kubectl -n cert-manager get pods -w
kubectl -n cert-manager wait --for=condition=Available deploy --all --timeout=300s
cmctl check api --wait=2m        # prints: The cert-manager API is ready
```

`cmctl check api` performs a dry-run certificate creation against the webhook. It is a stronger readiness signal than pod status. Apply the first `ClusterIssuer` only after it passes.

Order matters: CRDs, then controller and webhook, then issuer, then `Certificate`. Applying a `Certificate` before the webhook answers produces a `connection refused` error from the API server, not a pending certificate.

## Issuer choice

`Issuer` is namespaced; `ClusterIssuer` is cluster-scoped. Local clusters normally want a `ClusterIssuer` so every namespace can reference it.

| Issuer | Signs with | Good for | Limit |
|---|---|---|---|
| `SelfSigned` | a key generated per certificate | bootstrap, webhook TLS, throwaway test servers | the leaf is its own root; nobody trusts it by default |
| `CA` | a key and certificate stored in a Secret | one local root signing many leaf certificates | you own rotation and trust distribution |
| `ACME` | a public CA through HTTP-01 or DNS-01 | a real domain with public DNS | needs reachability; not a laptop default |

A `SelfSigned` issuer does not keep a CA key: each `Certificate` is signed with its own key, so the issuer and subject match. Use it once to bootstrap a CA `Certificate`, then switch to a `CA` issuer for leaves.

## Self-signed baseline

```bash
kubectl apply -f clusterissuer-selfsigned.yaml
kubectl apply -f certificate-smoke.yaml
kubectl get clusterissuer selfsigned
kubectl get certificate smoke
```

The secret contains `tls.crt`, `tls.key`, and `ca.crt`. For a self-signed leaf, `ca.crt` is the leaf itself. Verify:

```bash
kubectl get secret smoke-tls -o jsonpath='{.data.tls\.crt}' | base64 -d > tls.crt
openssl x509 -in tls.crt -noout -subject -issuer -ext subjectAltName -dates
openssl verify -CAfile tls.crt tls.crt
```

A client that trusts that certificate accepts it. A browser without that trust shows the expected warning. That is a trust problem, not a cert-manager problem.

## Bootstrap a local CA

Use [../assets/local-ca-chain.yaml](../assets/local-ca-chain.yaml) as the shape:

1. A `SelfSigned` `ClusterIssuer` named `selfsigned`.
2. A `Certificate` with `isCA: true`, a long duration, and a Secret name (for example `local-ca`) in the cert-manager namespace.
3. A `CA` `ClusterIssuer` pointing at that Secret with `spec.ca.secretName`.
4. Leaf `Certificate` resources referencing the CA issuer.

Choices worth making explicit:

- **Key algorithm.** ECDSA P-256 is small and fast and supported by modern clients. RSA 2048 is the compatibility answer for old tooling.
- **Durations.** A local root can last years. A 90-day leaf with `renewBefore: 720h` renews with 30 days left (two thirds elapsed). Rotating the root breaks clients that trust only the new root, so keep the old root in the bundle until every leaf has been reissued.
- **SANs.** List every name a client will dial: `app.localhost`, `app.default.svc`, `app.default.svc.cluster.local`, and any external name or IP.
- **Secret contents.** `tls.crt` is the leaf plus chain, `tls.key` is the private key, `ca.crt` is the root. Clients need `ca.crt`, not `tls.crt`, as their trust input.

Export the root and install it where clients look:

```bash
kubectl -n cert-manager get secret local-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > local-ca.crt

# Debian/Ubuntu (including most WSL distributions)
sudo cp local-ca.crt /usr/local/share/ca-certificates/local-ca.crt
sudo update-ca-certificates

# Fedora/RHEL
sudo cp local-ca.crt /etc/pki/ca-trust/source/anchors/local-ca.crt
sudo update-ca-trust

# macOS
sudo security add-trusted-cert -d -r trustRoot \
  -k /Library/Keychains/System.keychain local-ca.crt
```

Adjust the namespace if cert-manager is installed elsewhere. Browsers may keep a separate store. On WSL, a browser on Windows does not read the Linux trust store; import the root on the Windows side as well. `curl --cacert local-ca.crt` proves the Linux path without touching any store.

## Local TLS without cert-manager

When the goal is a host-trusted certificate rather than in-cluster issuance:

| Tool | Produces | Best for |
|---|---|---|
| `mkcert` | a local root plus leaf certificates, installed into system and browser stores | developer laptops, one command |
| `step-ca` | a small ACME-capable CA with provisioners | team or CI PKI with rotation |
| `openssl` | a hand-made CA and leaf | a throwaway fixture checked into a test |

cert-manager can still feed these: export its CA and install it, or point a `CA` issuer at a Secret created by the external tool. Pick one owner for the root so two roots do not fight over the same names.

## Ingress TLS

With an ingress implementation installed (cloud-provider-kind or a controller), let the annotation create the Certificate:

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: app
  annotations:
    cert-manager.io/cluster-issuer: local-ca
spec:
  ingressClassName: nginx   # set your controller's class; cloud-provider-kind handles class-less Ingress
  tls:
    - hosts: [app.localhost]
      secretName: app-local-tls
  rules:
    - host: app.localhost
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: app
                port:
                  number: 80
```

The ingress-shim creates a `Certificate` in the Ingress namespace. The `hosts` in `spec.tls`, the `dnsNames` of the resulting Certificate, and the names clients dial must agree. Many resolvers and browsers map `*.localhost` to loopback, which makes it useful for local ingress; otherwise add entries to `/etc/hosts`. Use either the annotation or an explicit `Certificate` that owns the same `secretName`, not both; two owners fight over one Secret.

## Verification

```bash
kubectl get clusterissuer,certificate,order,challenge -A
kubectl describe certificate app-local -n default
cmctl status certificate app-local -n default
kubectl get secret app-local-tls -n default

openssl x509 -in tls.crt -noout -text | grep -A1 'Subject Alternative Name'
openssl verify -CAfile local-ca.crt tls.crt
openssl s_client -connect 127.0.0.1:443 -servername app.localhost \
  -verify_hostname app.localhost -CAfile local-ca.crt </dev/null
curl --resolve app.localhost:443:127.0.0.1 --cacert local-ca.crt https://app.localhost/
```

`openssl s_client` proves the server presents the expected chain and SAN. `curl --cacert` proves a client accepts it. Both are cheap; run them before blaming the application.

## Common certificate failures

| Symptom | Cause | Check |
|---|---|---|
| `connection refused` when applying a `Certificate` | webhook not serving yet | `cmctl check api --wait=2m` |
| Certificate stays `Ready=False` | issuer not ready, or Secret missing | `kubectl describe clusterissuer`; issuer events |
| `x509: certificate is valid for X, not Y` | SAN does not include the dialed name | `openssl x509 -ext subjectAltName` |
| `x509: certificate signed by unknown authority` | client lacks the root | pass `--cacert` or install the root |
| `x509: certificate has expired` | clock skew or a short leaf | `openssl x509 -dates`; WSL clocks drift after sleep |
| Browser warns but curl passes | browser trust store differs from the system store | import the root in the browser |
| CA rotation broke every leaf | root Secret replaced | reissue leaves after rotating a CA, or keep the root longer |
