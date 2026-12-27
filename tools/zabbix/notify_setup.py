#!/usr/bin/env python3
"""Уведомления Zabbix для стенда AccessDesk: e-mail (SMTP) и Telegram.

Запускать на хосте WSL из корня репозитория:
    read -rsp 'Пароль Zabbix Admin: ' ZABBIX_PASSWORD; echo; export ZABBIX_PASSWORD
    python3 tools/zabbix/notify_setup.py
    unset ZABBIX_PASSWORD

Секреты берутся ТОЛЬКО из переменных окружения (в файлы и Git не попадают):
    ZABBIX_URL          http://localhost:8085
    ZABBIX_USER         Admin
    ZABBIX_PASSWORD     пароль Admin в Zabbix
    # E-mail (необязательно; если SMTP_HOST не задан — канал пропускается)
    SMTP_HOST           например smtp.mail.ru / smtp.gmail.com
    SMTP_PORT           587 (STARTTLS) или 465 (SSL/TLS)
    SMTP_SECURITY       starttls | ssl | none          (по умолчанию starttls)
    SMTP_USER           логин SMTP (для Gmail — адрес целиком)
    SMTP_PASSWORD       пароль (для Gmail — пароль приложения)
    SMTP_FROM           адрес отправителя (по умолчанию SMTP_USER)
    NOTIFY_EMAIL        кому слать (по умолчанию SMTP_USER)
    # Telegram (необязательно; если TELEGRAM_CHAT_ID не задан — канал пропускается)
    TELEGRAM_CHAT_ID    chat_id получателя (например 123456789)
    TELEGRAM_BOT_TOKEN  токен бота от @BotFather
    TELEGRAM_PROXY      необязательно: HTTP-прокси для вебхука Telegram,
                        например http://192.168.x.x:7890 или http://host.docker.internal:7890
                        (записывается в параметр http_proxy типа медиа Telegram)
    TELEGRAM_YAML       путь к официальному media_telegram.yaml
                        (по умолчанию tools/zabbix/media_telegram.yaml)

Скрипт идемпотентен. Что делает:
  1. создаёт/обновляет тип медиа «AccessDesk Email» (SMTP);
  2. импортирует официальный вебхук Telegram (если его ещё нет) и
     прописывает в него токен бота и parse_mode=хтмл;
  3. добавляет оба адреса в Media пользователя Admin (Zabbix Admin);
  4. создаёт триггер-действие «AccessDesk: notify Admin»: все проблемы
     хостов группы AccessDesk отправляются через все включённые media-типы
     (e-mail + Telegram), плюс уведомление о восстановлении.
"""
import json
import os
import sys
import urllib.error
import urllib.request

URL = os.environ.get("ZABBIX_URL", "http://localhost:8085").rstrip("/")
API = URL + "/api_jsonrpc.php"
USER = os.environ.get("ZABBIX_USER", "Admin")
PASSWORD = os.environ.get("ZABBIX_PASSWORD")
if not PASSWORD:
    sys.exit("ZABBIX_PASSWORD не задан (пароль Admin из веб-интерфейса Zabbix)")

GROUP = "AccessDesk"
ACTION_NAME = "AccessDesk: notify Admin"
EMAIL_NAME = "AccessDesk Email"
TELEGRAM_NAME = "Telegram"
HERE = os.path.dirname(os.path.abspath(__file__))
TELEGRAM_YAML = os.environ.get("TELEGRAM_YAML") or os.path.join(HERE, "media_telegram.yaml")

_id = 0
auth = None


