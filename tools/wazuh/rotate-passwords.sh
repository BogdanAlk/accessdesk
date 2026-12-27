#!/usr/bin/env bash
# Смена дефолтных паролей Wazuh single-node (официальный wazuh-docker 4.14.12):
#   - indexer admin        (вход в Dashboard + менеджер/дашборд → indexer)
#   - indexer kibanaserver (дашборд → indexer)
#   - API wazuh-wui        (Dashboard → Manager API)
# Пароли генерируются случайно (24 символа, есть A-Z a-z 0-9 и символы),
# сохраняются ТОЛЬКО на хосте в ~/wazuh-docker/single-node/.accessdesk-rotated.env
# (chmod 600, в Git не попадает) и печатаются в файл, а не в терминал.
#
# Использование:  bash tools/wazuh/rotate-passwords.sh
# Скрипт основан на официальной инструкции:
#   https://documentation.wazuh.com/current/deployment-options/docker/changing-default-password.html
# Перед запуском убедись, что стек wazuh-docker запущен и ~/wazuh-docker/single-node существует.
set -euo pipefail
WAZUH_DIR="${WAZUH_DIR:-$HOME/wazuh-docker/single-node}"
[ -f "$WAZUH_DIR/docker-compose.yml" ] || { echo "Нет $WAZUH_DIR/docker-compose.yml"; exit 1; }
SECRETS="$WAZUH_DIR/.accessdesk-rotated.env"
[ -f "$SECRETS" ] && { echo "Файл $SECRETS уже существует — пароли уже менялись. Повторный запуск перезапишет их!"; exit 1; }

INDEXER=$(docker ps -qf name=wazuh.indexer)
MANAGER=$(docker ps -qf name=wazuh.manager)
DASHBOARD=$(docker ps -qf name=wazuh.dashboard)
[ -n "$INDEXER" ] && [ -n "$MANAGER" ] && [ -n "$DASHBOARD" ] || { echo "Не все контейнеры Wazuh запущены"; exit 1; }

echo "=== 1. Генерация новых паролей ==="
umask 077
python3 - "$SECRETS" <<'PY'
import secrets, sys, string
alphabet = string.ascii_letters + string.digits + "@%+=._-"
def gen():
    while True:
        p = "".join(secrets.choice(alphabet) for _ in range(24))
        if (any(c.islower() for c in p) and any(c.isupper() for c in p)
                and any(c.isdigit() for c in p) and any(c in "@%+=._-" for c in p)):
            return p
vals = {"admin": gen(), "kibanaserver": gen(), "wazuh_wui": gen()}
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    for k, v in vals.items():
        fh.write(f"WAZUH_{k.upper()}_PASSWORD={v}\n")
print("Пароли записаны в", sys.argv[1])
PY
chmod 600 "$SECRETS"
# shellcheck disable=SC1090
source "$SECRETS"
export WAZUH_ADMIN_PASSWORD WAZUH_KIBANASERVER_PASSWORD WAZUH_WAZUH_WUI_PASSWORD
echo "  (в файле: WAZUH_ADMIN_PASSWORD, WAZUH_KIBANASERVER_PASSWORD, WAZUH_WAZUH_WUI_PASSWORD)"

echo
echo "=== 2. Новые bcrypt-хеши для indexer (hash.sh -p) ==="
hash_one() { # hash_one <password> — печатает только bcrypt-хеш
  # grep может не найти хеш — тогда функция вернёт пустую строку, а не уронит скрипт
  { docker exec -e JAVA_HOME=/usr/share/wazuh-indexer/jdk "$INDEXER" \
      bash /usr/share/wazuh-indexer/plugins/opensearch-security/tools/hash.sh -p "$1" 2>&1 \
    | tr -d '\r' | grep -E '^\$2' | tail -1; } || true
}
HASH_ADMIN=$(hash_one "$WAZUH_ADMIN_PASSWORD")
HASH_KIB=$(hash_one "$WAZUH_KIBANASERVER_PASSWORD")
if [ -z "$HASH_ADMIN" ] || [ -z "$HASH_KIB" ]; then
  echo "hash.sh не выдал bcrypt-хеш. Вот его вывод:"
  docker exec -e JAVA_HOME=/usr/share/wazuh-indexer/jdk "$INDEXER" \
    bash /usr/share/wazuh-indexer/plugins/opensearch-security/tools/hash.sh -p "TestPassw0rd!x" 2>&1 | tail -15
  echo "Секреты уже сохранены в $SECRETS; при повторном запуске удали этот файл и верни бэкапы *.bak-accessdesk-rotate (если правка началась)."
  exit 1
