# Wazuh 4.14 (single-node) — мониторинг безопасности AccessDesk

Wazuh — система мониторинга безопасности: агенты на ВМ собирают события
(FIM — контроль целостности файлов, логи, процессы, инвентарь), менеджер
применяет правила и пишет алерты, indexer их хранит, dashboard показывает.
В отличие от Zabbix (доступность/метрики) Wazuh отвечает на вопрос
«что подозрительного произошло».

## Память: WSL расширен

До Wazuh WSL2 был ограничен 9 ГБ RAM / 2 ГБ swap — под Zabbix + k3s + Jenkins +
Nexus этого едва хватало. В `%USERPROFILE%\.wslconfig`:

```ini
[wsl2]
nestedVirtualization=true
memory=13GB
processors=8
swap=4GB
```

Бэкап старого файла: `%USERPROFILE%\.wslconfig.backup-accessdesk-<дата>`.
Применяется после `wsl --shutdown` из Windows PowerShell и повторного входа.
После перезапуска: `free -h` → **12Gi total, 11Gi available, 4.0Gi swap**.
Контейнеры (Jenkins, Nexus, Zabbix) и ВМ поднимаются заново: Docker-контейнеры
с `restart: unless-stopped` — сами; ВМ — `bash scripts/up.sh` и
`sudo virsh start <имя>` (autostart не настроен); k3s стартует на ВМ сам,
кластер готов через 1–2 минуты (`no route to host` в первые секунды — норма).

## Стек Wazuh (на хосте WSL, Docker Compose)

Официальный `wazuh-docker` тег **v4.14.12**, каталог `~/wazuh-docker` (вне
репозитория AccessDesk). Установка — `tools/wazuh/setup.sh`:

1. `git clone --depth 1 --branch v4.14.12 https://github.com/wazuh/wazuh-docker.git`
2. `sudo sysctl -w vm.max_map_count=262144` (нужно indexer/OpenSearch)
3. `docker compose -f generate-indexer-certs.yml run --rm generator` — TLS-сертификаты
4. `docker compose up -d`

Контейнеры `single-node-wazuh.manager-1`, `single-node-wazuh.indexer-1`,
`single-node-wazuh.dashboard-1` — Up. Порты хоста: 1514/1515 (агенты),
55000 (API), 9200 (indexer), **443 → dashboard** (внутри 5601).

- Dashboard: https://localhost:443 (самоподписанный сертификат), логин
  `admin`, пароль по умолчанию из compose (`SecretPassword`) — **дефолт для
  лаборатории, в production сменить**; также дефолтные `kibanaserver`,
  `wazuh-wui` в compose. Для боевого использования — перевыпустить.
- Требует памяти ~3 ГБ (indexer heap 1 ГБ); поэтому WSL расширен до 13 ГБ.

## Агенты на 4 ВМ

Роль `infra/ansible/roles/wazuh_agent` (плейбук `site-wazuh-agent.yml`):

- ставит `gnupg`, скачивает ключ `https://packages.wazuh.com/key/GPG-KEY-WAZUH`
  (ASCII-броня) и преобразует его `gpg --dearmor` в
  `/usr/share/keyrings/wazuh.gpg` (**важно:** без dearmor apt ругался
  `NO_PUBKEY 96B3EE5F29111145` и «repository is not signed» — первая версия
  роли копировала броню как есть);
- добавляет `deb [signed-by=...] https://packages.wazuh.com/4.x/apt/ stable main`;
- ставит `wazuh-agent` (4.14.12-1) с переменными
  `WAZUH_MANAGER=192.168.122.1`, `WAZUH_REGISTRATION_SERVER=192.168.122.1`,
  `WAZUH_AGENT_NAME=<имя ВМ>` — агент сам регистрируется на менеджере (authd,
  порт 1515) и прописывает адрес менеджера в `ossec.conf`;
- включает и запускает `wazuh-agent`.

Проверено: все 4 агента `Active` на менеджере:

