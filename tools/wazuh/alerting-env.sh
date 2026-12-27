#!/usr/bin/env bash
# Подготовка .env для Telegram-интеграции Wazuh и добавление env_file в
# docker-compose.yml менеджера. Секреты в чат/файлы Git не попадают:
# .env лежит в ~/wazuh-docker/single-node (вне репозитория, chmod 600).
#
# Токен бота и chat_id можно НЕ вводить заново: скрипт возьмёт их из уже
# настроенного Zabbix (mediatype «Telegram» → api_token, media Admin → sendto).
# Для этого нужен пароль Zabbix Admin:
#
#   read -rsp 'Пароль Zabbix Admin: ' ZABBIX_PASSWORD; echo; export ZABBIX_PASSWORD
#   bash tools/wazuh/alerting-env.sh
#   unset ZABBIX_PASSWORD
#
# Либо явно:  WAZUH_TG_TOKEN='...' WAZUH_TG_CHAT='...' bash tools/wazuh/alerting-env.sh
#
# Прокси Koala Clash на Windows: по умолчанию http://<шлюз WSL по умолчанию>:7890
# (порт может быть 7891/7897 — переопредели WAZUH_TG_PROXY). Проверка из WSL:
#   curl -s -o /dev/null -w '%{http_code}\n' -x "$WAZUH_TG_PROXY" https://api.telegram.org
set -euo pipefail
WAZUH_DIR="${WAZUH_DIR:-$HOME/wazuh-docker/single-node}"
ENV_FILE="$WAZUH_DIR/.env"
COMPOSE="$WAZUH_DIR/docker-compose.yml"
[ -f "$COMPOSE" ] || { echo "Нет $COMPOSE"; exit 1; }

if [ -z "${WAZUH_TG_TOKEN:-}" ] || [ -z "${WAZUH_TG_CHAT:-}" ]; then
  [ -n "${ZABBIX_PASSWORD:-}" ] || { echo "Нужен WAZUH_TG_TOKEN+WAZUH_TG_CHAT или ZABBIX_PASSWORD (взять токен из Zabbix)"; exit 1; }
  echo "Беру токен бота и chat_id из Zabbix API..."
  eval "$(python3 - <<'PY'
import json, os, sys, urllib.request
URL = os.environ.get("ZABBIX_URL", "http://localhost:8085").rstrip("/")
API = URL + "/api_jsonrpc.php"
_id = 0
auth = None
def call(method, params=None):
    global _id, auth
    _id += 1
    headers = {"Content-Type": "application/json-rpc"}
    if auth:
        headers["Authorization"] = f"Bearer {auth}"
    req = urllib.request.Request(API, headers=headers,
        data=json.dumps({"jsonrpc": "2.0", "method": method, "params": params or {}, "id": _id}).encode())
    with urllib.request.urlopen(req, timeout=30) as r:
        data = json.loads(r.read().decode())
    if "error" in data:
        sys.exit("Zabbix API: " + str(data["error"].get("data") or data["error"].get("message")))
    return data["result"]
call("apiinfo.version")
auth = call("user.login", {"username": os.environ.get("ZABBIX_USER", "Admin"), "password": os.environ["ZABBIX_PASSWORD"]})
mts = call("mediatype.get", {"output": ["mediatypeid", "name"], "filter": {"name": "Telegram"}})
if not mts:
    sys.exit("В Zabbix нет типа медиа «Telegram» — сначала настрой уведомления Zabbix")
mt = call("mediatype.get", {"output": ["parameters"], "mediatypeids": [mts[0]["mediatypeid"]]})[0]
token = next((p["value"] for p in mt.get("parameters", []) if p["name"] == "api_token"), "")
users = call("user.get", {"output": ["userid"], "filter": {"username": os.environ.get("ZABBIX_USER", "Admin")}, "selectMedias": "extend"})
chat = ""
for m in users[0].get("medias", []):
    if str(m["mediatypeid"]) == str(mts[0]["mediatypeid"]):
        sendto = m["sendto"]
        chat = sendto[0] if isinstance(sendto, list) and sendto else str(sendto)
call("user.logout")
if not token or not chat:
    sys.exit("не удалось прочитать api_token/chat_id из Zabbix — задай WAZUH_TG_TOKEN и WAZUH_TG_CHAT явно")
print("export WAZUH_TG_TOKEN=" + json.dumps(token))
print("export WAZUH_TG_CHAT=" + json.dumps(chat))
PY
)"
  echo "  токен и chat_id получены (в вывод не печатаются)"
fi
[ -n "${WAZUH_TG_TOKEN:-}" ] && [ -n "${WAZUH_TG_CHAT:-}" ] || { echo "Не заданы WAZUH_TG_TOKEN/WAZUH_TG_CHAT"; exit 1; }

GW="$(ip route show default | awk '{print $3; exit}')"
PROXY="${WAZUH_TG_PROXY:-http://${GW}:7890}"
echo "Прокси для контейнера: $PROXY"
echo "Проверка прокси из WSL (ожидается HTTP-код, не 000)..."
CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -x "$PROXY" https://api.telegram.org/ || true)
echo "  api.telegram.org через прокси: HTTP ${CODE:-000}"
if [ "$CODE" = "000" ] || [ -z "$CODE" ]; then
  echo "ВНИМАНИЕ: прокси не ответил. Проверь, что Koala Clash запущен и Allow LAN включён; порт может быть 7891/7897:"
  echo "  WAZUH_TG_PROXY=http://${GW}:7897 bash tools/wazuh/alerting-env.sh"
  echo "Продолжаю всё равно: возможно, из контейнера прокси доступен иначе."
fi

# --- .env: обновляем/добавляем только свои ключи ---
touch "$ENV_FILE"; chmod 600 "$ENV_FILE"
upsert() { # upsert KEY VALUE
  local k="$1" v="$2" tmp
  tmp=$(mktemp)
  grep -v "^${k}=" "$ENV_FILE" > "$tmp" || true
  printf '%s=%s\n' "$k" "$v" >> "$tmp"
  cat "$tmp" > "$ENV_FILE"; rm -f "$tmp"
}
upsert WAZUH_TG_TOKEN "$WAZUH_TG_TOKEN"
upsert WAZUH_TG_CHAT "$WAZUH_TG_CHAT"
upsert WAZUH_TG_PROXY "$PROXY"
echo ".env обновлён: $ENV_FILE (chmod 600)"

# --- docker-compose.yml: добавляем env_file в сервис wazuh.manager ---
if grep -q 'WAZUH_TG_TOKEN\|\.env' "$COMPOSE" && grep -q 'env_file' "$COMPOSE"; then
  echo "docker-compose.yml уже содержит env_file"
else
  cp "$COMPOSE" "$COMPOSE.bak-accessdesk-alerting"
  python3 - "$COMPOSE" <<'PY'
import sys
p = sys.argv[1]
text = open(p, encoding="utf-8").read()
marker = "    image: wazuh/wazuh-manager:4.14.12\n"
assert marker in text, "не найден образ wazuh.manager"
text = text.replace(marker, marker + "    env_file:\n      - .env\n", 1)
open(p, "w", encoding="utf-8").write(text)
print("в сервис wazuh.manager добавлен env_file: .env (бэкап docker-compose.yml.bak-accessdesk-alerting)")
PY
fi

echo "Готово. Теперь: bash tools/wazuh/alerting-setup.sh"