def call(method, params=None):
    global _id, auth
    _id += 1
    payload = {"jsonrpc": "2.0", "method": method, "params": params or {}, "id": _id}
    headers = {"Content-Type": "application/json-rpc"}
    if auth:
        headers["Authorization"] = f"Bearer {auth}"
    req = urllib.request.Request(API, data=json.dumps(payload).encode(), headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            data = json.loads(resp.read().decode())
    except urllib.error.URLError as exc:
        sys.exit(f"Нет связи с Zabbix API {API}: {exc}")
    if "error" in data:
        raise RuntimeError(f"{method}: {data['error'].get('data') or data['error'].get('message')}")
    return data["result"]


def login():
    global auth
    version = call("apiinfo.version")
    res = call("user.login", {"username": USER, "password": PASSWORD})
    auth = res["sessionid"] if isinstance(res, dict) else res
    print(f"API {version}: вход выполнен как {USER}")


def setup_email():
    host = os.environ.get("SMTP_HOST")
    if not host:
        print("E-mail: SMTP_HOST не задан — канал пропущен")
        return None
    security = os.environ.get("SMTP_SECURITY", "starttls").lower()
    security_code = {"none": 0, "starttls": 1, "ssl": 2}.get(security)
    if security_code is None:
        sys.exit("SMTP_SECURITY должен быть starttls, ssl или none")
    port = int(os.environ.get("SMTP_PORT", "587" if security == "starttls" else ("465" if security == "ssl" else "25")))
    from_addr = os.environ.get("SMTP_FROM") or os.environ.get("SMTP_USER")
    username = os.environ.get("SMTP_USER")
    password = os.environ.get("SMTP_PASSWORD")
    if not from_addr or not username or not password:
        sys.exit("Для e-mail нужны SMTP_USER, SMTP_PASSWORD (и SMTP_FROM или SMTP_USER как адрес)")
    params = {
        "name": EMAIL_NAME,
        "type": 0,
        "smtp_server": host,
        "smtp_port": port,
        "smtp_helo": "accessdesk.local",
        "smtp_email": from_addr,
        "smtp_security": security_code,
        "smtp_verify_peer": 1 if security_code else 0,
        "smtp_verify_host": 1 if security_code else 0,
        "smtp_authentication": 1,
        "username": username,
        "passwd": password,
        "message_format": 0,
        "maxsessions": 1,
        "status": 0,
        "description": "SMTP уведомления AccessDesk (настроено скриптом notify_setup.py)",
        "message_templates": [
            {
                "eventsource": 0,
                "recovery": 0,
                "subject": "PROBLEM AccessDesk: {EVENT.NAME}",
                "message": (
                    "Проблема началась {EVENT.DATE} {EVENT.TIME}\n"
                    "Имя: {EVENT.NAME}\n"
                    "Хост: {HOST.NAME}\n"
                    "Важность: {EVENT.SEVERITY}\n"
                    "Данные: {EVENT.OPDATA}\n"
                    "ID проблемы: {EVENT.ID}"
                ),
            },
            {
                "eventsource": 0,
                "recovery": 1,
                "subject": "RESOLVED AccessDesk за {EVENT.DURATION}: {EVENT.NAME}",
                "message": (
                    "Проблема закрыта {EVENT.RECOVERY.TIME} {EVENT.RECOVERY.DATE}\n"
                    "Имя: {EVENT.NAME}\n"
                    "Хост: {HOST.NAME}\n"
                    "ID проблемы: {EVENT.ID}"
                ),
            },
        ],
    }
    got = call("mediatype.get", {"output": ["mediatypeid"], "filter": {"name": EMAIL_NAME}})
    if got:
        mid = got[0]["mediatypeid"]
        call("mediatype.update", {"mediatypeid": mid, **params})
        print(f"E-mail: тип медиа «{EMAIL_NAME}» обновлён ({host}:{port}, {security})")
    else:
        mid = call("mediatype.create", params)["mediatypeids"][0]
        print(f"E-mail: тип медиа «{EMAIL_NAME}» создан ({host}:{port}, {security})")
    return mid


def import_telegram():
    got = call("mediatype.get", {"output": ["mediatypeid"], "filter": {"name": TELEGRAM_NAME}})
    if got:
        return got[0]["mediatypeid"]
    if not os.path.exists(TELEGRAM_YAML):
        print(f"Telegram: тип медиа «{TELEGRAM_NAME}» не найден, а файл {TELEGRAM_YAML} отсутствует.\n"
              "  Скачай официальный шаблон:\n"
              "  curl -fsSL https://raw.githubusercontent.com/zabbix/zabbix/release/7.0/templates/media/telegram/media_telegram.yaml \\\n"
              "    -o tools/zabbix/media_telegram.yaml   и запусти скрипт снова.")
        return None
    with open(TELEGRAM_YAML, "r", encoding="utf-8") as fh:
        source = fh.read()
    call("configuration.import", {
        "format": "yaml",
        "source": source,
        "rules": {"mediaTypes": {"createMissing": True, "updateExisting": False}},
    })
    got = call("mediatype.get", {"output": ["mediatypeid"], "filter": {"name": TELEGRAM_NAME}})
    if not got:
        print("Telegram: импорт прошёл, но тип медиа «Telegram» не найден — импортируй вручную через UI")
        return None
    print("Telegram: официальный вебхук импортирован")
    return got[0]["mediatypeid"]


def setup_telegram():
    chat = os.environ.get("TELEGRAM_CHAT_ID")
    token = os.environ.get("TELEGRAM_BOT_TOKEN")
    if not chat and not token:
        print("Telegram: TELEGRAM_CHAT_ID/TELEGRAM_BOT_TOKEN не заданы — канал пропущен")
        return None
    if not chat or not token:
        sys.exit("Для Telegram нужны обе переменные: TELEGRAM_CHAT_ID и TELEGRAM_BOT_TOKEN")
    mid = import_telegram()
    if not mid:
        return None
    mt = call("mediatype.get", {"output": ["mediatypeid", "parameters", "status"], "mediatypeids": [mid]})[0]
    proxy = os.environ.get("TELEGRAM_PROXY", "").strip()
    params = []
    seen_proxy = False
    for p in mt.get("parameters", []):
        name, value = p["name"], p["value"]
        if name == "api_token":
            value = token
        elif name == "api_parse_mode":
            value = "html"
        elif name == "http_proxy":
            seen_proxy = True
            if proxy:
                value = proxy
        params.append({"name": name, "value": value})
    if proxy and not seen_proxy:
        # Официальный вебхук поддерживает необязательный параметр http_proxy
        # (см. README Telegram media type у Zabbix).
        params.append({"name": "http_proxy", "value": proxy})
    if not proxy:
        print("Telegram: TELEGRAM_PROXY не задан — вебхук пойдёт напрямую (в этой сети Telegram недоступен)")
    else:
        print(f"Telegram: http_proxy вебхука = {proxy}")
    call("mediatype.update", {"mediatypeid": mid, "status": 0, "parameters": params})
    print(f"Telegram: тип медиа «{TELEGRAM_NAME}» включён, токен прописан; получатель chat_id={chat}")
    return mid


def attach_media(media):
    """Добавляет/обновляет media у пользователя Admin, сохраняя чужие записи.

    media — список (mediatypeid, sendto, is_email): для Email API требует
    sendto массивом строк, для Telegram — строкой.
    """
    users = call("user.get", {"output": ["userid"], "filter": {"username": USER}, "selectMedias": "extend"})
    if not users:
        sys.exit(f"Пользователь {USER} не найден")
    uid = users[0]["userid"]
    existing = users[0].get("medias", [])
    by_type = {}
    for m in existing:
        sendto = m["sendto"]
        if isinstance(sendto, list) and len(sendto) == 1:
            sendto = sendto[0]
        by_type[m["mediatypeid"]] = {"mediatypeid": m["mediatypeid"], "sendto": sendto,
                                      "active": int(m.get("active", 0)), "severity": int(m.get("severity", 63)),
                                      "period": m.get("period", "1-7,00:00-24:00")}
    for mid, sendto, is_email in media:
        by_type[mid] = {"mediatypeid": mid, "sendto": [sendto] if is_email else sendto,
                        "active": 0, "severity": 63, "period": "1-7,00:00-24:00"}
    call("user.update", {"userid": uid, "medias": list(by_type.values())})
    print(f"Пользователь {USER}: media сохранены (e-mail + Telegram)")


def setup_action():
    groups = call("hostgroup.get", {"output": ["groupid"], "filter": {"name": GROUP}})
    if not groups:
        sys.exit(f"Группа хостов {GROUP} не найдена — сначала запусти setup.py")
    groupid = groups[0]["groupid"]
    users = call("user.get", {"output": ["userid"], "filter": {"username": USER}})
    uid = users[0]["userid"]
    got = call("action.get", {"output": ["actionid"], "filter": {"name": ACTION_NAME}})
    if got:
        print(f"Действие «{ACTION_NAME}» уже есть")
        return got[0]["actionid"]
    params = {
        "name": ACTION_NAME,
        "eventsource": 0,
        "esc_period": "1h",
        "status": 0,
        "filter": {"evaltype": 0, "conditions": [
            {"conditiontype": 0, "operator": 0, "value": groupid},
        ]},
        "operations": [{
            "operationtype": 0,
            "esc_step_from": 1,
            "esc_step_to": 1,
            "opmessage_usr": [{"userid": uid}],
            "opmessage": {"default_msg": 1, "mediatypeid": "0"},
        }],
        "recovery_operations": [{
            "operationtype": 11,
            "opmessage": {"default_msg": 1},
        }],
    }
    aid = call("action.create", params)["actionids"][0]
    print(f"Действие «{ACTION_NAME}» создано: проблемы хостов группы {GROUP} → уведомление {USER} через все media-типы")
    return aid


def main():
    login()
    media = []
    email_mid = setup_email()
    if email_mid:
        media.append((email_mid, os.environ.get("NOTIFY_EMAIL") or os.environ.get("SMTP_USER"), True))
    tg_mid = setup_telegram()
    if tg_mid:
        media.append((tg_mid, os.environ["TELEGRAM_CHAT_ID"], False))
    if not media:
        sys.exit("Ни один канал не настроен: задай SMTP_HOST или TELEGRAM_CHAT_ID/TELEGRAM_BOT_TOKEN")
    attach_media(media)
    setup_action()
    call("user.logout")
    print("\nГотово. Проверка: Alerts → Media types (оба enabled), Users → Admin → Media, Alerts → Actions.")


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as exc:
        sys.exit(f"Ошибка Zabbix API: {exc}")