```
ID: 001, Name: k3s-w-01,  IP: any, Active
ID: 002, Name: k3s-w-02,  IP: any, Active
ID: 003, Name: k3s-cp-01, IP: any, Active
ID: 004, Name: data-01,   IP: any, Active
ID: 000, Name: wazuh.manager (server), IP: 127.0.0.1, Active/Local
```

Порты 1514/1515 с каждой ВМ доступны (`wazuh1514:ok`, `wazuh1515:ok`).

Во время регистрации в логе была запись
`wazuh-remoted: WARNING: (1408): Invalid ID 003 for the source ip: '172.22.0.1' (name 'unknown')` —
первое подключение агента пришло через Docker-шлюз, пока менеджер ещё не
перечитал `client.keys`; после применения ключей все агенты `Active`, и
предупреждение не повторяется. Агенты зарегистрированы с `IP: any`, поэтому
Docker-NAT (источник виден как `172.22.0.1`) их не ломает.

## Инцидент: k3s-cp-01 стал Disconnected (и почему)

После FIM-демо агент `k3s-cp-01` перешёл в `Disconnected`, `systemctl
is-active wazuh-agent` → `inactive`. Причина: агента перезапустили командой
`/var/ossec/bin/wazuh-control restart` **через Ansible**. Дочерние процессы
(`wazuh-agentd`, `wazuh-syscheckd`…) остались в cgroup SSH-сессии Ansible;
когда сессия закрылась, systemd отправил им SIGTERM (в логе агента:
`SIGNAL [(15)-(Terminated)] Received. Exit Cleaning...` в 13:39:57–13:40:02).
Штатный юнит `wazuh-agent` при этом остался `inactive`, автозапуска не было.

**Правило: перезапускать агента только через systemd:**
`ansible k3s-cp-01 -b -m systemd -a 'name=wazuh-agent state=restarted'`.
`wazuh-control restart` допустим только в интерактивной root-сессии на самой ВМ.
Лечение: `systemd state=started` (или перезагрузка ВМ) → агент сам
переподключается, статус в `agent_control -l` снова `Active`.

## FIM real-time

По умолчанию syscheck сканирует `/etc` раз в 12 часов (`frequency 43200`),
поэтому изменение `/etc/hosts` сразу не видно. Для демо включаем real-time
через центральный `agent.conf` группы `default`
(`tools/wazuh/agent.conf`, `<directories realtime="yes" report_changes="yes"
check_all="yes">/etc/hosts</directories>`); менеджер раздаёт его агентам,
агент перечитывает merged-конфиг при перезапуске. `tools/wazuh/fim-demo.sh`
делает всё: кладёт конфиг, перезапускает менеджера и агента через systemd,
меняет `/etc/hosts`, ждёт алерты FIM (`rule.id` 550/553/554) в
`/var/ossec/logs/alerts/alerts.json`.

## Управляемая атака

Проверка алертов по `data-01`: SSH-перебор с несуществующим пользователем
(`for i in $(seq 1 10); do ssh -o BatchMode=yes -o ConnectTimeout=2
no_such_user@192.168.122.134 true; done`) → правила 5710/5712; фильтр
дашборда по умолчанию был на `agent.id: 003`, поэтому атака на `data-01`
(агент 004) не отображалась — нужно менять фильтр.

## Дальше

- **FIM**: прогнать `fim-demo.sh` и сохранить вывод (алерты 550/553/554).
- **Своё правило** корреляции и/или Active Response.
- **Отчёт**: `docs/demos/wazuh-attack.md` с фактами (время, rule.id, агент).
- Сменить дефолтные пароли Wazuh (admin, kibanaserver, wazuh-wui).

## Ограничения

- Single-node: отказ хоста WSL или контейнера indexer выключает Wazuh.
- Пароли по умолчанию из официального compose не менялись (лаборатория).
- Агенты без TLS-аутентификации событий между агентом и менеджером (классика
  4.14: шифрование трафика по умолчанию есть, но сертификат агента не проверяется
  без доп. настройки).
