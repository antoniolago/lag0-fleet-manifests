#!/bin/bash
# Publica uma mensagem na sala "Alertas infra" do Matrix como @ton-nas.
# Uso:  echo "texto" | ton-notify-matrix.sh
#       ton-notify-matrix.sh "texto"
set -uo pipefail

ROOM_ENC='%21tuhpsDXqMWOBFarkPq%3Amatrix.lag0.com.br'
HS='https://matrix.lag0.com.br'
TOKEN_FILE='/etc/ton-matrix/token'
LOG='/var/log/ton-matrix-notify.log'

if [ ! -r "$TOKEN_FILE" ]; then
    echo "$(date -Is) ERRO token ausente em $TOKEN_FILE" >> "$LOG"
    exit 0
fi
TOKEN=$(tr -d '\n' < "$TOKEN_FILE")

if [ $# -gt 0 ]; then
    MSG="$*"
else
    MSG=$(cat)
fi

if [ -z "${MSG//[[:space:]]/}" ]; then
    exit 0
fi

PAYLOAD=$(MSG="$MSG" python3 -c 'import json,os;print(json.dumps({"msgtype":"m.text","body":os.environ["MSG"]}))')

CODE=$(curl -sS -m 20 -o /dev/null -w '%{http_code}' \
    -X PUT \
    -H "Authorization: Bearer $TOKEN" \
    -H "User-Agent: ton-holanda-notifier/1.0" \
    -H "Content-Type: application/json" \
    --data-binary "$PAYLOAD" \
    "${HS}/_matrix/client/v3/rooms/${ROOM_ENC}/send/m.room.message/ton$(date +%s%N)")

echo "$(date -Is) http=$CODE msg=$(printf '%s' "$MSG" | head -c 80 | tr '\n' ' ')" >> "$LOG"

if [ "$CODE" != "200" ]; then
    echo "$(date -Is) ERRO http=$CODE" >> "$LOG"
fi
exit 0
