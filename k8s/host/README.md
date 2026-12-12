# Host Docker daemon config

Archive of the host's `/etc/docker/daemon.json`. The host copy is missing or
out of date whenever `docker info` reports an empty `Registry Mirrors` list —
that is the state this archive was repaired from on 2026-12-12 (`/etc/docker`
did not exist at all, so every pull went straight to Docker Hub).

## Why an archive, not managed config

The file is host-state (different per host) and editing it requires a dockerd
restart. Mistakes break all containers on the host. The repo copy is a
reference + bootstrap:

```bash
sudo mkdir -p /etc/docker
sudo cp k8s/host/daemon.json /etc/docker/daemon.json
sudo systemctl restart docker
```

## Mirrors

Only endpoints that answered on 2026-12-12 are listed; the previous set
(`ustc`, `hub-mirror.c.163.com`, `dockerproxy.1panel.live`, `dockerhub.icu`)
was dead (TLS reset / handshake timeout / 403).

| endpoint | notes |
| --- | --- |
| `docker.m.daocloud.io` | responds 401 on `/v2/` (alive); blobs redirect to Cloudflare R2 |
| `docker.1ms.run` | responds 401 (alive); ~13 KB/s measured from this host |

Mirror throughput is **cache-dependent**, not a property of the endpoint:
DaoCloud served a warm image at 330–640 KB/s and the same host served a cold
blob at 0.3 KB/s, because a miss proxies from upstream — the same throttled
international path that produced the original failure. Treat mirrors as a
best-effort accelerator, not as a guarantee.

In-cluster pulls use the same endpoints through
`../kind-cluster-config.yaml` `containerdConfigPatches`.

## Re-syncing

```bash
sudo cp /etc/docker/daemon.json ~/.dotfiles/k8s/host/daemon.json
diff /etc/docker/daemon.json ~/.dotfiles/k8s/host/daemon.json && echo OK
```
