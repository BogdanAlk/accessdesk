#!/usr/bin/env python3
"""Отчёт по событиям Zabbix за период: проблемы, восстановления, письма.

Читает только (event.get, alert.get, mediatype.get), ничего не меняет.
Запуск:
    read -rsp 'Пароль Zabbix Admin: ' ZABBIX_PASSWORD; echo; export ZABBIX_PASSWORD
    python3 tools/zabbix/incident_report.py --minutes 60
    unset ZABBIX_PASSWORD

Выводит время событий в UTC и Europe/Samara, статус алертов (письмо
отправлено/ошибка), тему письма. Удобно для postmortem после управляемой аварии.
"""
import argparse
import datetime as dt
import json
import os
import sys
import time
import urllib.error
import urllib.request
from zoneinfo import ZoneInfo

URL = os.environ.get("ZABBIX_URL", "http://localhost:8085").rstrip("/")
API = URL + "/api_jsonrpc.php"
USER = os.environ.get("ZABBIX_USER", "Admin")
PASSWORD = os.environ.get("ZABBIX_PASSWORD")
if not PASSWORD:
    sys.exit("ZABBIX_PASSWORD не задан")
TZ = ZoneInfo("Europe/Samara")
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
        with urllib.request.urlopen(req, timeout=30) as resp:
            data = json.loads(resp.read().decode())
    except urllib.error.URLError as exc:
        sys.exit(f"Нет связи с Zabbix API {API}: {exc}")
    if "error" in data:
        raise RuntimeError(f"{method}: {data['error'].get('data') or data['error'].get('message')}")
    return data["result"]


def fmt(clock):
    utc = dt.datetime.fromtimestamp(int(clock), dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
    local = dt.datetime.fromtimestamp(int(clock), TZ).strftime("%Y-%m-%d %H:%M:%S %Z")
    return f"{utc} | {local}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--minutes", type=int, default=60, help="за сколько последних минут показать события")
    args = ap.parse_args()

    global auth
    auth = call("user.login", {"username": USER, "password": PASSWORD})

    time_from = int(time.time()) - args.minutes * 60
    events = call("event.get", {
        "source": 0,
        "object": 0,
        "time_from": time_from,
        "output": ["eventid", "clock", "value", "name", "severity", "r_eventid", "triggerid"],
        "selectHosts": ["host", "name"],
        "sortfield": "clock",
        "sortorder": "ASC",
    })
    print(f"=== События триггеров за {args.minutes} мин (UTC | Europe/Samara) ===")
    if not events:
        print("событий нет")
        return
    names = {}
    for ev in events:
        kind = "PROBLEM " if ev["value"] == "1" else "RESOLVED"
        hosts = ", ".join(h.get("name") or h.get("host", "?") for h in ev.get("hosts", []))
        print(f"{fmt(ev['clock'])}  {kind}  sev={ev['severity']}  host=[{hosts}]  {ev['name']}  (eventid={ev['eventid']})")
        names[ev["eventid"]] = ev["name"]

    ids = [e["eventid"] for e in events]
    alerts = call("alert.get", {
        "eventids": ids,
        "output": ["alertid", "eventid", "clock", "status", "error", "mediatypeid", "sendto", "subject", "alerttype"],
        "sortfield": "clock",
        "sortorder": "ASC",
    })
    mt = {m["mediatypeid"]: m["name"] for m in call("mediatype.get", {"output": ["mediatypeid", "name"]})}
    print("\n=== Алерты (попытки отправки) ===")
    if not alerts:
        print("алертов нет")
    status = {"0": "not sent", "1": "SENT", "2": "FAILED", "3": "pending"}
    for a in alerts:
        print(f"{fmt(a['clock'])}  {status.get(a['status'], a['status'])}  media={mt.get(a['mediatypeid'], a['mediatypeid'])}"
              f"  to={a['sendto']}  subject={a.get('subject', '')!r}")
        if a.get("error"):
            print(f"    error: {a['error']}")
        print(f"    eventid={a['eventid']}  {names.get(a['eventid'], '')}")
    print("\nПроверка глазами: время PROBLEM и RESOLVED — из Zabbix, время получения писем — по факту в ящике.")


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as exc:
        sys.exit(f"Ошибка Zabbix API: {exc}")
