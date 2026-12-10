# mail.lag0.com.br — Stalwart na OCI (24/7)

O Stalwart roda **no cluster OKE** (`oci-lag0`) porque a casa pode cair; a borda continua
na VPS `ton-holanda`, que é o único ponto com a porta 25 de entrada liberada.

```
                 MX (25) / 443 / 465 / 587 / 993
internet ────────────────────────────────────────► ton-holanda (88.216.187.80)
                  HAProxy, send-proxy-v2                  │
                                                          │ WireGuard (NetBird, 100.82.0.0/16)
                                                          ▼
                                          pow/stalwart-0  100.82.160.103  (OCI)
                                            listener https/smtp/imaps... com PROXY v2
                                            DataStore RocksDB em /var/lib/stalwart (PVC nfs-csi)
relay de saída: direto para o MX do destinatário (egress 25 do OKE é liberado)
```

## O que depende de quê

- **Entrada**: `ton-holanda:25` é o MX. Sem PROXY protocol em todos os backends/listeners
  o Stalwart vê o IP do edge, bane por scan e derruba o HTTPS (ver `mail/README.md`).
- **NetBird é obrigatório**: o edge alcança o pod pelo overlay (`vps-istio` → grupo
  `mail-edge`). A identidade do peer está em PVC (`stalwart-netbird`), então reiniciar
  o pod **mantém** o IP (`100.82.160.103`). Se um dia o PVC for recriado, o peer é novo
  e o IP muda: o HAProxy da ton-holanda e o `socat` do `mail-gw` precisam acompanhar
  (procedimento no README da ton-holanda).
- **SSO**: Directory `Oidc` para `id.lag0.com.br` (Pocket ID). Se o Pocket ID (na casa)
  cair, o login da WebUI e do IMAP/SMTP caem junto.
- **Storage**: dois PVCs `nfs-csi` no ns `mail` — `stalwart-data` (DataStore + logs,
  montado com `subPath: data` e `subPath: logs`) e `stalwart-netbird` (identidade do
  peer). O volume do NFS é o `nfs/nfs-pvc` (block volume `oci-bv` de 100 Gi que já
  existia na casa do NFS), então os dados **não vivem no nó**: sobrevivem a upgrade
  de node pool. Era `hostPath` até 10/dez/2026, quando o nó foi substituído e levou
  o DataStore junto.
- **RocksDB sobre NFS**: um único escritor (o pod do Stalwart), NFSv4.1 com locks —
  funciona, mas é mais frágil que disco local em queda abrupta. O backup de 6 h no
  rustfs continua sendo a rede de segurança; se aparecer corrupção, o caminho é
  exportar/importar pelo próprio binário (`stalwart -e/-i`) ou trocar o DataStore.
- **`hostAliases` para `id.lag0.com.br` → `192.168.88.190`**: com o DNS público o pod
  pega o Cloudflare e o diretório OIDC não inicializa (`Store not configured`), e aí
  o login do webmail/IMAP morre. O VIP interno é alcançado pelo overlay.

## Backup

`backup.yaml` — CronJob a cada 6h (ns `mail`, OCI):

1. `tar czf` do DataStore montado de `/var/lib/stalwart` (hostPath, readOnly).
2. Upload para `s3://backups/mail/stalwart-<ts>.tgz` no **rustfs da casa**.

O rustfs só responde no VIP do istio (`192.168.88.190`), alcançável pelo overlay
NetBird: policy `mail-backup-rustfs` (grupo `mail-edge` → host `istio-vip`, porta 443)
+ `hostAliases` de `s3.lag0.com.br` para o VIP no pod.

O Job precisa do **sidecar netbird** (senão não tem a rota) e o sidecar sai quando o
container de backup toca `/shared/done` — sem isso o Job nunca completa e o
`concurrencyPolicy: Forbid` trava todas as execuções seguintes.
Peer efêmero via setup key `mail-backup-ephemeral` (auto-expira, não polui o overlay).

Restaurar: `aws s3 cp s3://backups/mail/stalwart-<ts>.tgz` e `tar xzf` no hostPath.

## Limitações conhecidas

- **PTR (rDNS) não é configurável**: o IP de saída do cluster pertence a um NAT Gateway
  da OCI e a API recusa (`Cannot update public IP assigned to an entity of type
  NAT_GATEWAY`). O SPF já autoriza `ip4:129.148.42.122`. Sem PTR, Gmail/Outlook podem
  classificar como spam; o caminho correto é um smarthost com PTR próprio.
- **Backup para o rustfs ainda não está ativo**: o backup roda local
  (`/var/backups/stalwart`, 6/6h, retenção de 7 dias). O rustfs só é alcançável pela
  LAN da casa, a rota de subnet não é instalada no peer do overlay, e a publicação via
  túnel exige permissão de Zero Trust no token do Cloudflare.

## Backup

`backup.yaml` — CronJob a cada 6h: `tar czf` do DataStore com retenção de 28 cópias.
Para restaurar: `tar xzf` no hostPath e reiniciar o StatefulSet.

## DR (volta para a casa)

O StatefulSet em `mail/` (ton-cluster) ficou em `replicas: 0` com o DataStore antigo.
Para voltar: exportar o DataStore da OCI (tar), aplicar no PVC `data-stalwart-0`,
`scale --replicas=1` e apontar o HAProxy de volta para o peer da casa.

## Manifests

- `namespace.yaml`, `configmap.yaml`, `service.yaml`, `statefulset.yaml`, `backup.yaml`
- `kustomization.yaml` (aplicar com `kubectl --context oci-lag0 apply -k mail-oci/`)
- Segredos vivem fora do repo: `netbird-setup` (setup key com auto_group `mail-edge`).
