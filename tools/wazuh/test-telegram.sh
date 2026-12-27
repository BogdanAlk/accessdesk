#!/usr/bin/env bash
# Проверка Telegram из контейнера wazuh.manager (getMe) с прокси из .env.
# Токен берётся из ~/wazuh-docker/single-node/.env и в вывод НЕ печатается.
#
# Использование:
#   bash tools/wazuh/test-telegram.sh          # прокси из .env
#   bash tools/wazuh/test-telegram.sh 7897     # попробовать другой порт Koala Clash
#                                              # (хост — шлюз WSL по умолчанию)
set -euo pipefail
WAZUH_DIR="${WAZUH_DIR:-$HOME/wazuh-docker/single-node}"
ENV_FILE="$WAZUH_DIR/.env"
MAN=$(docker ps -qf name=wazuh.manager)
[ -n "$MAN" ] || { echo "wazuh.manager не запущен"; exit 1; }
[ -f "$ENV_FILE" ] || { echo "Нет $ENV_FILE — сначала bash tools/wazuh/alerting-env.sh"; exit 1; }
set -a; . "$ENV_FILE"; set +a
if [ "${1:-}" != "" ]; then
  PROXY="http://$(ip route show default | awk '{print $3; exit}'):$1"
else
  PROXY="${WAZUH_TG_PROXY:-}"
fi
# то, что реально видит контейнер:
docker exec "$MAN" sh -c 'env | grep "^WAZUH_TG_" | cut -d= -f1 | sort' | tr '\n' ' '; echo " <- переменные WAZUH_TG_* в контейнере"
echo "прокси для проверки: ${PROXY:-<пусто>}"

docker exec -i \
  -e WAZUH_TG_TOKEN="${WAZUH_TG_TOKEN:-}" \
  -e WAZUH_TG_PROXY="$PROXY" \
  "$MAN" /var/ossec/framework/python/bin/python3 - <<'PY' || true
import json, os, sys, urllib.request
tok = os.environ.get("WAZUH_TG_TOKEN", "")
proxy = os.environ.get("WAZUH_TG_PROXY", "")
print("  токен в контейнере:", "есть" if tok else "НЕТ")
if not tok:
    sys.exit(0)
opener = urllib.request.build_opener(urllib.request.ProxyHandler({"https": proxy, "http": proxy})) if proxy else urllib.request.build_opener()
try:
    with opener.open("https://api.telegram.org/bot" + tok + "/getMe", timeout=20) as r:
        d = json.loads(r.read().decode())
    print("  Telegram getMe через прокси:", ("OK @" + d["result"]["username"]) if d.get("ok") else d)
except Exception as exc:
    print("  Telegram из контейнера недоступен:", type(exc).__name__, str(exc)[:160])
PY

echo
echo "Проверка прокси из WSL по портам 7890/7891/7897/7898/7899:"
GW=$(ip route show default | awk '{print $3; exit}')
for P in 7890 7891 7897 7898 7899; do
  CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 -x "http://${GW}:${P}" https://api.telegram.org/ || true)
  echo "  ${GW}:${P} -> HTTP ${CODE:-000}"
done
