#!/usr/bin/env bash
# Aplica o allowlist do node_exporter (tabela nft ton_guard) a partir de
# /etc/ton-guard-trusted.conf — uma linha por IP/prefixo liberado.
# O primeiro endereco e o IP publico da casa, mantido atualizado pelo
# ton-guard-refresh.timer (o link residencial tem IP dinamico; um valor
# cravado no firewall deixou o Grafana cego quando o IP mudou).
set -euo pipefail

TRUSTED_FILE=/etc/ton-guard-trusted.conf
TABLE=ton_guard

mapfile -t ips < <(grep -hoE '^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$' "$TRUSTED_FILE" 2>/dev/null || true)
if [[ ${#ips[@]} -eq 0 ]]; then
  echo "ton-guard: nenhum IP valido em $TRUSTED_FILE; mantendo a tabela atual" >&2
  exit 0
fi
elements=$(printf '%s, ' "${ips[@]}"); elements=${elements%, }

tmp=$(mktemp)
cat > "$tmp" <<EOF
table inet $TABLE {
	set trusted {
		type ipv4_addr
		flags interval
		elements = { $elements }
	}

	chain input {
		type filter hook input priority -10; policy accept;
		ip saddr 127.0.0.1 tcp dport 9100 accept
		ip saddr @trusted tcp dport 9100 accept
		ip saddr 100.82.0.0/16 tcp dport 9100 accept
		tcp dport 9100 drop
	}
}
EOF

if nft -c -f "$tmp" 2>/dev/null; then
  nft delete table inet $TABLE 2>/dev/null || true
  nft -f "$tmp"
  echo "$(date -Is) ton-guard aplicado: ${elements}" >> /var/log/ton-guard.log
else
  echo "ton-guard: tabela invalida, nada aplicado" >&2
  rm -f "$tmp"
  exit 1
fi
rm -f "$tmp"
