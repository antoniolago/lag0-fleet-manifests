# Monitoração da VPS ton-holanda

A ton-holanda (`88.216.187.80`, NetBird `100.82.78.56`) é **exit node do NetBird** e
borda de mail (haproxy 25/465/587/993/443 → Stalwart no OKE). O plano do provedor tem
cota de tráfego, então precisamos saber **quanto** já foi e **quem** consumiu.

## O que roda na VPS

| Componente | Papel |
|---|---|
| `prometheus-node-exporter` | expõe `:9100` com apenas os coletores `netdev` + `textfile` (~14 KB por raspagem, sem métricas de Go/runtime) |
| `ton-traffic-exporter.timer` | a cada 30 s escreve `/var/lib/node_exporter/ton_traffic.prom` |
| `vnstat` | acumulado diário/mensal do `eth0` em SQLite (imune a reboot e à retenção do Prometheus) |
| `ton-guard.service` | tabela nft `inet ton_guard` que libera `:9100` só para a rede de casa e o CGNAT do NetBird |
| `ton-guard-refresh.timer` | a cada 5 min reescreve `/etc/ton-guard-trusted.conf` com o IP público da casa e recarrega o `ton_guard` |
| `ton-mailwatch.timer` | a cada 2 min testa a borda de mail (TLS 443/993, SMTP 25, peer do Stalwart) e reinicia o NetBird se o peer cair |
| TLS autoassinado | `/etc/prometheus-node-exporter/{server.crt,server.key}`; o Prometheus raspa com `insecure_skip_verify` |

### Métricas publicadas (`ton_holanda_*`)

- `peer_rx_bytes{peer,ip}` / `peer_tx_bytes{peer,ip}` — contadores do WireGuard do kernel por peer.
  `tx` = o que a VPS **entregou** ao peer (download dele pelo exit node); `rx` = o que ele **enviou**.
- `peer_info{peer,ip,state,connection}` — metadados (estado e caminho P2P/relay), separados dos
  contadores de propósito: labels voláteis dentro de um contador criam séries novas a cada
  reconexão e zeram o `increase()`.
- `traffic_month_*`, `traffic_day_*`, `traffic_history_bytes{date,direction}`, `traffic_total_*` — vnstat.
- `iface_since_boot_bytes{direction}` — `/proc/net/dev` do `eth0` (conferência contra o painel do provedor).
- `quota_bytes`, `peers_active`, `month_info`, `exporter_last_run_seconds`.

## Como (re)instalar

```bash
scp -r . root@88.216.187.80:/tmp/tonmon
ssh root@88.216.187.80 'bash /tmp/tonmon/setup.sh'
```

O script é idempotente. Ele **não** sobrescreve `/etc/ton-traffic.conf` se já existir.

## Cota

```bash
# na VPS: valor em bytes (ex.: 50 GiB = 53687091200)
sed -i 's/^TON_QUOTA_BYTES=.*/TON_QUOTA_BYTES=53687091200/' /etc/ton-traffic.conf
systemctl start ton-traffic-exporter.service
```

Sem `TON_QUOTA_BYTES`, o dashboard usa a variável `quota_gb` (padrão 1000 GB).

## Allowlist do `:9100`

O set `trusted` da tabela `inet ton_guard` **não tem IP cravado**: ele é gerado por
`/usr/local/bin/ton-guard.sh` a partir de `/etc/ton-guard-trusted.conf`, e o
`ton-guard-refresh.timer` (5 min) mantém esse arquivo com o IP público atual da casa.
O IP é descoberto pelo próprio NetBird — o endpoint público mais frequente entre os peers
de casa em `netbird status --detail` (sem depender de serviço externo nem de IP fixo).
Se nenhum candidato qualificar, o arquivo **não** é alterado: nunca abre para o mundo.
O CGNAT do NetBird (`100.82.0.0/16`) continua liberado para diagnóstico pelo túnel.

Motivo: em 10/dez/2026 o link da casa trocou de IP (`189.6.244.241` → `189.6.240.221`) e,
como o valor estava cravado no nft, o Prometheus levou timeout por horas (`up{job="ton-holanda"}=0`)
sem ninguém perceber — o painel apenas "parou".

## Vigia da borda de mail (`ton-mailwatch.timer`)

O HAProxy daqui é a borda de `mail.lag0.com.br` (25/465/587/993/443 → Stalwart no OKE, via
overlay NetBird). Em 10/dez/2026 o cliente NetBird desta VPS perdeu o **Signal**, deixou de
renegociar a conexão com o peer `stalwart-oci` e a rota ao peer desapareceu:
o HAProxy aceitava a conexão e fechava com **0 bytes**, então o browser via
`TLS: unexpected eof` e o webmail (Bulwark) ficava em branco — sem erro em lugar nenhum.