fi
echo "  хеши получены (admin: ${#HASH_ADMIN} символов, kibanaserver: ${#HASH_KIB})"

echo
echo "=== 3. Резервные копии и правка файлов (host: $WAZUH_DIR) ==="
cd "$WAZUH_DIR"
for f in config/wazuh_indexer/internal_users.yml config/wazuh_dashboard/wazuh.yml docker-compose.yml; do
  cp -n "$f" "$f.bak-accessdesk-rotate" || true
done
HASH_ADMIN="$HASH_ADMIN" HASH_KIB="$HASH_KIB" python3 - <<'PY'
import os, re
admin_hash, kib_hash = os.environ["HASH_ADMIN"], os.environ["HASH_KIB"]

# internal_users.yml: заменить hash у admin и kibanaserver (только в этих блоках)
p = "config/wazuh_indexer/internal_users.yml"
text = open(p, encoding="utf-8").read()
def repl_block(text, user, new_hash):
    pat = re.compile(r"(^" + re.escape(user) + r":\n(?:[ \t]+.*\n)*?[ \t]+hash:[ \t]*)(\"[^\"]*\"|'[^']*'|\S+)", re.M)
    text2, n = pat.subn(lambda m: m.group(1) + '"' + new_hash + '"', text, count=1)
    if n != 1:
        raise SystemExit(f"не найден hash у пользователя {user} в {p}")
    return text2
text = repl_block(text, "admin", admin_hash)
text = repl_block(text, "kibanaserver", kib_hash)
open(p, "w", encoding="utf-8").write(text)
print("  internal_users.yml: hash admin и kibanaserver обновлены")

# wazuh.yml: пароль API-пользователя wazuh-wui
p = "config/wazuh_dashboard/wazuh.yml"
text = open(p, encoding="utf-8").read()
wui = os.environ["WAZUH_WAZUH_WUI_PASSWORD"]
text2, n = re.subn(r'(password:\s*)"[^"]*"', lambda m: m.group(1) + '"' + wui + '"', text)
if n < 1:
    raise SystemExit("не найден password в wazuh.yml")
open(p, "w", encoding="utf-8").write(text2)
print("  wazuh.yml: пароль wazuh-wui обновлён")

# docker-compose.yml: заменить старые дефолты
p = "docker-compose.yml"
text = open(p, encoding="utf-8").read()
admin_pw = os.environ["WAZUH_ADMIN_PASSWORD"]
kib_pw = os.environ["WAZUH_KIBANASERVER_PASSWORD"]
repl = [
    ("INDEXER_PASSWORD=SecretPassword", f"INDEXER_PASSWORD={admin_pw}"),
    ("DASHBOARD_PASSWORD=kibanaserver", f"DASHBOARD_PASSWORD={kib_pw}"),
    ("API_PASSWORD=MyS3cr37P450r.*-", f"API_PASSWORD={wui}"),
]
for old, new in repl:
    if text.count(old) < 1:
        raise SystemExit(f"в docker-compose.yml не найдено '{old.split('=')[0]}=<default>'")
    text = text.replace(old, new)
open(p, "w", encoding="utf-8").write(text)
print("  docker-compose.yml: INDEXER_PASSWORD, DASHBOARD_PASSWORD, API_PASSWORD заменены (manager и dashboard)")
PY

echo
echo "=== 4. Пересоздание контейнеров с новыми env ==="
docker compose up -d 2>&1 | tail -6
# после recreate у контейнеров новые ID
INDEXER=$(docker ps -qf name=wazuh.indexer)
MANAGER=$(docker ps -qf name=wazuh.manager)
DASHBOARD=$(docker ps -qf name=wazuh.dashboard)

echo "ждём, пока indexer поднимется (до 120 с)..."
for i in $(seq 1 24); do
  if curl -sk -o /dev/null -w '%{http_code}' --max-time 3 https://localhost:9200 2>/dev/null | grep -qE '401|200'; then
    echo "indexer отвечает"; break
  fi
  sleep 5
done

