#!/bin/bash
# Vigia da borda de mail da ton-holanda (HAProxy -> Stalwart no overlay NetBird).
#
# Incidente que originou este script (10/dez/2026): o cliente NetBird da VPS perdeu
# o Signal, deixou de negociar a conexao com o peer stalwart-oci, a rota para
# 100.82.211.101 desapareceu e o HAProxy passou a aceitar e fechar conexoes com
# 0 bytes. Sintoma no browser: TLS "unexpected eof" e webmail em branco.
#
# O que faz: testa a borda de verdade (handshake TLS com SNI em loopback, banner
# SMTP e alcance do peer). Se o peer caiu, reinicia o NetBird e testa de novo.
# Avisa no Matrix quando recupera sozinho e quando NAO recupera (com throttle).
# Publica metricas para o node_exporter (textfile) e para o Grafana.
set -uo pipefail

# O IP do peer do Stalwart NAO e fixo: quando o pod troca de no, o NetBird cria uma
# identidade nova e outro IP. Fonte de verdade = o backend que o HAProxy usa hoje.
PEER_IP=${PEER_IP:-$(awk '/^[[:space:]]*server stalwart /{split($3,a,":"); print a[1]; exit}' /etc/haproxy/haproxy.cfg 2>/dev/null)}
SNI=${SNI:-mail.lag0.com.br}
STATE_DIR=/var/lib/ton-mailwatch
STATE_FILE=$STATE_DIR/state
LOG=/var/log/ton-mailwatch.log
METRICS=/var/lib/node_exporter/ton_mailwatch.prom
NOTIFY=/usr/local/sbin/ton-notify-matrix.sh
ALERT_COOLDOWN=${ALERT_COOLDOWN:-1800}   # nao repete o mesmo alerta antes disso
RESTART_GUARD=${RESTART_GUARD:-600}      # no maximo um restart de netbird a cada 10 min

mkdir -p "$STATE_DIR" "$(dirname "$METRICS")"
touch "$LOG"

log() { echo "$(date -Is) $*" >> "$LOG"; }

probe_tls() {
    timeout 15 openssl s_client -connect 127.0.0.1:443 -servername "$SNI" </dev/null 2>/dev/null \
        | grep -q -- "BEGIN CERTIFICATE"
}

probe_imaps() {
    timeout 15 openssl s_client -connect 127.0.0.1:993 -servername "$SNI" </dev/null 2>/dev/null \
        | grep -q -- "BEGIN CERTIFICATE"
}

probe_smtp() {
    { printf 'QUIT\r\n'; sleep 1; } | timeout 10 nc 127.0.0.1 25 2>/dev/null | grep -q '^220'
}

peer_ok() {
    timeout 6 nc -z "$PEER_IP" 443 >/dev/null 2>&1
}

signal_ok() {
    netbird status 2>/dev/null | grep -q '^Signal: Connected'
}

state_get() { [ -r "$STATE_FILE" ] && grep -E "^$1=" "$STATE_FILE" | cut -d= -f2- || true; }
state_set() {
    local tmp; tmp=$(mktemp)
    [ -r "$STATE_FILE" ] && grep -vE "^$1=" "$STATE_FILE" > "$tmp" 2>/dev/null
    echo "$1=$2" >> "$tmp"
    mv "$tmp" "$STATE_FILE"
}
now=$(date +%s)

# ---- testes ----
tls_ok=0; smtp_ok=0; imaps_ok=0
probe_tls   && tls_ok=1
probe_smtp  && smtp_ok=1
probe_imaps && imaps_ok=1
peer_ok     && peer=1 || peer=0
signal_ok   && sig=1 || sig=0

healed=0
if [ "$tls_ok" = 0 ] && [ "$peer" = 0 ]; then
    last_restart=$(state_get last_restart || echo 0); last_restart=${last_restart:-0}
    if [ $((now - last_restart)) -ge "$RESTART_GUARD" ]; then
        log "peer $PEER_IP inalcancavel (signal=$sig) — reiniciando netbird"
        systemctl restart netbird
        state_set last_restart "$now"
        sleep 20
        tls_ok=0; smtp_ok=0; imaps_ok=0; peer=0; sig=0
        probe_tls   && tls_ok=1
        probe_smtp  && smtp_ok=1
        probe_imaps && imaps_ok=1
        peer_ok     && peer=1
        signal_ok   && sig=1
        healed=1
        log "apos restart: tls=$tls_ok smtp=$smtp_ok imaps=$imaps_ok peer=$peer signal=$sig"
    else
        log "peer fora, mas restart recente ($((now - last_restart))s) — sem acao"
    fi
fi

# Considera a borda saudavel quando o HTTPS (caminho do webmail/JMAP) e o SMTP respondem.
if [ "$tls_ok" = 1 ] && [ "$smtp_ok" = 1 ]; then
    health=1
