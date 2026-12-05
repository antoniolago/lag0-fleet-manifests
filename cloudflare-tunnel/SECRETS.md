# cloudflare-tunnel — credentials

The `cloudflared` Deployment runs the **locally-managed** tunnel `nb-mgmt`
(`6f50e834-7f17-4cc4-82ff-29ce2c3f5cf5`, account `c1cc5014eef16759e267a5d4f8254d4d`) and mounts
its credential from the Secret **`cloudflare-tunnel/cloudflared-credentials`**, key
`credentials.json`.

## ⚠️ Why `credentials-secret.yaml` is gone

That file was committed here, and **this repository is public** — anyone could read the
`TunnelSecret` and register their own connector on the tunnel (which would let them serve
traffic for `*.lag0.com.br`). The file was removed from the tree on **2026-09-18** and the
credential must be **rotated**: deleting a file does not delete it from git history, so only
rotation neutralizes a leaked secret.

After rotation the credential lives **only** in the cluster (the Kustomization runs with
`prune: false`, so removing the resource from git leaves the Secret in place) and must be
backed up in Vaultwarden. Nothing in this directory may ever contain the value again.

## Read the credential that is live in the cluster

```bash
kubectl get secret -n cloudflare-tunnel cloudflared-credentials \
  -o jsonpath='{.data.credentials\.json}' | base64 -d
```

## Rotate it

Both paths must be followed by updating the Secret and restarting `cloudflared`: replicas keep
the credential they started with, and an attacker's replica does too (Cloudflare only refuses
*new* connections opened with the old secret).

### A. Automated (API) — `rotation/scripts/cf-tunnel-rotate.py`

Needs a Cloudflare API token with **`Cloudflare Tunnel Write`** (Account scope); recommended
home for that token is a Vaultwarden item synced by VKS into the `rotation` namespace.

```bash
# 1. permissions + current state (changes nothing)
python3 rotation/scripts/cf-tunnel-rotate.py --check

# 2. rotate: PATCH cfd_tunnel {tunnel_secret}, update the K8s Secret, restart cloudflared,
#    drop existing connections (what Cloudflare recommends for a compromised token)
python3 rotation/scripts/cf-tunnel-rotate.py --force-disconnect
```

`--force-disconnect` calls `DELETE /cfd_tunnel/{id}/connections`, which kills any connector
holding the old secret, including an attacker's. Expect a few seconds of downtime for
`*.lag0.com.br`. The script is stdlib-only (no `kubectl`, no `curl`) so it runs on
`python:3-alpine` with a ServiceAccount that can patch Secrets and Deployments — unlike
`cf-rotate.py`, which shells out to `kubectl` from that same image.

### B. Manual (dashboard)

1. Cloudflare dashboard → **Networking → Tunnels → nb-mgmt → Rotate token**.
2. Store the new token in Vaultwarden — never in git.
3. Put it back into the Secret (`eyJ...` is base64 of `{"a":account,"t":tunnel,"s":secret}`)
   and restart:

   ```bash
   kubectl rollout restart -n cloudflare-tunnel deploy/cloudflared
   ```

## Related

* `../rotation/scripts/cf-tunnel-rotate.py` — rotation tool (untested against a live token:
  no credential in this cluster has `Cloudflare Tunnel Write`, see the note above).
* `../rotation/scripts/cf-rotate.py` — rotates the *DNS* API token
  (`cert-manager/cloudflare-secrets`). Its CronJob runs on `python:3-alpine`, which has **no
  `kubectl`** while the script shells out to it → every run exits 1
  (`BackoffLimitExceeded`, last run 2026-09-01). It also needs the missing
  `rotation/rotation-global-key` secret.
* Keep this directory free of any `credentials.json`, token or key.

## The live config is the dashboard/API one — and order matters

`config_src` of `nb-mgmt` is `cloudflare`: the connectors download their ingress from Cloudflare and
**ignore** `configmap.yaml` in this directory. Editing the ConfigMap and reconciling changes nothing on
the wire; treat it as a mirror of the live config. Changes go through
`PUT /accounts/<acc>/cfd_tunnel/<id>/configurations` (token needs `Cloudflare Tunnel: Edit`), and the
connectors pick it up in seconds — a Deployment restart is not needed, but the ConfigMap volume in the
pod is stale until the pod is recreated, which is why the file and the live config drift silently.

**Routes are matched in order, first match wins.** The dashboard appends a new route *after*
`*.lag0.com.br`, so any host added there never matches: requests fall through to the wildcard, reach
`istio-gateway`, and the host answers `404` while the tunnel looks healthy. It cost an afternoon to
see it because both the edge and the istio gateway return `404` with `Server: cloudflare` (cloudflared
rewrites the header), so the response alone cannot tell you which hop answered. Keep specific hostnames
above the wildcard:

```yaml
ingress:
  - hostname: "nb.lag0.com.br"      # tcp
  - hostname: "netbird.lag0.com.br" # tcp
  - hostname: "backup.lag0.com.br"  # http
  - hostname: "s3.lag0.com.br"      # http
  - hostname: "git-ssh.lag0.com.br" # ssh://forgejo-release-ssh.forgejo.svc.cluster.local:22
  - hostname: "*.lag0.com.br"       # http://istio-gateway...
  - service: http_status:404
```

Forgejo SSH uses the last route: `git-ssh.lag0.com.br` is a proxied CNAME to `cf.lag0.com.br` and
clients reach it with `cloudflared access ssh --hostname git-ssh.lag0.com.br` in `ProxyCommand`
(`~/.ssh/config` maps `git.lag0.com.br` to it, so the clone URLs Forgejo prints keep working). No
Access application is required for this route; SSH auth stays with the Forgejo key. Quick check that
the route is really the one answering: `ssh -T git@git-ssh.lag0.com.br` must print
`Hi there, <user>! You've successfully authenticated`; a `websocket: bad handshake` means the request
matched the wildcard instead.
