# Postmortem: управляемая авария «PostgreSQL на data-01 недоступен»

Дата опыта: 2026-12-27. Время везде — **Europe/Samara (+04)**, если не сказано иное.
Мониторинг: Zabbix 7.0.33 (Docker Compose на хосте WSL, вне кластера k3s).
Артефакты: вывод `tools/zabbix/incident_report.py`, список писем в Mail.ru.

## Итог в двух строках

PostgreSQL на `data-01` остановлен в 15:16:10, Zabbix обнаружил это в 15:16:34
(**через 24 с**), письмо ушло в ту же минуту; через 27 с после этого упал
веб-сценарий (`/login` перестал отдавать 200). После возврата сервиса оба
триггера закрылись сами, проблемы длились по 1m 0s. Письма пришли на Mail.ru
по обоим каналам состояния (PROBLEM и RESOLVED), а также в Telegram.

## Хронология

| Время (+04) | Источник | Событие |
|---|---|---|
| 14:58:05 | Zabbix, 4 события | PROBLEM «Linux: System time is out of sync (diff with Zabbix server > 60s)» на четырёх ВМ — до аварии, часы ВМ отстают (см. «Открытые вопросы») |
| 15:12 | Mail.ru | письмо «Test subject / Test» — тест SMTP из UI Zabbix |
| 15:16:10 | хост WSL, `date` | начало опыта; сразу затем `ansible data-01 -b -m systemd -a 'name=postgresql state=stopped'` |
| 15:16:34 | Zabbix event 174 | **PROBLEM** `PostgreSQL на data-01 (порт 5432) недоступен`, severity High (4). Алерт: `SENT`, media `AccessDesk Email` → ящик Mail.ru |
| 15:17:01 | Zabbix event 175 | **PROBLEM** `Веб-сценарий «AccessDesk ingress login» не проходит`, severity Disaster (5). Алерт: `SENT` |
| 15:17:34 | Zabbix event 176 | **RESOLVED** PostgreSQL, длительность **1m 0s**. Алерт: `SENT` |
| 15:18 (по письму в Mail.ru) | Mail.ru | **RESOLVED** веб-сценарий: тема `RESOLVED AccessDesk за 1m 0s: Веб-сценарий …`. В выводе `incident_report.py` на момент второго отчёта (после 15:17:34) этого события ещё не было — оно пришло позже; точное время события Zabbix не зафиксировано в сохранившемся выводе |
| после 15:17:34 | хост WSL | `ansible data-01 -b -m systemd -a 'name=postgresql state=started'` (сразу после снятия отчёта) |

Письма в Mail.ru (по времени получения, локальное время):

- 15:16 — `PROBLEM AccessDesk: PostgreSQL на data-01 (порт 5432) недоступен`;
- 15:17 — `PROBLEM AccessDesk: Веб-сценарий «AccessDesk ingress login» не проходит`;
- 15:17 — `RESOLVED AccessDesk за 1m 0s: PostgreSQL на data-01 (порт 5432) недоступен`;
- 15:18 — `RESOLVED AccessDesk за 1m 0s: Веб-сценарий «AccessDesk ingress login» не проходит`.

Итого 4 письма по инциденту (2 PROBLEM + 2 RESOLVED), все от учебного
ящика стенда (SMTP Mail.ru) тому же ящику. Адреса в репозитории не
публикуются. Тестовое письмо 15:12 в счёт не идёт.

## Что именно остановили и как вернули

```
# остановка
ansible data-01 -b -m systemd -a 'name=postgresql state=stopped'
# возврат
ansible data-01 -b -m systemd -a 'name=postgresql state=started'
```

Сервис `postgresql.service` на Ubuntu — oneshot-обёртка над
`postgresql@16-main.service`; Ansible в `status` показывает `ActiveState:
active`, `SubState: exited` даже после остановки — это особенность юнита,
а реальное состояние проверяется `incident_report.py` и триггерами Zabbix.
Проверка сервиса:

```
ansible data-01 -b -m shell -a 'systemctl is-active postgresql@16-main'
```

## Цифры

| Метрика | Значение |
|---|---|
| Остановка → PROBLEM PostgreSQL | **24 с** (15:16:10 → 15:16:34) |
| PROBLEM PostgreSQL → PROBLEM веб-сценария | **27 с** |
| Остановка → PROBLEM веб-сценария (видимый пользователю симптом) | **51 с** |
| Длительность проблемы PostgreSQL | **1m 0s** (15:16:34 → 15:17:34) |
| Длительность проблемы веб-сценария | **1m 0s** (из темы письма RESOLVED) |
| Писем по инциденту | 4 (2 PROBLEM + 2 RESOLVED) |
| Статус алертов в Zabbix | `SENT` (без ошибок) |
| Задержка доставки письма | в пределах той же минуты (точные секунды получения в ящике не видны) |
| Канал с симптомом для пользователя | веб-сценарий (Disaster) |

Проверки Zabbix: элемент `net.tcp.service[tcp,,5432]` и веб-сценарий
`AccessDesk ingress login` опрашиваются раз в **30 с**; порог — одна
неудачная проверка (нет «> 2m»), поэтому обнаружение быстрое, но возможны
ложные срабатывания при единичном обрыве сети. Это осознанный выбор для
лаборатории; в production добавили бы `> 2m` и/или второй внешний пробник.

## Почему упал веб-сценарий (каскад)

