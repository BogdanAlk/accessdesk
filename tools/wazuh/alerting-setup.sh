#!/usr/bin/env bash
# Wazuh -> Telegram + своё правило эскалации FIM (rule 100300).
# Запуск на хосте WSL ИЗ КОРНЯ репозитория:
#     bash tools/wazuh/alerting-setup.sh
# Telegram-переменные берутся из ~/wazuh-docker/single-node/.env
# (WAZUH_TG_TOKEN, WAZUH_TG_CHAT, WAZUH_TG_PROXY) — их НЕ надо вводить в чат.
#
# Что делает:
#   1. копирует tools/wazuh/custom-telegram(.py) в контейнер wazuh.manager
#      (/var/ossec/integrations), выставляет root:wazuh 750;
#   2. копирует local_rules.xml в /var/ossec/etc/rules/accessdesk_local_rules.xml;
#   3. добавляет в конфиг менеджера на хосте
#      ~/wazuh-docker/single-node/config/wazuh_cluster/wazuh_manager.conf
#      блок <integration> (alert_format json, level 10, group accessdesk_fim_critical);
#      при старте контейнер копирует этот файл в /var/ossec/etc/ossec.conf;
#   4. пересоздаёт контейнер wazuh.manager (docker compose up -d) и печатает статус.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WAZUH_DIR="${WAZUH_DIR:-$HOME/wazuh-docker/single-node}"
MAN=$(docker ps -qf name=wazuh.manager)
[ -n "$MAN" ] || { echo "wazuh.manager не запущен"; exit 1; }
ENV_FILE="$WAZUH_DIR/.env"
[ -f "$ENV_FILE" ] || { echo "Нет $ENV_FILE — сначала запусти setup-wazuh-alerts или создай .env"; exit 1; }

echo "=== 1. Скрипт интеграции ==="
docker cp "$REPO/tools/wazuh/custom-telegram" "$MAN:/var/ossec/integrations/custom-telegram"
docker cp "$REPO/tools/wazuh/custom-telegram.py" "$MAN:/var/ossec/integrations/custom-telegram.py"
docker exec "$MAN" chown root:wazuh /var/ossec/integrations/custom-telegram /var/ossec/integrations/custom-telegram.py
docker exec "$MAN" chmod 750 /var/ossec/integrations/custom-telegram /var/ossec/integrations/custom-telegram.py
docker exec "$MAN" ls -l /var/ossec/integrations/custom-telegram /var/ossec/integrations/custom-telegram.py

echo
echo "=== 2. Своё правило ==="
docker cp "$REPO/tools/wazuh/local_rules.xml" "$MAN:/var/ossec/etc/rules/accessdesk_local_rules.xml"
docker exec "$MAN" ls -l /var/ossec/etc/rules/accessdesk_local_rules.xml

echo
echo "=== 3. Блок <integration> в конфиге менеджера на хосте ==="
CONF="$WAZUH_DIR/config/wazuh_cluster/wazuh_manager.conf"
[ -f "$CONF" ] || { echo "Нет $CONF"; exit 1; }
if grep -q 'custom-telegram' "$CONF"; then
  echo "блок уже есть"
else
  cp "$CONF" "$CONF.bak-accessdesk-alerting"
  cat >> "$CONF" <<'EOF'

<ossec_config>
  <integration>
    <name>custom-telegram</name>
    <alert_format>json</alert_format>
    <level>10</level>
    <group>accessdesk_fim_critical</group>
  </integration>
</ossec_config>
EOF
  echo "блок добавлен в $CONF (бэкап .bak-accessdesk-alerting)"
fi

echo
echo "=== 4. Пересоздание контейнера wazuh.manager (entrypoint копирует конфиг из маунта) ==="
docker compose -f "$WAZUH_DIR/docker-compose.yml" up -d --force-recreate wazuh.manager 2>&1 | tail -5
sleep 30
MAN=$(docker ps -qf name=wazuh.manager)   # после recreate контейнер получил новый ID
docker exec "$MAN" grep -c 'custom-telegram' /var/ossec/etc/ossec.conf || echo "ВНИМАНИЕ: интеграции нет в /var/ossec/etc/ossec.conf контейнера"
docker exec "$MAN" sh -c 'tail -30 /var/ossec/logs/ossec.log' | grep -iE 'integrator|error|warn|invalid' | tail -15 || echo "в логе менеджера пока нет записей интегратора"

echo
echo "=== 5. Пробный запрос к Telegram из контейнера через прокси (getMe) ==="
docker exec "$MAN" /var/ossec/framework/python/bin/python3 - <<'PY' || true
import json, os, urllib.request
tok, proxy = os.environ.get("WAZUH_TG_TOKEN", ""), os.environ.get("WAZUH_TG_PROXY", "")
if not tok:
    print("  в контейнере нет WAZUH_TG_TOKEN — проверь env_file/.env и пересоздание контейнера")
else:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({"https": proxy, "http": proxy})) if proxy else urllib.request.build_opener()
    try:
        with opener.open("https://api.telegram.org/bot" + tok + "/getMe", timeout=15) as r:
            d = json.loads(r.read().decode())
        print("  Telegram getMe через прокси:", "OK @" + d["result"]["username"] if d.get("ok") else d)
    except Exception as exc:
        print("  Telegram из контейнера недоступен:", type(exc).__name__, str(exc)[:120])
        print("  Проверь прокси: Koala Clash запущен, Allow LAN, порт (7890/7891/7897), шлюз WSL.")
PY
echo
echo "Готово. Проверка: измени /etc/hosts на k3s-cp-01 (см. tools/wazuh/fim-demo.sh) —"
echo "алерт 100300 (level 10) уйдёт в Telegram и появится в alerts.json. Лог интеграции:"
echo "  docker exec $MAN tail -5 /var/ossec/logs/integrations.log"
