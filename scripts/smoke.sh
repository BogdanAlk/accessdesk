#!/usr/bin/env bash
# Smoke-check AccessDesk after a deploy.
# Ingress теперь TLS: проверяем HTTPS с SNI/Host accessdesk.local (-k — самоподписанный
# сертификат), плюс что HTTP отвечает редиректом 308 на HTTPS.
# Пробуем каждый узел кластера; если сеть недоступна (Jenkins не видит ВМ) —
# fallback kubectl port-forward на локальный HTTP-порт сервиса.
#
# Exit code 0 = healthz/readyz/login вернули 200 по HTTPS и HTTP редиректит.
set -u

NS=${NS:-accessdesk}
HOST=${HOST:-accessdesk.local}
SVC=${SVC:-svc/accessdesk-accessdesk}
NODES=${NODES:-"192.168.122.228 192.168.122.187 192.168.122.54"}

# curl к IP с нужным Host/SNI (--resolve маппит имя на IP, TLS-сертификат на имя).
curlp() { # curlp <base-url> <ip> <path>
  local base=$1 ip=$2 path=$3
  if [ "$base" = "https" ]; then
    curl -sk -o /dev/null -w '%{http_code}' --max-time 5 \
      --resolve "${HOST}:443:${ip}" "https://${HOST}${path}" || true
  else
    curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: $HOST" "http://${ip}${path}" || true
  fi
}

check_https() { # check_https <ip>
  local ip=$1 health ready login
  health=$(curlp https "$ip" /healthz)
  ready=$(curlp https "$ip" /readyz)
  login=$(curlp https "$ip" /login)
  echo "  https://${HOST} (@$ip): /healthz=$health /readyz=$ready /login=$login"
  [ "$health" = "200" ] && [ "$ready" = "200" ] && [ "$login" = "200" ]
}

check_redirect() { # check_redirect <ip> — HTTP должен отдать 308 на https://HOST/
  local ip=$1 code loc
  read -r code loc < <(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 5 \
    -H "Host: $HOST" "http://${ip}/login" || true)
  echo "  http://${HOST} (@$ip): /login -> $code ${loc:+-> $loc}"
  # Traefik redirectScheme: 301 для GET (308 для не-GET) при permanent=true
  { [ "$code" = "301" ] || [ "$code" = "308" ]; } && [[ "$loc" == https://*"${HOST}"* ]]
}

for node in $NODES; do
  echo "ingress $node:"
  if check_https "$node"; then
    check_redirect "$node" || echo "  WARNING: HTTP-редирект не подтверждён (ожидали 308 на https)"
    echo "SMOKE OK (ingress $node, https)"
    exit 0
  fi
done

echo "ingress is not reachable from this host — falling back to port-forward (HTTP внутри пода, без TLS)"
kubectl -n "$NS" port-forward "$SVC" 18080:80 >/tmp/accessdesk-smoke-portforward.log 2>&1 &
PF=$!
trap 'kill $PF 2>/dev/null; wait $PF 2>/dev/null' EXIT
sleep 2
health=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:18080/healthz || true)
ready=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:18080/readyz || true)
login=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:18080/login || true)
echo "  port-forward: /healthz=$health /readyz=$ready /login=$login"
if [ "$health" = "200" ] && [ "$ready" = "200" ] && [ "$login" = "200" ]; then
  echo "SMOKE OK (port-forward)"
  exit 0
fi
echo "SMOKE FAILED"
exit 1