else
    health=0
fi

# ---- notificacao ----
prev=$(state_get ok)          # 1/0 do ciclo anterior
prev=${prev:-1}
last_alert=$(state_get last_alert || echo 0); last_alert=${last_alert:-0}
already=$(state_get alerted_down || echo 0); already=${already:-0}

if [ "$health" = 1 ]; then
    if [ "$healed" = 1 ] && [ $((now - last_alert)) -ge 3600 ]; then
        msg="🔧 borda de mail: NetBird da ton-holanda tinha perdido o peer ${PEER_IP}; reiniciei e voltou (tls=$tls_ok smtp=$smtp_ok imaps=$imaps_ok signal=$sig). Nenhuma acao sua necessaria."
        "$NOTIFY" "$msg" || log "falha ao notificar matrix"
        state_set last_alert "$now"
        log "$msg"
    elif [ "$prev" = 0 ]; then
        if [ "$already" = 1 ]; then
            if [ "$healed" = 1 ]; then how="auto-heal netbird"; else how="sem reinicio"; fi
            msg="✅ mail.lag0.com.br recuperado ($how tls=$tls_ok smtp=$smtp_ok imaps=$imaps_ok peer=$peer signal=$sig)"
        else
            msg="✅ borda de mail da ton-holanda voltou (tls=$tls_ok smtp=$smtp_ok imaps=$imaps_ok peer=$peer signal=$sig)"
        fi
        "$NOTIFY" "$msg" || log "falha ao notificar matrix"
        log "$msg"
    fi
    state_set alerted_down 0
elif [ "$health" = 0 ]; then
    if [ $((now - last_alert)) -ge "$ALERT_COOLDOWN" ]; then
        msg="🚨 borda de mail FORA — mail.lag0.com.br nao responde do ton-holanda (tls=$tls_ok smtp=$smtp_ok imaps=$imaps_ok peer=$peer signal=$sig, auto-heal=$healed). Webmail e clientes IMAP caem junto."
        "$NOTIFY" "$msg" || log "falha ao notificar matrix"
        state_set last_alert "$now"
        state_set alerted_down 1
        log "$msg"
    else
        log "ainda fora, alerta suprimido ($((now - last_alert))s < ${ALERT_COOLDOWN}s)"
    fi
fi
state_set ok "$health"

# ---- metricas para o Prometheus (node_exporter textfile) ----
tmpm=$(mktemp)
{
    echo "# HELP ton_mail_edge_ok 1 = HTTPS e SMTP da borda de mail respondem"
    echo "# TYPE ton_mail_edge_ok gauge"
    echo "ton_mail_edge_ok $health"
    echo "# HELP ton_mail_edge_https_ok 1 = handshake TLS do mail.lag0.com.br via HAProxy OK"
    echo "# TYPE ton_mail_edge_https_ok gauge"
    echo "ton_mail_edge_https_ok $tls_ok"
    echo "# HELP ton_mail_edge_smtp_ok 1 = banner SMTP 220 na borda"
    echo "# TYPE ton_mail_edge_smtp_ok gauge"
    echo "ton_mail_edge_smtp_ok $smtp_ok"
    echo "# HELP ton_mail_edge_imaps_ok 1 = handshake TLS do 993 na borda"
    echo "# TYPE ton_mail_edge_imaps_ok gauge"
    echo "ton_mail_edge_imaps_ok $imaps_ok"
    echo "# HELP ton_mail_edge_peer_ok 1 = peer stalwart-oci alcancavel pelo overlay"
    echo "# TYPE ton_mail_edge_peer_ok gauge"
    echo "ton_mail_edge_peer_ok $peer"
    echo "# HELP ton_mail_edge_netbird_signal_ok 1 = cliente NetBird com Signal conectado"
    echo "# TYPE ton_mail_edge_netbird_signal_ok gauge"
    echo "ton_mail_edge_netbird_signal_ok $sig"
    echo "# HELP ton_mail_edge_healed_total restarts de NetBird feitos pelo vigia"
    echo "# TYPE ton_mail_edge_healed_total counter"
    prevh=$(state_get healed_total || echo 0); prevh=${prevh:-0}
    if [ "$healed" = 1 ]; then prevh=$((prevh + 1)); state_set healed_total "$prevh"; fi
    echo "ton_mail_edge_healed_total $prevh"
    echo "# HELP ton_mail_edge_check_timestamp_seconds hora da ultima verificacao"
    echo "# TYPE ton_mail_edge_check_timestamp_seconds gauge"
    echo "ton_mail_edge_check_timestamp_seconds $now"
} > "$tmpm"
chmod 644 "$tmpm"
mv "$tmpm" "$METRICS"

log "check ok tls=$tls_ok smtp=$smtp_ok imaps=$imaps_ok peer=$peer signal=$sig healed=$healed"
exit 0
