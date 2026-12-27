# Доусиление стенда AccessDesk (одним заходом)

> **Статус (2026-12-27).** Все пять пунктов выполнены на стенде:
> - Zabbix timezone Admin = Europe/Samara; веб-сценарий → `https://accessdesk.local/login`.
> - Пароли Wazuh сменены (indexer admin: новый 200 / старый 401; API wazuh-wui 200).
> - Своё правило 100300 сработало на изменении `/etc/hosts` (14:56:25 UTC, level 10).
> - Интеграция `custom-telegram` включена; Telegram работает через Koala Clash
>   **при включённом главном переключателе**; доставку не гоняли — «через раз».
> - TLS на Ingress: сертификат + Secret `accessdesk-tls`; **Jenkins SUCCESS** (сборка после #10),
>   Helm **0.1.2**, ревизия **8** `deployed`, образ `f2033ab`
>   (`fastapi 0.133.0`, `starlette 1.3.1`, `python-multipart 0.0.30`), 13 тестов
>   passed; HTTPS `/login` = 200, HTTP → 301 на HTTPS, `SMOKE OK (ingress …, https)`.
> - Trivy по новому образу `f2033ab` (15:23:26 UTC): **HIGH=0 CRITICAL=0**
>   (было 6 HIGH на `f39b27f`). Всё закоммичено (`9be1419`).
>
> Хроника и «как должно выглядеть» — [docs/hardening-log.md](hardening-log.md).
> Ниже — как это делалось (скрипты идемпотентны, порядок прежний).
>
> ```bash
> cd ~/accessdesk
> SRC=<папка репозитория на хосте Windows>   # откуда копируются файлы в WSL
> cp -r "$SRC/tools" "$SRC/scripts" "$SRC/deploy" "$SRC/docs" "$SRC/README.md" .
> bash scripts/tls-cert.sh                  # 1. TLS Secret (уже создан)
> bash tools/security/update-deps.sh        # 2. зависимости + тесты (уже в HEAD)
> read -rsp 'Пароль Zabbix Admin: ' ZABBIX_PASSWORD; echo; export ZABBIX_PASSWORD
> python3 tools/zabbix/set_timezone.py
> python3 tools/zabbix/setup.py
> bash tools/wazuh/alerting-env.sh         # token/chat из Zabbix → .env Wazuh
> bash tools/wazuh/alerting-setup.sh       # правило + интеграция + recreate
> unset ZABBIX_PASSWORD; bash tools/wazuh/rotate-passwords.sh   # смена паролей Wazuh
> ```
>
> `tools/zabbix/setup.py` после правки `compose.yaml` требует перезапуска
> zabbix-server: `cd tools/zabbix && docker compose up -d zabbix-server`.

Пять задач после Wazuh: обновление зависимостей, пароли Wazuh, уведомления
Wazuh в Telegram и своё правило, часовой пояс Zabbix, TLS на Ingress.
Все скрипты идемпотентны; секреты — только на хосте, вне Git.

## 1. Часовой пояс Zabbix Admin → Europe/Samara

События в БД Zabbix хранятся в UTC (это правильно), а макросы
`{EVENT.TIME}`/`{EVENT.RECOVERY.TIME}` в уведомлениях раскрываются в часовом
поясе получателя. Было: пользователь Admin в `default` (системная зона
контейнера server — UTC), письма приходили с временем UTC.

```bash
read -rsp 'Пароль Zabbix Admin: ' ZABBIX_PASSWORD; echo; export ZABBIX_PASSWORD
python3 tools/zabbix/set_timezone.py        # user.update timezone=Europe/Samara
unset ZABBIX_PASSWORD
```

Проверка: Alerts → Media types → AccessDesk Email → Test — время в письме
местное (UTC+4). В `tools/zabbix/setup.py` новым сценариям также прописан
`timezone` пользователя не нужен — это отдельный шаг. Веб-сценарий
`AccessDesk ingress login` переведён на HTTPS: `https://accessdesk.local/login`,
`verify_peer=0, verify_host=0` (самоподписанный сертификат). Имя
`accessdesk.local` прописано в `extra_hosts` сервиса `zabbix-server`
(`tools/zabbix/compose.yaml`, IP по умолчанию 192.168.122.228, переопределяется
`INGRESS_IP`). После правки compose: `cd tools/zabbix && docker compose up -d zabbix-server`.

## 2. Обновление зависимостей под 6 HIGH Trivy

Причина: FastAPI 0.115.6 требует `starlette<0.42` (0.41.3), а исправления
только в Starlette 1.x. FastAPI 0.133.0 — первая версия, допускающая
Starlette 1.x (`starlette>=0.40.0`). Новые пины:
`fastapi==0.133.0`, `starlette==1.3.1`, `python-multipart==0.0.30`.

```bash
bash tools/security/update-deps.sh   # правит app/requirements.txt, build app, pytest в compose
```

Скрипт при падении тестов вернёт `requirements.txt` из `.bak-accessdesk-deps`.
После зелёных тестов — коммит и Jenkins (пересоберёт образ, просканировать:
`bash scripts/trivy-scan.sh <новый SHA>`).

Замечания по совместимости:
- Starlette 1.x для `TestClient` предпочитает `httpx2`, иначе использует
  `httpx` с предупреждением (StarletteDeprecationWarning) — тесты работать
  должны; если `pip` не поставил httpx2 — поправить тестовые зависимости.
- FastAPI 0.133.0 требует Python ≥3.10 (у нас 3.12 — ок).

## 3. TLS на Ingress (Helm 0.1.2)

- `scripts/tls-cert.sh` — самоподписанный сертификат (CN/SAN `accessdesk.local`,
  IP .228/127.0.0.1) и Secret `accessdesk-tls` в namespace `accessdesk`.
- `deploy/helm/accessdesk/templates/ingress.yaml` — `spec.tls` и аннотация
  `traefik.ingress.kubernetes.io/router.middlewares` на Middleware.
- `templates/https-redirect.yaml` — Traefik CRD `Middleware` redirectScheme
  https permanent (HTTP → HTTPS, 301/308).
- `values.yaml`: `ingress.tls.enabled: true`, `secretName: accessdesk-tls`,
  `redirectHttps: true`, `env.COOKIE_SECURE: "1"`.
- `Chart.yaml` версия 0.1.2.
- `scripts/smoke.sh` — проверяет HTTPS с `--resolve accessdesk.local:443:<ip>`
  (`-k`), плюс HTTP-редирект; fallback port-forward (внутри пода HTTP).
- Jenkins: без изменений, `helm upgrade ... --atomic` применит новые шаблоны;
  перед первым деплоем должен быть создан Secret (tls-cert.sh).

Примечание: самоподписанный сертификат — лабораторный. Браузер покажет
предупреждение; для production — ACME/Let's Encrypt или внутренний CA с
доверием на клиентах.

Если CRD `traefik.io/v1alpha1` вдруг отсутствует — `helm upgrade` упадёт на
создании Middleware; тогда `--set ingress.redirectHttps=false` (остальной TLS
работает), а редирект добавить через HelmChartConfig Traefik (ports.web.redirectTo).

## 4. Wazuh: смена дефолтных паролей

Инструкция официальная (Changing the default password of Wazuh users) —
наша автоматизация:

```bash
bash tools/wazuh/rotate-passwords.sh
```

Что делает:
1. генерирует 24-символьные пароли (буквы+цифры+символы), пишет в
   `~/wazuh-docker/single-node/.accessdesk-rotated.env` (chmod 600);
2. `hash.sh -p <пароль>` внутри контейнера indexer → bcrypt-хеши admin и
   kibanaserver;
3. правит `config/wazuh_indexer/internal_users.yml` (хеши admin/kibanaserver),
   `config/wazuh_dashboard/wazuh.yml` (пароль wazuh-wui), `docker-compose.yml`
   (INDEXER_PASSWORD в manager и dashboard, DASHBOARD_PASSWORD, API_PASSWORD);
   перед правкой копии `*.bak-accessdesk-rotate`;
4. `docker compose up -d` (пересоздание с новыми env);
5. `securityadmin.sh -cd config/opensearch-security -nhnv -p 9200 -icl` внутри
   indexer с сертификатами admin — применяет новые пользователи/хеши в
   `.opendistro_security`;
6. проверяет вход: indexer admin (Basic) и Manager API `wazuh-wui`
   (`/security/user/authenticate?raw=true`), с повторами;
7. печатает пути без паролей.

Замечания:
- Если менеджер не стартует — пароль wazuh-wui не прошёл требования (8–64
  символа, хотя бы заглавная/строчная/цифра/символ). Генератор это учитывает.
- Старые сессии браузера сбросить: выйти и войти заново, пароль admin — из
  файла `.accessdesk-rotated.env` на хосте.
- Откат: скопировать `*.bak-accessdesk-rotate` обратно и `docker compose up -d`.
- Успех = остальные данные (алерты, агенты) не тронуты: используются те же
  internal users, просто с новыми хешами.

## 5. Wazuh: своё правило и алерты в Telegram

- `tools/wazuh/local_rules.xml` — правило **100300** (level 10): дочернее
  к 550 (`Integrity checksum changed`), поле `file` = `^/etc/hosts$` (pcre2),
  MITRE T1565.001, группа `accessdesk_fim_critical`. Смысл: штатный FIM
  уровня 7, а нам нужен уровень ≥10 для интеграции «только важное».
- `tools/wazuh/custom-telegram` + `custom-telegram.py` — интеграция
  `integratord`: сохранить без сторонних библиотек (stdlib python Wazuh),
  шлёт `sendMessage` в Telegram через прокси `WAZUH_TG_PROXY` (Koala Clash)
  с текстом: описание правила, уровень, агент, путь, `diff`.
- `tools/wazuh/alerting-env.sh` — берёт токен бота и chat_id из **уже
  настроенного Zabbix** (mediatype Telegram `api_token`, media Admin `sendto`)
  по паролю Zabbix Admin, пишет `WAZUH_TG_TOKEN/CHAT/PROXY` в
  `~/wazuh-docker/single-node/.env` (chmod 600) и добавляет `env_file: .env`
  к сервису `wazuh.manager` в docker-compose.yml (бэкап
  `docker-compose.yml.bak-accessdesk-alerting`). Токен в чат не печатается.
- `tools/wazuh/alerting-setup.sh` — копирует в контейнер скрипт и обёртку
  (`/var/ossec/integrations`, `chown root:wazuh`, `chmod 750` — язык Wazuh:
  она ищет `/var/ossec/integrations/custom-telegram` и запускает его), правило
  в `/var/ossec/etc/rules/accessdesk_local_rules.xml`; в конфиг менеджера на
  хосте (`config/wazuh_cluster/wazuh_manager.conf`) добавляет блок
  `<integration><name>custom-telegram</name><alert_format>json</alert_format>
  <level>10</level><group>accessdesk_fim_critical</group></integration>`;
  пересоздаёт контейнер. Важно: конфиг менеджера монтируется при старте
  (`/wazuh-config-mount/etc/ossec.conf` копируется в `/var/ossec/etc`), правка
  `ossec.conf` внутри контейнера не переживает пересоздание — поэтому правим
  файл на хосте.
- Проверка: `docker exec $(docker ps -qf name=wazuh.manager) tail -5
  /var/ossec/logs/integrations.log` — `telegram: ok`; повторный `bash
  tools/wazuh/fim-demo.sh` (шаг 4) даст алерт 100300 и сообщение в Telegram.

Диагностика прокси (проверено на практике): Koala Clash был запущен, но
находился в состоянии **ОТКЛЮЧЕНО** — при этом порт 7890 не слушался и
`curl -x http://<шлюз>:7890 https://api.telegram.org` давал `000`, а
`wazuh-integratord` писал `Unable to run integration for custom-telegram` /
`Exit status was: 1`. После включения главного переключателя в окне Koala
Clash (ПОДКЛЮЧЕНО) появились слушатели `0.0.0.0:7890` и `0.0.0.0:7891`,
`curl` через `http://172.23.240.1:7890` получил `302` от api.telegram.org.
Проверка: `bash tools/wazuh/test-telegram.sh` (getMe + перебор портов).

Ограничения: интеграция шлёт только уровень ≥10 из группы
`accessdesk_fim_critical` (одно правило). Для остальных алертов Wazuh —
Dashboard → Notifications / правила-обёртки.
