#!/usr/bin/env python3
"""Wazuh integratord -> Telegram (stdlib only, без requests).

Аргументы (их передаёт wazuh-integratord):
  argv[1] — путь к JSON-файлу алерта
  argv[2] — api_key из ossec.conf (не используется)
  argv[3] — hook_url из ossec.conf (не используется)

Секреты берутся из окружения контейнера wazuh.manager (передаются через
~/wazuh-docker/single-node/.env + docker-compose.yml, в Git AccessDesk не попадают):
  WAZUH_TG_TOKEN   токен бота
  WAZUH_TG_CHAT    chat_id
  WAZUH_TG_PROXY   http://172.22.0.1:7890 (Koala Clash на Windows; порт может меняться)
"""
import json
import os
import sys
import urllib.request

LOG = "/var/ossec/logs/integrations.log"


def log(msg):
    try:
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(msg + "\n")
    except OSError:
        pass


def main():
    token = os.environ.get("WAZUH_TG_TOKEN", "")
    chat = os.environ.get("WAZUH_TG_CHAT", "")
    proxy = os.environ.get("WAZUH_TG_PROXY", "")
    if not token or not chat:
        log("telegram: WAZUH_TG_TOKEN/WAZUH_TG_CHAT не заданы")
        return 1
    with open(sys.argv[1], encoding="utf-8") as fh:
        alert = json.load(fh)
    rule = alert.get("rule", {})
    agent = alert.get("agent", {})
    sc = alert.get("syscheck", {})
    lines = [
        "🚨 Wazuh: " + str(rule.get("description", "")),
        f"Уровень: {rule.get('level')}  Rule: {rule.get('id')}",
        f"Агент: {agent.get('name', '?')} ({agent.get('id', '?')})",
    ]
    if sc.get("path"):
        lines.append(f"Файл: {sc['path']} ({sc.get('event', '?')}, {sc.get('mode', '?')})")
    if sc.get("diff"):
        lines.append("Изменение:\n" + str(sc["diff"])[:3000])
    lines.append(str(alert.get("timestamp", "")))
    text = "\n".join(lines)[:4000]
    data = json.dumps({"chat_id": chat, "text": text, "disable_web_page_preview": True}).encode()
    url = f"https://api.telegram.org/bot{token}/sendMessage"
    if proxy:
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({"https": proxy, "http": proxy}))
    else:
        opener = urllib.request.build_opener()
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"})
    try:
        with opener.open(req, timeout=15) as resp:
            body = resp.read().decode("utf-8", "replace")
        log(f"telegram: ok rule={rule.get('id')} resp={body[:120]}")
        return 0
    except Exception as exc:  # noqa: BLE001 — интегратор должен увидеть ошибку в логе
        log(f"telegram: ERROR rule={rule.get('id')} {exc}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
