#!/usr/bin/env bash
# Самоподписанный TLS-сертификат для Ingress AccessDesk (accessdesk.local / SAN).
# Создаёт Secret accessdesk-tls в namespace accessdesk (идемпотентно).
# Сертификат в Git НЕ попадает (генерируется заново на хосте).
#
# Использование:  bash scripts/tls-cert.sh
# SAN: DNS:accessdesk.local, IP:192.168.122.228 (cp-01), IP:127.0.0.1.
# Проверка:  curl -kv --resolve accessdesk.local:443:192.168.122.228 https://accessdesk.local/login
set -euo pipefail
NS=${NS:-accessdesk}
SECRET=${SECRET:-accessdesk-tls}
HOST=${HOST:-accessdesk.local}
DAYS=${DAYS:-825}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days "$DAYS" \
  -keyout "$TMP/tls.key" -out "$TMP/tls.crt" \
  -subj "/CN=${HOST}" \
  -addext "subjectAltName=DNS:${HOST},IP:192.168.122.228,IP:127.0.0.1" \
  2>/dev/null

echo "=== Сертификат создан ==="
openssl x509 -in "$TMP/tls.crt" -noout -subject -enddate

echo
echo "=== Secret ${NS}/${SECRET} ==="
kubectl -n "$NS" create secret tls "$SECRET" --cert="$TMP/tls.crt" --key="$TMP/tls.key" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$NS" get secret "$SECRET"
echo
echo "Готово. Дальше: helm upgrade (или Jenkins job) применит Ingress с TLS;"
echo "проверка: curl -kv --resolve ${HOST}:443:192.168.122.228 https://${HOST}/login"
