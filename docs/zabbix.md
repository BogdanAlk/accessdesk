# Мониторинг AccessDesk: Zabbix 7.0 LTS

Grafana уже была на учебном стенде VSFI, поэтому здесь мониторинг построен на
Zabbix — классическом корпоративном инструменте с агентами, триггерами и
действиями. Wazuh (мониторинг безопасности) — отдельный этап.

## Почему Zabbix вне k3s

Zabbix (сервер, веб-интерфейс и PostgreSQL для его истории) запущен в Docker
Compose на хосте WSL, отдельно от кластера k3s. Если кластер сломается,
мониторинг останется работать и сможет об этом сообщить.

```
tools/zabbix/compose.yaml
  zabbix-db      postgres:16-alpine                 том zabbix_db_data
  zabbix-server  zabbix/zabbix-server-pgsql:alpine-7.0.33   порт 10051
  zabbix-web     zabbix/zabbix-web-nginx-pgsql:alpine-7.0.33  порт 8085 -> 8080
```

- UI: http://localhost:8085
- Пароль администратора задан при первом входе; в Git не хранится.
- Память: DB 256 МБ, server 512 МБ, web 384 МБ (лимиты в compose).

## Агенты на всех ВМ

Роль `infra/ansible/roles/zabbix_agent` (плейбук `site-zabbix.yml`):

- ставит официальный `zabbix-agent2` 7.0 для Ubuntu 24.04 из репозитория Zabbix;
- в `/etc/zabbix/zabbix_agent2.conf`: `Server=192.168.122.1`,
  `ServerActive=192.168.122.1`, `Hostname=<имя ВМ>`;
- включает службу; при изменении конфига — handler перезапуска.

Агент — пассивная проверка: Zabbix-сервер сам ходит на `192.168.122.x:10050`.
Установлен на `k3s-cp-01`, `k3s-w-01`, `k3s-w-02`, `data-01`; все четыре
`active` и отвечают на порту 10050.

## Настройка через API (инфраструктура как код)

`tools/zabbix/setup.py` — идемпотентный скрипт (JSON-RPC API Zabbix 7.0):

- группа хостов `AccessDesk`;
- 4 хоста с агентом и шаблоном «Linux by Zabbix agent»;
- хост `accessdesk-ingress` без интерфейса — для веб-сценария;
- веб-сценарий «AccessDesk ingress login»: `GET http://192.168.122.228/login`
  с заголовком `Host: accessdesk.local`, ожидаемый код 200, раз в 30 с;
- триггер на сбой сценария: `last(/accessdesk-ingress/web.test.fail[AccessDesk ingress login])<>0`;
- на `data-01`: элементы `net.tcp.service[tcp,,5432]` и `net.tcp.service[tcp,,6379]`
  с триггерами «= 0 → недоступен»;
- на k3s-узлах: `systemd.unit.info[k3s.service,ActiveState]` (cp) и
  `systemd.unit.info[k3s-agent.service,ActiveState]` (w-01, w-02) с триггерами
  «<> active».

Запуск (пароль вводится в терминале, в файлы не попадает):

```
read -rsp 'Пароль Zabbix Admin: ' ZABBIX_PASSWORD; echo; export ZABBIX_PASSWORD
python3 tools/zabbix/setup.py
unset ZABBIX_PASSWORD
```

## Уведомления

`tools/zabbix/notify_setup.py`:

- тип медиа **AccessDesk Email** — SMTP Mail.ru `smtp.mail.ru:465`, SSL/TLS,
  аутентификация обычным паролем (используется пароль приложения Mail.ru),
  адрес отправителя и получателя — сам ящик; темы/тексты писем на русском
  (Problem/Resolved);
- действие **AccessDesk: notify Admin** — все проблемы хостов группы
  `AccessDesk` → письмо пользователю `Admin` (mediatypeid 0 = все доступные
  ему media-типы), уведомление о восстановлении — notify all involved;
- telegram-канал: официальный шаблон `media_telegram.yaml` импортируется
  через `configuration.import`, тип медиа **Telegram** включён. Напрямую
  `api.telegram.org` из сети стенда недоступен (таймаут, код 000; DNS иногда
  отдаёт только IPv6), поэтому в вебхук записан параметр
  `http_proxy = http://172.23.240.1:7890` — прокси Koala Clash (mihomo) на
  Windows, WSL-шлюз `172.23.240.1` (адрес брать из `ip route show default`,
  он может смениться после перезапуска WSL). В Koala Clash нужны включённый
  прокси и **Allow LAN**; порт 7890/7891. Получатель — учебная **группа**
  Telegram: бот добавлен в группу, в ней написано `/start`. chat_id группы
  задаётся переменной `TELEGRAM_CHAT_ID` и в репозитории не публикуется.
  Проверено через прокси: `getMe` → `ok: true`, `getUpdates` показывает
  сообщения группы.
- `TELEGRAM_PROXY` в `notify_setup.py` записывает `http_proxy` в тип медиа;
  без переменной вебхук идёт напрямую и в этой сети не работает.

Проверено: тестовое письмо Zabbix из UI доходит до ящика Mail.ru
(письмо приходит на тот же ящик, с которого отправлено). Telegram:
сообщение «AccessDesk: тест Zabbix / Проверка доставки уведомлений через
Koala Clash.» доставлено в группу «Zabbix agent».

Ограничения: почтовый ящик и отправитель один — Mail.ru может отнести письмо
к спаму/сортировке; для лаборатории достаточно. Telegram работает только
пока запущен Koala Clash с Allow LAN; если WSL получит другой шлюз, в типе
медиа Telegram надо обновить `http_proxy` (перезапуск notify_setup.py с новым
`TELEGRAM_PROXY`).

## Проверка

```
cd ~/accessdesk/tools/zabbix
docker compose ps
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:8085/
ansible all -b -m shell -a 'systemctl is-active zabbix-agent2'
```

В UI: Data collection → Hosts (доступность ZBX), Monitoring → Latest data,
Monitoring → Problems, Reports → Action log.