`/readyz` приложения проверяет PostgreSQL и Redis (`SELECT 1`, `PING`).
Когда PostgreSQL остановлен, поды перестают проходить readiness и
выпадают из endpoint'ов Service; Traefik получает пустой список backend'ов
и отвечает 502/503. Сценарий ждёт `200` на `/login`, поэтому фиксирует
**проблему уровня «сайт не работает»**. Оба триггера — и корневая причина
(порт БД), и пользовательский симптом (веб-сценарий) — полезны:
первый показывает, что чинить, второй — что это уже видно пользователю.
Если бы проверяли только `/login`, корневую причину пришлось бы искать
в логах.

Оба триггера закрылись сами сразу после возврата PostgreSQL: Zabbix
проверяет порт и сценарий раз в 30 с, `RESOLVED` в 15:17:34 и ~15:18:0x.
Отдельного «ручного» закрытия не потребовалось.

## Что проверено

- агенты Zabbix 7.0 на 4 ВМ (`k3s-cp-01`, `k3s-w-01`, `k3s-w-02`, `data-01`) отвечают;
- веб-сценарий через Ingress с `Host: accessdesk.local` даёт 200 в норме;
- почта Mail.ru (`smtp.mail.ru:465`, SSL, пароль приложения) — письма доходят;
- Telegram (официальный вебхук, `http_proxy = http://172.23.240.1:7890` →
  Koala Clash на Windows) — тестовое сообщение доставлено в учебную группу
  Telegram (chat_id задаётся в переменной окружения, в репозитории не хранится);
- действие `AccessDesk: notify Admin` шлёт по всем media-типам пользователя
  Admin (e-mail + Telegram) и уведомляет о восстановлении.

## Открытые вопросы (что не закрыто)

1. **Рассинхрон времени на ВМ.** Задолго до аварии Zabbix зафиксировал 4
   PROBLEM «System time is out of sync (> 60s)» (14:58:05) — часы ВМ
   отставали от Zabbix-сервера; раньше это же ломало `apt update`
   («Release file … is not valid yet»). На момент составления отчёта
   эти события не закрыты: нужно выполнить на ВМ `chronyc -a makestep`
   (или временно `date -u -s` с хоста) и добавить в `/etc/chrony/chrony.conf`
   `makestep 1.0 3`, чтобы chrony делал step после загрузки/сна при большом
   расхождении. Проверка: `ansible all -b -m shell -a 'date -u +%H:%M:%S'`
   против `date -u` хоста; в UI `Monitoring → Problems` строк time-sync
   быть не должно.
2. **Время в теле писем — UTC.** В письме «Проблема началась 2026.12.27
   11:16:34», тогда как событие в UI/отчёте — 15:16:34 +04. Макросы
   `{EVENT.TIME}` рендерятся в часовом поясе пользователя Zabbix (похоже,
   сейчас default/UTC). Лечится: Users → Admin → Timezone = Europe/Samara
   (или системный TZ Zabbix-сервера). В отчёте `incident_report.py`
   показываются оба времени, поэтому расхождение видно.
3. **Порог триггеров — одна проверка.** При кратковременном обрыве сети
   возможен ложный PROBLEM; для production — `> 2m` и/или подтверждение
   двумя независимыми проверками.
4. **Зависимость от прокси.** Telegram работает, пока запущен Koala Clash
   с Allow LAN и шлюз WSL — `172.23.240.1`; после перезапуска WSL шлюз может
   стать другим — обновить `http_proxy` в типе медиа Telegram
   (`TELEGRAM_PROXY` + `notify_setup.py`).
5. **Почта самому себе.** Отправитель и получатель — один ящик Mail.ru;
   письма могут попадать в «Спам»/«Рассылки». Для лаборатории достаточно.

## Воспроизведение

```
# окно 2: смотрим события/алерты
cd ~/accessdesk
python3 tools/zabbix/incident_report.py --minutes 20

# окно 1: авария
date '+%Y-%m-%d %H:%M:%S %Z'
cd ~/accessdesk/infra/ansible
ansible data-01 -b -m systemd -a 'name=postgresql state=stopped'
sleep 70
# ... incident_report.py --minutes 20 → PROBLEM (порт 5432) + PROBLEM (веб-сценарий)
ansible data-01 -b -m systemd -a 'name=postgresql state=started'
sleep 70
# ... incident_report.py --minutes 20 → RESOLVED обоих
```

Пароль Zabbix Admin вводится через `read -rsp` в переменную
`ZABBIX_PASSWORD`, в файлы и Git не записывается.

## Выводы для резюме/собеседования

- Настроил Zabbix 7.0 (сервер, веб, PostgreSQL, агенты на 4 ВМ) и
  автоматизировал конфигурацию через JSON-RPC API идемпотентным скриптом.
- Настроил веб-мониторинг через Ingress с проверкой `Host`-заголовка и
  триггеры на корневую причину (порт БД) + пользовательский симптом.
- Реальные каналы уведомлений: SMTP Mail.ru и Telegram через `http_proxy`
  официального вебхука (сеть стенда не пускает api.telegram.org напрямую).
- Провёл управляемую аварию: обнаружение за 24 с, письма на обоих каналах,
  автоматическое закрытие через 1m 0s после восстановления; зафиксировал
  фактические времена и открытые вопросы (рассинхрон часов, UTC в письмах).
