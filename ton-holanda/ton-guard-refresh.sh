#!/usr/bin/env bash
# Mantem atualizado o IP publico da casa no allowlist do node_exporter.
#
# O link residencial troca de IP. Em 10/dez/2026 o valor cravado no nft
# (189.6.244.241) ficou velho, o Prometheus passou a levar timeout e o painel
# "lag0-holanda" simplesmente parou — sem nenhum alerta.
#
# Fonte do dado: o proprio NetBird. Cada peer de casa aparece no
# `netbird status --detail` com seu endpoint publico observado; o mais
# frequente e o IP do link da casa (todos os peers de casa saem pelo mesmo
# NAT). Nao depende de servico externo nem de IP fixo. Se nada qualificar,
# mantem o allowlist atual — nunca abre para o mundo.
set -uo pipefail

TRUSTED_FILE=/etc/ton-guard-trusted.conf
LOG=/var/log/ton-guard.log

self_ip=$(curl -sS --max-time 8 https://cloudflare.com/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p' | head -1)

candidates=$(netbird status --detail 2>/dev/null \
    | grep -oE 'ICE candidate endpoints \(Local/Remote\): [^/]*/[^ ]+' \
    | sed 's|.*/||; s|:[0-9]*$||' \
    | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' \
    | grep -vE '^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9])\.)' \
    | grep -vxF "${self_ip:-0.0.0.0}" \
    | sort | uniq -c | sort -rn)

ip=$(echo "$candidates" | awk 'NR==1 && $1>=2 {print $2}')
seen=$(echo "$candidates" | awk 'NR==1 {print $1}')

if [[ ! $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    echo "$(date -Is) refresh: endpoint da casa nao identificado (melhor candidato: $(echo "$candidates" | head -1)); mantendo $(head -1 "$TRUSTED_FILE" 2>/dev/null)" >> "$LOG"
    exit 0
fi

old=$(head -1 "$TRUSTED_FILE" 2>/dev/null || true)
if [[ "$ip" == "$old" ]]; then
    exit 0
fi

tmp=$(mktemp)
printf '%s\n' "$ip" > "$tmp"
tail -n +2 "$TRUSTED_FILE" 2>/dev/null >> "$tmp" || true
install -m 0644 "$tmp" "$TRUSTED_FILE"
rm -f "$tmp"
echo "$(date -Is) refresh: IP da casa $old -> $ip (visto por $seen peers no NetBird)" >> "$LOG"
/usr/local/bin/ton-guard.sh
