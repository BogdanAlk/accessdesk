#!/usr/bin/env python3
"""Настройка Zabbix 7.0 под стенд AccessDesk через JSON-RPC API.

Запускать на хосте WSL (python3 есть):
    ZABBIX_PASSWORD='<пароль Admin>' python3 tools/zabbix/setup.py

Переменные:
    ZABBIX_URL       по умолчанию http://localhost:8085
    ZABBIX_USER      по умолчанию Admin
    ZABBIX_PASSWORD  обязательна (пароль пользователя Admin в Zabbix UI)

Скрипт идемпотентен: существующие хосты/элементы/триггеры не дублируются.
Создаёт:
  * группу хостов AccessDesk;
  * 4 хоста (k3s-cp-01, k3s-w-01, k3s-w-02, data-01) с агентом на 192.168.122.x:10050
    и привязанным шаблоном Linux by Zabbix agent 2 (если он есть в Zabbix);
  * хост accessdesk-ingress без интерфейса — веб-сценарий GET /login с
    заголовком Host: accessdesk.local, ожидаемый код 200;
  * триггер на сбой веб-сценария;
  * элементы net.tcp.service на data-01 (5432, 6379) и триггеры на них;
  * элементы systemd.unit.info на k3s-узлах (k3s / k3s-agent) и триггеры
    (если systemd-плагин агента доступен; иначе — предупреждение).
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
AGENT_PORT = 10050
AGENTS = {
    "k3s-cp-01": "192.168.122.228",
    "k3s-w-01": "192.168.122.187",
    "k3s-w-02": "192.168.122.54",
    "data-01": "192.168.122.134",
}
# Ingress по HTTPS (самоподписанный сертификат для accessdesk.local).
# Zabbix-server ходит по имени accessdesk.local — оно прописано ему в
# extra_hosts (tools/zabbix/compose.yaml) → IP cp-01.
INGRESS_URL = "https://accessdesk.local/login"
INGRESS_HOST_HEADER = "accessdesk.local"
INGRESS_HOST = "accessdesk-ingress"
SCENARIO = "AccessDesk ingress login"
SCENARIO_INTERVAL = "30s"
SYSTEMD_UNITS = {
    "k3s-cp-01": "k3s.service",
    "k3s-w-01": "k3s-agent.service",
    "k3s-w-02": "k3s-agent.service",
}
TCP_PORTS_ON_DATA_01 = {"PostgreSQL на data-01 (порт 5432)": 5432, "Redis на data-01 (порт 6379)": 6379}

_id = 0
auth = None


def call(method, params=None, **kw):
    global _id, auth
    _id += 1
    payload = {"jsonrpc": "2.0", "method": method, "params": params or {}, "id": _id}
    headers = {"Content-Type": "application/json-rpc"}
    if auth:
        # Zabbix 7.0 принимает токен сессии в заголовке Authorization: Bearer.
        headers["Authorization"] = f"Bearer {auth}"
    body = json.dumps(payload).encode()
    req = urllib.request.Request(API, data=body, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            data = json.loads(resp.read().decode())
    except urllib.error.URLError as exc:
        sys.exit(f"Нет связи с Zabbix API {API}: {exc}")
    if "error" in data:
        raise RuntimeError(f"{method}: {data['error'].get('data') or data['error'].get('message')}")
    return data["result"]


def login():
    global auth
    # apiinfo.version по правилам Zabbix вызывается без авторизации,
    # поэтому сначала узнаём версию, а потом логинимся.
    version = call("apiinfo.version")
    res = call("user.login", {"username": USER, "password": PASSWORD})
    auth = res["sessionid"] if isinstance(res, dict) else res
    print(f"API {version}: вход выполнен как {USER}")


def ensure_group():
    got = call("hostgroup.get", {"filter": {"name": GROUP}})
    if got:
        return got[0]["groupid"]
    return call("hostgroup.create", {"name": GROUP})["groupids"][0]


def pick_linux_template():
    res = call("template.get", {"output": ["templateid", "name"], "search": {"name": "Linux by Zabbix agent"}})
    names = {t["name"]: t["templateid"] for t in res}
    for preferred in ("Linux by Zabbix agent 2", "Linux by Zabbix agent", "Linux by Zabbix agent active"):
        if preferred in names:
            return names[preferred], preferred
    return None, None


def ensure_host(name, interface_ip, groupid, templateid, template_name):
    existing = call("host.get", {"output": ["hostid", "host"], "filter": {"host": name}})
    if existing:
        hostid = existing[0]["hostid"]
        action = "уже есть"
    else:
        params = {
            "host": name,
            "name": name,
            "groups": [{"groupid": groupid}],
            "tags": [{"tag": "project", "value": "accessdesk"}],
        }
        if interface_ip:
            params["interfaces"] = [{
                "type": 1,
                "main": 1,
                "useip": 1,
                "ip": interface_ip,
                "dns": "",
                "port": str(AGENT_PORT),
            }]
        if templateid:
            params["templates"] = [{"templateid": templateid}]
        hostid = call("host.create", params)["hostids"][0]
        action = "создан"
    print(f"  хост {name} ({interface_ip or 'без интерфейса'}): {action}"
          + (f", шаблон {template_name}" if templateid else ", без шаблона"))
    return hostid


def ensure_web_scenario(hostid):
    got = call("httptest.get", {"output": ["httptestid", "name"], "hostids": hostid, "filter": {"name": SCENARIO}})
    if got:
        # Ingress теперь HTTPS (самоподписанный сертификат): обновляем существующий
        # сценарий на https и отключаем проверку сертификата (лаборатория).
        step = call("httptest.get", {"output": ["httptestid"], "selectSteps": "extend",
                                     "httptestids": [got[0]["httptestid"]]})[0]["steps"][0]
        # httptest.update со steps требует полный объект шага, а не только url
        step_new = {k: step[k] for k in ("httpstepid", "name", "no", "url", "status_codes",
                                         "timeout", "required") if k in step}
        step_new["url"] = INGRESS_URL
        step_new["follow_redirects"] = 1
        call("httptest.update", {
            "httptestid": got[0]["httptestid"],
            "steps": [step_new],
            "verify_peer": 0,
            "verify_host": 0,
        })
        print(f"  веб-сценарий «{SCENARIO}» обновлён: GET {INGRESS_URL}, verify_peer=0, verify_host=0")
        return got[0]["httptestid"]
    params = {
        "name": SCENARIO,
        "hostid": hostid,
        "delay": SCENARIO_INTERVAL,
        "retries": 1,
        "agent": "Zabbix",
        "verify_peer": 0,
        "verify_host": 0,
        "steps": [{
            "name": "GET /login",
            "no": 1,
            "url": INGRESS_URL,
            "headers": [{"name": "Host", "value": INGRESS_HOST_HEADER}],
            "status_codes": "200",
            "timeout": "5s",
            "required": "",
        }],
    }
    rid = call("httptest.create", params)["httptestids"][0]
    print(f"  веб-сценарий «{SCENARIO}» создан: GET {INGRESS_URL} (Host: {INGRESS_HOST_HEADER}), ждём 200")
    return rid


def ensure_trigger(description, expression, priority=4, manual_close=True):
    got = call("trigger.get", {"output": ["triggerid"], "filter": {"description": description}, "limit": 1})
    if got:
        print(f"  триггер «{description}» уже есть")
        return got[0]["triggerid"]
    params = {
        "description": description,
        "expression": expression,
        "priority": priority,
        "manual_close": 1 if manual_close else 0,
    }
    tid = call("trigger.create", params)["triggerids"][0]
    print(f"  триггер «{description}» создан: {expression}")
    return tid


def ensure_item(hostid, name, key, value_type=3, trigger_expression=None, trigger_desc=None, priority=4):
    got = call("item.get", {"output": ["itemid"], "hostids": hostid, "filter": {"key_": key}})
    if got:
        itemid = got[0]["itemid"]
        print(f"  элемент «{name}» уже есть")
    else:
        # Пассивные проверки Zabbix agent требуют interfaceid (интерфейс хоста),
        # а не только hostid.
        ifaces = call("hostinterface.get", {"hostids": hostid, "output": ["interfaceid", "type", "main"]})
        if not ifaces:
            print(f"  ВНИМАНИЕ: у хоста нет интерфейса, элемент «{name}» не создать")
            return None
        interfaceid = ifaces[0]["interfaceid"]
        params = {
            "hostid": hostid,
            "interfaceid": interfaceid,
            "name": name,
            "key_": key,
            "type": 0,  # Zabbix agent (пассивный)
            "value_type": value_type,
            "delay": "30s",
            "history": "7d",
        }
        # Текстовым элементам (value_type=1, Character) тренды не хранятся.
        if value_type in (0, 3):  # numeric float / unsigned
            params["trends"] = "90d"
        try:
            itemid = call("item.create", params)["itemids"][0]
            print(f"  элемент «{name}» создан: {key}")
        except RuntimeError as exc:
            print(f"  ВНИМАНИЕ: элемент «{name}» ({key}) создать не удалось: {exc}")
            return None
    if trigger_expression and trigger_desc:
        try:
            ensure_trigger(trigger_desc, trigger_expression, priority=priority)
        except RuntimeError as exc:
            print(f"  ВНИМАНИЕ: триггер «{trigger_desc}» создать не удалось: {exc}")
    return itemid


def main():
    login()
    groupid = ensure_group()
    templateid, template_name = pick_linux_template()
    if not templateid:
        print("ВНИМАНИЕ: шаблон Linux by Zabbix agent* не найден — хосты созданы без шаблона")

    print("Хосты с агентом:")
    hostids = {}
    for name, ip in AGENTS.items():
        hostids[name] = ensure_host(name, ip, groupid, templateid, template_name)

    print("Хост веб-мониторинга:")
    ingress_hostid = ensure_host(INGRESS_HOST, None, groupid, None, None)
    ensure_web_scenario(ingress_hostid)
    ensure_trigger(
        f"Веб-сценарий «{SCENARIO}» не проходит",
        f"last(/{INGRESS_HOST}/web.test.fail[{SCENARIO}])<>0",
        priority=5,
    )

    print("Порты на data-01:")
    for label, port in TCP_PORTS_ON_DATA_01.items():
        key = f"net.tcp.service[tcp,,{port}]"
        ensure_item(
            hostids["data-01"], label, key, value_type=3,
            trigger_expression=f"last(/data-01/{key})=0",
            trigger_desc=f"{label} недоступен", priority=4,
        )

    print("systemd-юниты k3s:")
    for host, unit in SYSTEMD_UNITS.items():
        key = f"systemd.unit.info[{unit},ActiveState]"
        ensure_item(
            hostids[host], f"{unit}: ActiveState", key, value_type=1,
            trigger_expression=f'last(/{host}/{key})<>"active"',
            trigger_desc=f"{unit} на {host} не active", priority=4,
        )

    call("user.logout")
    print("\nГотово. Открой Data collection → Hosts и Monitoring → Problems.")


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as exc:
        sys.exit(f"Ошибка Zabbix API: {exc}")
