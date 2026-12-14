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
                                            DataStore PostgreSQL (sts stalwart-postgres, PVC nfs-csi)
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
- **Storage**: o DataStore é **PostgreSQL** (`sts stalwart-postgres`, PVC `data-stalwart-postgres-0`
  de 20 Gi no `nfs-csi`) + dois PVCs antigos: `stalwart-data` (RocksDB legado em
  `subPath: data` — mantido só como rollback — e os logs em `subPath: logs`) e
  `stalwart-netbird` (identidade do peer). O volume do NFS é o `nfs/nfs-pvc` (block
  volume `oci-bv` de 100 Gi que já existia), então nada vive no nó. Era `hostPath`
  até 10/dez/2026, quando o nó foi substituído e levou o DataStore junto.
- **`hostAliases` para `id.lag0.com.br` → `192.168.88.190`**: com o DNS público o pod
  recebe o **AAAA do Cloudflare** e o pod **não tem rota IPv6** (`ip -6 route` vazio) —
  o `/.well-known/oauth-authorization-server` não completa, o `Directory/Oidc` não
  inicializa (`Directory is unavailable because it failed to initialize` →
  `Store not configured`) e o login do webmail/IMAP/SMTP morre. O VIP interno é
  alcançado pelo overlay (rota na tabela 7120 do netbird).

## DataStore: PostgreSQL (desde 10/dez/2026)

RocksDB exige um único processo com o diretório aberto e sobreviveu em NFS só porque
o servidor é um pod só; em queda abrupta o risco de recuperação é real. O PostgreSQL
tira o dado de dentro do binário: backup lógico, checksums, e caminho aberto para mais
de um nó de mail.

- `postgres.yaml` — `StatefulSet stalwart-postgres` (imagem `postgres:16-alpine`),
  PVC de 20 Gi em `volumeClaimTemplates`, `--data-checksums`, `fsync`/`full_page_writes`
  no default seguro (NFS não ordena flush como disco local).
- O pod roda como uid 70: o `nfs-csi` não aplica `fsGroup`, então um initContainer
  root acerta dono/modo do PGDATA antes de o servidor subir (`initdb` recusa 0777).
- Senha em `Secret stalwart-postgres`; o `config.json` referencia a env
  `STALWART_DB_PASSWORD` (`authSecret: EnvironmentVariable`) — nunca a senha no ConfigMap.
- `migration-to-postgres.yaml` — Job de uso único (`stalwart --export` no RocksDB
  parado + `stalwart --import` na config nova). Rodado em 10/dez/2026: 29 tabelas,
  contagens conferidas (`b=5038`, `g=2867`, `s=2860`). Fica no diretório como
  documentação executável, fora do `kustomization`.

**Rollback** (volta para RocksDB, se preciso): `kubectl -n mail patch cm stalwart-config`
voltando `config.json` para `{"@type":"RocksDb","path":"/var/lib/stalwart/"}` +
`kubectl -n mail scale sts stalwart --replicas=0/1`. O volume `stalwart-data` continua
montado e intacto — é o motivo de ele não ter sido apagado.

## Backup

`backup.yaml` — CronJob a cada 6h (ns `mail`, OCI):

1. `pg_dump --format=custom` do banco `stalwart` (consistente, restaurável em qualquer
   Postgres limpo, independente do layout do NFS).
2. Upload para `s3://backups/mail/pg/stalwart-<ts>.dump` no **rustfs da casa**;
   retenção das 28 cópias mais novas.

O rustfs só responde no VIP do istio (`192.168.88.190`), alcançável pelo overlay
NetBird: policy `mail-backup-rustfs` (grupo `mail-edge` → host `istio-vip`, porta 443)
+ `hostAliases` de `s3.lag0.com.br` para o VIP no pod.

O Job precisa do **sidecar netbird** (senão não tem a rota) e o sidecar sai quando o
container de backup toca `/shared/done` — sem isso o Job nunca completa e o
`concurrencyPolicy: Forbid` trava todas as execuções seguintes.
Peer efêmero via setup key `mail-backup-ephemeral` (auto-expira, não polui o overlay).

