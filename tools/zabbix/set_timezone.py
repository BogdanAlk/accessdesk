#!/usr/bin/env python3
"""Часовой пояс пользователя Zabbix Admin -> Europe/Samara (чтобы {EVENT.TIME} в письмах был местным).

Запуск на хосте WSL:
    read -rsp 'Пароль Zabbix Admin: ' ZABBIX_PASSWORD; echo; export ZABBIX_PASSWORD
    python3 tools/zabbix/set_timezone.py
    unset ZABBIX_PASSWORD

Время самого сервера Zabbix (БД) остаётся в UTC — это правильно; меняется только
отображение у пользователя, включая макросы {EVENT.TIME}/{EVENT.RECOVERY.TIME}
в уведомлениях (Zabbix 7.0 раскрывает их в часовом поясе получателя).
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
TZ = os.environ.get("ZABBIX_TIMEZONE", "Europe/Samara")
if not PASSWORD:
    sys.exit("ZABBIX_PASSWORD не задан")

_id = 0
auth = None


def call(method, params=None):
    global _id, auth
    _id += 1
    headers = {"Content-Type": "application/json-rpc"}
    if auth:
        headers["Authorization"] = f"Bearer {auth}"
    payload = {"jsonrpc": "2.0", "method": method, "params": params or {}, "id": _id}
    req = urllib.request.Request(API, data=json.dumps(payload).encode(), headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            data = json.loads(resp.read().decode())
    except urllib.error.URLError as exc:
        sys.exit(f"Нет связи с Zabbix API {API}: {exc}")
    if "error" in data:
        raise RuntimeError(f"{method}: {data['error'].get('data') or data['error'].get('message')}")
    return data["result"]


def main():
    global auth
    version = call("apiinfo.version")
    auth = call("user.login", {"username": USER, "password": PASSWORD})
    users = call("user.get", {"output": ["userid", "username", "timezone"], "filter": {"username": USER}})
    if not users:
        sys.exit(f"Пользователь {USER} не найден")
    uid = users[0]["userid"]
    old = users[0].get("timezone", "default")
    print(f"API {version}: {USER} timezone было: {old}")
    if old != TZ:
        call("user.update", {"userid": uid, "timezone": TZ})
    new = call("user.get", {"output": ["timezone"], "userids": [uid]})[0].get("timezone")
    print(f"{USER} timezone теперь: {new}")
    if new != TZ:
        sys.exit(1)
    call("user.logout")
    print("Готово. Проверка: Мониторинг → Проблемы (время местное); Alerts → Media types → AccessDesk Email → Test — в письме должно быть время Самары (UTC+4).")


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as exc:
        sys.exit(f"Ошибка Zabbix API: {exc}")