O vigia roda a cada 2 min e publica `ton_mail_edge_*` para o Prometheus:

| métrica | o que prova |
|---|---|
| `https_ok` | handshake TLS em loopback com SNI `mail.lag0.com.br` (HAProxy → Stalwart) |
| `smtp_ok` | banner `220` no `:25` (recebimento de e-mail) |
| `imaps_ok` | handshake TLS no `:993` (clientes de e-mail) |
| `peer_ok` | IP do backend `server stalwart` do `haproxy.cfg` alcançável pelo overlay |
| `netbird_signal_ok` | cliente NetBird com Signal conectado |
| `healed_total` | quantos restarts de NetBird o vigia já fez |
| `ok` | borda saudável (HTTPS **e** SMTP) |

Comportamento: se o peer sumir, reinicia o `netbird` (no máximo 1× a cada 10 min), re-testa
e avisa na sala **Alertas infra** do Matrix — `🔧` quando recupera sozinho, `🚨` quando não
recupera (throttle de 30 min), `✅` quando volta.

O token do notificador fica em `/etc/ton-matrix/token` (root, 600) — não está no repo.
Sem esse arquivo o vigia continua testando, mas não avisa.

```bash
# estado atual
systemctl list-timers ton-mailwatch.timer
tail -5 /var/log/ton-mailwatch.log
cat /var/lib/node_exporter/ton_mailwatch.prom

# prova de ponta a ponta (derruba e vê o vigia agir)
systemctl stop netbird && systemctl start ton-mailwatch.service
tail -3 /var/log/ton-mailwatch.log    # "reiniciando netbird" → "apos restart: tls=1 ..."
```

### Quando o peer do Stalwart troca de IP

A identidade NetBird do Stalwart vive em `hostPath` (`/var/lib/netbird`) no nó do OCI: se
o pod muda de nó — upgrade do node pool, despejo, recriação — o peer é **novo** e recebe
outro IP. Em 10/dez/2026 isso aconteceu (`100.82.211.101` → `100.82.160.103`) e o mail
ficou fora até alguém apontar o HAProxy para o IP certo.

```bash
# 1. IP atual do peer (do pod do mail, cluster oci-lag0)
kubectl --context oci-lag0 -n mail exec stalwart-0 -c netbird -- netbird status | grep "NetBird IP"
# 2. borda: trocar o backend e recarregar
ssh root@88.216.187.80 'sed -i "s|\(server stalwart \).*:\\([0-9]*\) send-proxy-v2|\1<NOVO-IP>:\2 send-proxy-v2|" \
  /etc/haproxy/haproxy.cfg && haproxy -c -f /etc/haproxy/haproxy.cfg && systemctl reload haproxy'
# 3. caminho do pod (admin/connector/caldav): socat do mail-gw, no repo webmail-ton/mail-gw/deployment.yaml
kubectl patch deploy mail-gw -n mail-gw --type=json \
  -p='[{"op":"replace","path":"/spec/template/spec/containers/1/args/1","value":"TCP:<NOVO-IP>:443,nodelay"}]'
# 4. prove
curl -sS -o /dev/null -w '%{http_code}\n' https://mail.lag0.com.br/jmap/session   # 200
```

O vigia (`ton-mailwatch`) lê o IP direto do `haproxy.cfg`, então ele nunca fica testando um
endereço morto. O fix estrutural é tirar `/var/lib/netbird` do `hostPath` (PVC `oci-bv`) para
o peer sobreviver à troca de nó — enquanto for hostPath, esta seção é obrigatória.

## Lado Prometheus/Grafana (neste repo)

- `kube-prometheus-stack-ton/helm.yaml` → job `ton-holanda` (`scheme: https`, `scrape_interval: 120s`).
  O intervalo é 2 min de propósito: cada raspagem custa ~14 KB de **egress** da própria VPS.
- `kube-prometheus-stack-ton/gen_dashboards.py` → dashboard `lag0-holanda`
  ("VPS ton-holanda · Tráfego, Cota & Quem Usou"), provisionado pelo ConfigMap `lag0-dashboards`.
  A seção **Borda de mail** mostra `ton_mail_edge_*` (HTTPS, SMTP, IMAPS, peer, Signal, auto-heals).

Depois de mexer no dashboard: `python3 gen_dashboards.py` e `kubectl apply -k kube-prometheus-stack-ton`.

## Limites honestos

- O `eth0` mistura exit node + proxy de mail + SSH. A separação sai da comparação entre
  `wt0` (túnel) e `eth0`: a diferença é tráfego que não é exit node.
- Se o `netbird` reiniciar, os contadores do WireGuard voltam a zero; o histórico diário do
  vnstat continua válido.
- O vnstat passou a contar na instalação — o que veio antes só existe nos contadores do `/proc/net/dev`
  (que zeram em reboot) e no painel do provedor.