Restaurar (testado: 29 tabelas, contagens idênticas):
`aws s3 cp s3://backups/mail/pg/stalwart-<ts>.dump .` e
`pg_restore --no-owner -d <banco-novo> stalwart-<ts>.dump`.

## Limitações conhecidas

- **PTR (rDNS) não é configurável**: o IP de saída do cluster pertence a um NAT Gateway
  da OCI e a API recusa (`Cannot update public IP assigned to an entity of type
  NAT_GATEWAY`). O SPF já autoriza `ip4:129.148.42.122`. Sem PTR, Gmail/Outlook podem
  classificar como spam; o caminho correto é um smarthost com PTR próprio.
- **Postgres em NFS**: um único Postgres, sem réplica, com o PGDATA no `nfs-csi`.
  Serve e é consistente (checksums + dump), mas não é HA: se o `nfs-server` cair, o
  mail para junto. O próximo passo natural é o dado em `oci-bv` dedicado ou um
  Postgres gerenciado.

## DR (volta para a casa)

O StatefulSet em `mail/` (ton-cluster) ficou em `replicas: 0` com o DataStore antigo.
Para voltar: `pg_dump` do Postgres da OCI, restaurar num Postgres da casa, apontar o
`config.json` do `mail/` para ele, `scale --replicas=1` e apontar o HAProxy de volta
para o peer da casa.

## Manifests

- `namespace.yaml`, `configmap.yaml`, `service.yaml`, `pvc.yaml`, `postgres.yaml`,
  `statefulset.yaml`, `backup.yaml`, `migration-to-postgres.yaml`
- `kustomization.yaml` (aplicar com `kubectl --context oci-lag0 apply -k mail-oci/`)
- Segredos vivem fora do repo: `netbird-setup` (setup key com auto_group `mail-edge`),
  `netbird-backup-setup`, `rustfs-creds` e `stalwart-postgres`.

## Filtro Sieve `forward-trust` (banner de remetente no webmail)

O Bulwark decide o banner "Falha na verificação do remetente" **só** pelo header
`Authentication-Results` que o Stalwart carimba na entrega (função `d2` do bundle):
`dmarc=fail` ou DKIM/SPF não alinhados com o domínio do `From` ⇒ banner, mesmo quando
o remetente é legítimo. Forward do hotmail/outlook sempre cai nesse caso: o envelope
passa a ser do provedor que redireciona, a assinatura DKIM do remetente original quebra
no hop e o DMARC fica desalinhado — é o comportamento esperado de um redirect, não
falsificação.

Para os forwards que o dono faz para si mesmo, a conta `antonio@lag0.com.br` (id `b`)
tem um `SieveScript` ativo (`forward-trust`) que **descarta o `Authentication-Results`**
apenas quando o envelope vem de um dos endereços de forward **e** a mensagem traz o hop
`outbound.protection.outlook.com` no `Received`:

```
require ["editheader", "envelope"];

if allof(
    anyof(
        envelope :is "from" "antonio.lago.eu@hotmail.com",
        envelope :is "from" "antonio.clago@outlook.com"
    ),
    header :contains "Received" "outbound.protection.outlook.com"
) {
    deleteheader "Authentication-Results";
}
```

- O `X-Spam-Result` **fica**: scoring, spam e política continuam valendo; some só o
  veredito de remetente que o webmail usa para o banner.
- Mensagens já entregues mantêm o banner (o header está gravado no blob). Só as novas.
- Vive no DataStore, **não** no GitOps. Recriar: modo recovery (`STALWART_RECOVERY_MODE=1`
  + `STALWART_RECOVERY_ADMIN`), port-forward `svc/stalwart 8080`, `POST /jmap/upload/b`
  com o corpo e `SieveScript/set` (`accountId: b`, `isActive: true`, `blobId`) — o
  campo `content` é rejeitado, o script entra como blob.
- Desligar sem perder o texto: `SieveScript/set` com `isActive: false` no id do script.
- Novos forwards: acrescente o endereço no `anyof`.