echo
echo "=== 5. Применяем новые пользователи/хеши: securityadmin.sh внутри indexer ==="
APPLIED=0
for attempt in $(seq 1 12); do
  if docker exec "$INDEXER" bash -c '
      set -e
      export JAVA_HOME=/usr/share/wazuh-indexer/jdk
      CONFIG_DIR=/usr/share/wazuh-indexer/config
      bash /usr/share/wazuh-indexer/plugins/opensearch-security/tools/securityadmin.sh \
        -cd $CONFIG_DIR/opensearch-security/ -nhnv \
        -cacert $CONFIG_DIR/certs/root-ca.pem \
        -cert $CONFIG_DIR/certs/admin.pem \
        -key $CONFIG_DIR/certs/admin-key.pem \
        -p 9200 -icl
    ' > /tmp/accessdesk-securityadmin.log 2>&1; then
    APPLIED=1; tail -8 /tmp/accessdesk-securityadmin.log; break
  fi
  echo "  securityadmin попытка $attempt/12 не прошла, ждём 10 с..."
  sleep 10
done
if [ "$APPLIED" != 1 ]; then
  echo "FAIL: securityadmin.sh не применил настройки. Последние строки:"
  tail -15 /tmp/accessdesk-securityadmin.log
  echo "Откат: cd $WAZUH_DIR && cp config/wazuh_indexer/internal_users.yml.bak-accessdesk-rotate config/wazuh_indexer/internal_users.yml && cp config/wazuh_dashboard/wazuh.yml.bak-accessdesk-rotate config/wazuh_dashboard/wazuh.yml && cp docker-compose.yml.bak-accessdesk-rotate docker-compose.yml && docker compose up -d"
  exit 1
fi
# manager и dashboard могли стартовать, пока indexer ещё знал старый пароль admin/
# kibanaserver. Перезапускаем оба уже с применёнными новыми учётными данными
# (manager заодно пересоздаёт API-пользователя wazuh-wui с новым паролем).
docker compose restart wazuh.manager >/dev/null
sleep 15
docker compose restart wazuh.dashboard >/dev/null
sleep 10

echo
echo "=== 6. Проверка входа новыми паролями ==="
python3 - "$SECRETS" <<'PY'
import base64, json, os, ssl, sys, time, urllib.request
vals = {}
for line in open(sys.argv[1], encoding="utf-8"):
    if "=" in line:
        k, v = line.strip().split("=", 1); vals[k] = v
admin = vals["WAZUH_ADMIN_PASSWORD"]
wui = vals["WAZUH_WAZUH_WUI_PASSWORD"]
ctx = ssl._create_unverified_context()

def get(url, user, pw, timeout=15):
    req = urllib.request.Request(url, headers={"Authorization": "Basic " + base64.b64encode(f"{user}:{pw}".encode()).decode()})
    try:
        with urllib.request.urlopen(req, context=ctx, timeout=timeout) as r:
            return r.status, r.read(200).decode("utf-8", "replace")
    except Exception as e:  # noqa
        return None, str(e)

# Проверяем admin обычным запросом к кластеру: GET / с валидными кредами даёт 200,
# с неверными — 401. В Wazuh Indexer REST-эндпоинт /_security/_authenticate
# отключён (отдаёт 400 no handler found), поэтому его не используем.
for attempt in range(1, 13):
    code, _ = get("https://localhost:9200/", "admin", admin, 5)
    if code == 200:
        print("  INDEXER admin: 200 OK")
        break
    print(f"  indexer admin вход: {code or 'нет ответа'} (попытка {attempt}/12), ждём 10 с...")
    time.sleep(10)
else:
    sys.exit("  FAIL: indexer admin не пускает с новым паролем")

for attempt in range(1, 13):
    code, body = get("https://localhost:55000/security/user/authenticate?raw=true", "wazuh-wui", wui, 5)
    if code == 200:
        print("  MANAGER API wazuh-wui: 200 OK")
        break
    print(f"  manager API вход: {code or 'нет ответа'} (попытка {attempt}/12), ждём 10 с...")
    time.sleep(10)
else:
    sys.exit("  FAIL: API не пускает wazuh-wui с новым паролем (см. docker compose logs wazuh.manager)")
PY

echo
echo "=== 7. Проверка Dashboard ==="
docker exec "$DASHBOARD" sh -c 'echo "dashboard-контейнер жив: $(hostname)"' >/dev/null && echo "  контейнер dashboard запущен"
echo
echo "ГОТОВО. Пароли лежат в: $SECRETS (chmod 600)."
echo "   - Dashboard: https://localhost:443 — логин admin, пароль из файла (строка WAZUH_ADMIN_PASSWORD)."
echo "   - Открой Dashboard, войди новым паролем (старая сессия в браузере может требовать выхода/инкогнито)."
echo "   - Проверь: Agents → 4 Active; Security events показывают алерты."
echo "   - Если менеджер не поднялся: docker compose logs --tail 40 wazuh.manager"
