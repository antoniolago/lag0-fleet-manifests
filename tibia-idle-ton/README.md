# tibia-idle (ton-cluster)

Servidor idle do Tibia Idle — API FastAPI + SQLite, imagem `git.lag0.com.br/antoniolago/tibia-idle:<tag>`.

- Código/imagem: repo privado `antoniolago/tibia-idle` no Forgejo; imagem buildada com podman e
  enviada ao registry do próprio Forgejo.
- Host LAN: `https://tibia.lag0.com.br` (istio `lag0-gateway` → VIP `192.168.88.190`; registro DNS
  estático no MikroTik, ver `netbird-internal-dns/`).
- Endpoints: `/healthz`, `POST /session`, `GET /session/{id}`, `POST /session/{id}/tick`,
  `POST /session/{id}/claim-offline`, `WS /ws/{id}`.

## Dependência fora do git (repo é PÚBLICO — nenhum segredo aqui)

`imagePullSecrets: tibia-idle-registry` precisa existir no namespace `tibia-idle`. Criar com:

```bash
kubectl create secret docker-registry tibia-idle-registry -n tibia-idle \
  --docker-server=git.lag0.com.br --docker-username=<usuario> \
  --docker-password=<token PAT do forgejo>
```

O PAT também dá push de imagem via `podman login git.lag0.com.br`.

## Flux

Registrado em `lag0-fleet-infra-ton/cluster/tibia-idle/kustomization-production.yaml`
(path `./tibia-idle-ton`, source `lag0-fleet-manifests-git`).
