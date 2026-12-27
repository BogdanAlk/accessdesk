# Wazuh: FIM и управляемая атака SSH (2026-12-27)

Время в выводах Zabbix/Wazuh — UTC; локальное самарское = UTC+4.

## Стенд

Wazuh 4.14.12 single-node на хосте WSL (Docker Compose, вне k3s):
`wazuh.manager` (порты 1514/1515/55000), `wazuh.indexer` (9200),
`wazuh.dashboard` (443 → 5601). Агенты `wazuh-agent` 4.14.12-1 на 4 ВМ,
авторегистрация на `192.168.122.1:1515` (`WAZUH_MANAGER=192.168.122.1`),
все `Active` (ID 001–004). Подробности — `docs/wazuh.md`.

## 1. FIM real-time: изменение /etc/hosts

По умолчанию syscheck сканирует `/etc` раз в 12 часов (`frequency 43200`),
поэтому первое изменение `/etc/hosts` (13:39 UTC) алерта не дало. Для демо
через центральный `agent.conf` группы `default` (`tools/wazuh/agent.conf`)
включён real-time на `/etc/hosts`:

```xml
<agent_config>
  <syscheck>
    <directories realtime="yes" report_changes="yes" check_all="yes">/etc/hosts</directories>
  </syscheck>
</agent_config>
```

`tools/wazuh/fim-demo.sh`: копирует конфиг менеджеру, `docker compose restart
wazuh.manager`, ждёт все агенты `Active`, перезапускает агента на `k3s-cp-01`
**через systemd** (`systemctl restart wazuh-agent`), дописывает строку в
`/etc/hosts` и ждёт алерт.

Изменение: **13:48:43 UTC**; алерт в `/var/ossec/logs/alerts/alerts.json`
(и в дашборде → Security events, агент `k3s-cp-01`, ID 003):

| Поле | Значение |
|---|---|
| rule.id | **550** |
| rule.level | **7** |
| description | `Integrity checksum changed.` |
| MITRE | T1565.001 Stored Data Manipulation (Impact) |
| mode | realtime |
| path | `/etc/hosts` |
| changed attributes | size, mtime, md5, sha1, sha256 |
| size | 267 → 317 байт |
| diff | `10a11` → `> # wazuh fim realtime Sun Dec 27 13:48:43 UTC 2026` |

Фрагмент алерта:

```json
"rule":{"level":7,"description":"Integrity checksum changed.","id":"550",
        "mitre":{"id":["T1565.001"],"tactic":["Impact"],"technique":["Stored Data Manipulation"]}}
"agent":{"id":"003","name":"k3s-cp-01","ip":"192.168.122.228"}
"syscheck":{"path":"/etc/hosts","mode":"realtime","size_before":"267","size_after":"317",
 "diff":"10a11\n> # wazuh fim realtime Sun Dec 27 13:48:43 UTC 2026\n"}
```

То есть Wazuh не просто заметил изменение, но и показал **что именно**
дописано (благодаря `report_changes="yes"`), с хешами до/после.

## 2. Управляемая атака: перебор SSH с несуществующим пользователем

Команда на хосте WSL (источник — шлюз `192.168.122.1`, агент `data-01` ID 004):

```bash
for i in $(seq 1 10); do
  ssh -o BatchMode=yes -o ConnectTimeout=2 no_such_user@192.168.122.134 true 2>/dev/null
done
```

Результат — в `alerts.json` (13:40:33–13:40:35 UTC, до настройки FIM):

| Время UTC | rule.id | Уровень | Описание |
|---|---|---:|---|
| 13:40:33.36x–13:40:35.36x | **5710** (firedtimes 2–9) | 5 | `sshd: Attempt to login using a non-existent user` |
| 13:40:35.363 | **5712** (firedtimes 1) | **10** | `sshd: brute force trying to get access to the system. Non existent user.` (frequency 8) |

- 5710: MITRE T1110.001 (Password Guessing, Credential Access) и T1021.004 (SSH,
  Lateral Movement); в алерте `data.srcuser=no_such_user`, `srcip=192.168.122.1`.
- 5712: MITRE **T1110 Brute Force** (Credential Access); в `previous_output` —
  восемь строк `Invalid user no_such_user from 192.168.122.1`.
- В дашборде эти алерты видны при фильтре `agent.id: 004` (data-01);
  фильтр по умолчанию был `agent.id: 003`, поэтому сначала их не было видно.

## 3. Побочное наблюдение: агент стал Disconnected — разбор

После FIM-демо `k3s-cp-01` (ID 003) стал `Disconnected`, `systemctl
is-active wazuh-agent` → `inactive`. Причина: агента перезапустили
`/var/ossec/bin/wazuh-control restart` **через Ansible**; дочерние процессы
(`wazuh-agentd`, `wazuh-syscheckd`…) остались в cgroup SSH-сессии Ansible,
и при её закрытии systemd послал им SIGTERM (`SIGNAL [(15)-(Terminated)]
Received`, 13:39:57–13:40:02 UTC). Юнит `wazuh-agent` при этом остался
`inactive`.

Лечение и правило: перезапускать только через systemd —
`ansible k3s-cp-01 -b -m systemd -a 'name=wazuh-agent state=started|restarted'`.
После `state=started` в 13:46:45 UTC агент снова `Active` (видно в
`agent_control -l`), повреждённых данных нет. Это хороший пример на
собеседовании: «перезапуск сервиса надо делать через service manager, а не
запуском бинарника в SSH-сессии — иначе процессы живут в чужой сессии и
умирают вместе с ней».

## 4. Что ещё в выводе

- `501`/`502` PAM, `5402` Successful sudo to ROOT, `5403` First time user executed
  sudo, `5501`/`5502` PAM session opened/closed, `5715` sshd authentication
  success — штатные события, не атаки.
- `506` Wazuh agent stopped / `503` Wazuh agent started (T1562.001 Disable or
  Modify Tools) — следствие наших перезапусков агента.
- `1408 Invalid ID ... for source ip 172.22.0.1` — при регистрации, пока
  менеджер не перечитал `client.keys`; после все зарегистрированы с `IP: any`,
  предупреждение не повторялось.

## 5. Что можно добавить

- Своё правило корреляции (например, FIM-изменение + серия 5710 → уровень 12
  и авто-действие Active Response);
- смена дефолтных паролей Wazuh (admin / kibanaserver / wazuh-wui);
- TLS-аутентификация агентов (в 4.14 классическая схема — шифрование есть,
  проверки сертификата агента нет без доп. настройки);
- алерты Wazuh в Telegram/почту через интеграции (`integratord`) — канал у нас
  уже есть у Zabbix.
