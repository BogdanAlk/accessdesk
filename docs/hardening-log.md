# Журнал доусиления AccessDesk — 2026-12-27 (UTC; локально Самара = UTC+4)

Что сделано, чем подтверждено и **как должно выглядеть** при проверке. Читать
вместе с [docs/hardening.md](hardening.md) (как запускать) и
[docs/demos/wazuh-attack.md](demos/wazuh-attack.md) (демо FIM/SSH).

## Сводка

| Пункт | Статус | Доказательство |
|---|---|---|
| Часовой пояс Zabbix Admin | **Готово** | `timezone было: default` → `Europe/Samara`; письма/Problems в UTC+4 |
| Веб-сценарий Zabbix после TLS | **Готово** | `веб-сценарий «AccessDesk ingress login» обновлён: GET https://accessdesk.local/login, verify_peer=0, verify_host=0` |
| Пароли Wazuh | **Готово** | `securityadmin.sh … Done with success`; `admin new: 200`, `admin old: 401`; `wazuh-wui api: 200`; вход в Dashboard с логином `admin` работает |
| Своё правило Wazuh 100300 | **Готово, проверено** | алерт `14:56:25.171Z`, rule `100300`, level `10`, groups `accessdesk, syscheck, accessdesk_fim_critical`, `/etc/hosts` 317→367 байт + diff |
| Wazuh → Telegram (`integratord`) | **Настроено, включено** | `wazuh-integratord: Enabling integration for: 'custom-telegram'`; в контейнере 3 переменные `WAZUH_TG_*`; прокси Koala Clash (при включённом переключателе) пропускает `api.telegram.org` (HTTP 302); доставку не гоняли — «через раз» |
| TLS на Ingress | **Готово, в проде** | сертификат `subject=CN = accessdesk.local`, `notAfter=Mar 31 15:14:09 2029 GMT`; Secret `accessdesk-tls` (kubernetes.io/tls, 2 ключа); Helm **0.1.2**, ревизия **8**, `deployed` 15:18:47 UTC; `https /login → 200`; HTTP → **301** на `https://accessdesk.local/login`; smoke OK |
| Зависимости | **Готово** | `fastapi==0.133.0`, `starlette==1.3.1`, `python-multipart==0.0.30`; сборка образа `f2033ab` с нуля; `13 passed, 2 warnings in 16.40s` (и локально `16.51s`); push в Nexus OK; Jenkins SUCCESS |
| Trivy по новому образу | **Готово** | `bash scripts/trivy-scan.sh f2033ab` (15:23:26 UTC): **HIGH=0 CRITICAL=0**; отчёты `docs/security/trivy-f2033ab.{txt,json}`, закоммичены (`9be1419`) |

## Хроника (UTC)

- **14:36** — `alerting-env.sh` взял токен бота и chat_id из Zabbix, записал
  `~/wazuh-docker/single-node/.env` (chmod 600), добавил `env_file: .env`
  сервису `wazuh.manager`.
- **14:36** — `alerting-setup.sh`: скрипт и обёртка в
  `/var/ossec/integrations` (`root:wazuh`, `750`), правило в
  `/var/ossec/etc/rules/accessdesk_local_rules.xml`, блок `<integration>` в
  `config/wazuh_cluster/wazuh_manager.conf` на хосте, контейнер пересоздан.
- **14:42** — смена паролей Wazuh: `hash.sh -p` выдал bcrypt-хеши (60
  символов), `securityadmin.sh -icl` → `updated_config_size: 10 … Done with
  success`; manager и dashboard перезапущены с новыми env.
- **14:52:05, 14:55:17** — `wazuh-integratord: Enabling integration for:
  'custom-telegram'`.
- **14:56:25.171** — FIM: изменён `/etc/hosts` на `k3s-cp-01` → алерт
  **100300**, level **10**, MITRE T1565.001, size 317 → 367, diff
  `11a12 > # wazuh fim rea…`.
- **14:56:26** — первая попытка интеграции: `ERROR: Unable to run integration
  for custom-telegram` / `Exit status was: 1` — Koala Clash был выключен,
  прокси не отвечал (`HTTP 000`).
- **15:09** — главный переключатель Koala Clash включён: порты `0.0.0.0:7890`
  и `0.0.0.0:7891` слушаются, `curl -x http://172.23.240.1:7890
  https://api.telegram.org/` → `200 Connection established`, HTTP 302.
- **15:09:23** — Zabbix: `Resolved … Linux: Number of installed packages has
  been changed` на `data-01`.
- **≈15:14** — `scripts/tls-cert.sh`: создан самоподписанный сертификат
  `CN=accessdesk.local` (SAN accessdesk.local, 192.168.122.228, 127.0.0.1),
  срок до 2029-03-31; `secret/accessdesk-tls configured`.
- **≈15:16** — `tools/security/update-deps.sh`: пины `fastapi==0.133.0`,
  `starlette==1.3.1`, `python-multipart==0.0.30`; образ собран (слои
  requirements пересобраны, не из кэша), pytest — **13 passed**, 2 warnings
  (`StarletteDeprecationWarning: Using httpx … install httpx2`);
  `ТЕСТЫ ПРОШЛИ`.
- **15:17:22–15:18:47** — Jenkins job `accessdesk-terraform-ci`, Build Now
  (следующая сборка после #10; номер в Console Output не печатался):
  fmt/init/validate → App tests **13 passed in 16.40s** → Build image
  `accessdesk/app:f2033ab` (fastapi 0.133.0, starlette 1.3.1,
  python-multipart 0.0.30, pydantic 2.14.4) → Push to Nexus (digest
  `sha256:26c46959ef05…`) → Deploy: `helm upgrade --install … --atomic --wait`
  → **Release "accessdesk" has been upgraded … STATUS: deployed, REVISION: 8,
  CHART accessdesk-0.1.2** → rollout `successfully rolled out` → smoke
  (из контейнера Jenkins: `https://accessdesk.local (@192.168.122.228):
  /healthz=200 /readyz=200 /login=200`, `http … 301 ->
  https://accessdesk.local/login`) → **Finished: SUCCESS**.
- **15:18** — поды: новые `accessdesk-accessdesk-85d7bbb854-*` Running на
  `k3s-w-01` (10.42.1.17) и `k3s-w-02` (10.42.3.13); старый под на
  `k3s-cp-01` — Terminating (preStop).
- Перед сборкой Jenkins/Nexus были остановлены (память): подняты
  `docker compose up -d`; Nexus через 10 с ещё отвечал `000` (стартует
  ~40–60 с), к push был готов — `Login Succeeded`, слои Pushed.

## Как должно выглядеть

### Пароли Wazuh

```
$ set -a; . ~/wazuh-docker/single-node/.accessdesk-rotated.env; set +a
$ curl -sk -o /dev/null -w 'admin new: %{http_code}\n' -u "admin:$WAZUH_ADMIN_PASSWORD" https://localhost:9200/
admin new: 200
$ curl -sk -o /dev/null -w 'admin old: %{http_code}\n' -u admin:SecretPassword https://localhost:9200/
admin old: 401
```

Dashboard: https://localhost:443 → логин **`admin`** (с маленькой буквы),
пароль из `~/wazuh-docker/single-node/.accessdesk-rotated.env`
(`WAZUH_ADMIN_PASSWORD`; в Git и чат не выводить). У Wazuh Indexer нет
REST-эндпоинта `/_security/_authenticate` (400 `no handler found`) — проверяем `GET /`.

### Своё правило 100300

```
14:56:25.171Z | rule 100300 | level 10 | k3s-cp-01 | /etc/hosts
  groups: accessdesk,syscheck,accessdesk_fim_critical
  diff: '11a12\n> # wazuh fim realtime ...'
```

В дашборде: Security events → `rule.id: 100300`. Штатный 550 для
`/etc/hosts` больше не выдаётся (перекрыт дочерним правилом).

### Telegram-интеграция

```
$ docker exec $(docker ps -qf name=wazuh.manager) grep -i custom-telegram /var/ossec/logs/ossec.log | tail -2
wazuh-integratord: INFO: Enabling integration for: 'custom-telegram'
$ docker exec $(docker ps -qf name=wazuh.manager) env | grep -c '^WAZUH_TG_'
3
$ bash tools/wazuh/test-telegram.sh
  токен в контейнере: есть
  Telegram getMe через прокси: OK @<имя бота стенда>
```

При 100300 в `/var/ossec/logs/integrations.log` — `telegram: ok rule=100300 …`,
в Telegram-группе «Zabbix agent» — сообщение «🚨 Wazuh: AccessDesk: критичный
файл /etc/hosts изменён (FIM realtime).» с уровнем, агентом и diff. Условие:
Koala Clash **включён** (состояние «ПОДКЛЮЧЕНО»), Allow LAN; прокси
`http://172.23.240.1:7890` (порт может быть 7891/7897 — `test-telegram.sh`
перебирает). Итоговый `telegram: ok` не зафиксирован — проверку остановили.

### TLS на Ingress (проверено)

```
$ bash scripts/tls-cert.sh
subject=CN = accessdesk.local
notAfter=Mar 31 15:14:09 2029 GMT
secret/accessdesk-tls configured
$ curl -k --resolve accessdesk.local:443:192.168.122.228 https://accessdesk.local/login -o /dev/null -w '%{http_code}\n'
200
$ curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' -H 'Host: accessdesk.local' http://192.168.122.228/login
301 https://accessdesk.local/login
$ bash scripts/smoke.sh
ingress 192.168.122.228:
  https://accessdesk.local (@192.168.122.228): /healthz=200 /readyz=200 /login=200
  http://accessdesk.local (@192.168.122.228): /login -> 301 -> https://accessdesk.local/login
SMOKE OK (ingress 192.168.122.228, https)
```

Helm: `helm history accessdesk -n accessdesk` → ревизия **8**, `accessdesk-0.1.2`,
`deployed`, `Upgrade complete`. В браузере на хосте: добавить в
`C:\Windows\System32\drivers\etc\hosts` строку `192.168.122.228 accessdesk.local`
→ `https://accessdesk.local/login` → «Дополнительно → Перейти» (сертификат
самоподписанный). Cookie сессии теперь `Secure` (`COOKIE_SECURE=1`) — только HTTPS.

### Зависимости и Jenkins (проверено)

```
$ bash tools/security/update-deps.sh
Новые пины: fastapi==0.133.0, python-multipart==0.0.30, starlette==1.3.1
… 13 passed, 2 warnings in 16.51s
ТЕСТЫ ПРОШЛИ
```

Console Output сборки: `13 passed, 2 warnings in 16.40s` → `image tag:
f2033ab` → `Login Succeeded` + `Pushed` → `REVISION: 8`, `CHART
accessdesk-0.1.2`, `STATUS: deployed` → `SMOKE OK (ingress 192.168.122.228,
https)` → `Finished: SUCCESS`.

### Trivy по новому образу — 0 HIGH (проверено)

```
$ bash scripts/trivy-scan.sh f2033ab
2026-12-27T15:23:26Z  INFO  Detected OS  family="debian" version="13.8"
2026-12-27T15:23:26Z  INFO  [debian] Detecting vulnerabilities... os_version="13" pkg_num=87
2026-12-27T15:23:26Z  INFO  Number of language-specific files  num=1
2026-12-27T15:23:26Z  INFO  [python-pkg] Detecting vulnerabilities...
HIGH=0 CRITICAL=0  -> docs/security/trivy-f2033ab.txt
```

Было `f39b27f`: `HIGH=6 CRITICAL=0` (python-multipart 0.0.20, starlette
0.41.3) → стало `f2033ab`: **HIGH=0 CRITICAL=0**. Отчёты
`docs/security/trivy-f2033ab.{txt,json}`, коммит `9be1419`.

### Коммиты (итог)

```
9be1419 hardening: TLS на Ingress (Helm 0.1.2, rev 8), fastapi 0.133.0/starlette 1.3.1; журнал; игнор *.bak-accessdesk-*
f2033ab chore: убрать случайный .bak из git, игнорировать *.bak-accessdesk-*
a899487 hardening: пароли Wazuh, правило 100300, TZ Zabbix, Telegram-интеграция, TLS (Helm 0.1.2), deps; журнал проверок
```

`9be1419`: 5 files changed, 8609 insertions(+), 110 deletions(-), созданы
`docs/security/trivy-f2033ab.json/.txt`. `git add` бэкапа
`app/requirements.txt.bak-accessdesk-deps` дал `did not match any files` — файла
уже не было (удалён ранее коммитом `f2033ab`); это не ошибка, коммит прошёл.

## Ограничения (честно)

- Telegram-доставка зависит от включённого Koala Clash; проверка доставки
  после включения не повторялась (решение пользователя).
- TLS-сертификат самоподписанный (лаборатория), браузеры предупреждают;
  `verify_peer=0` у веб-сценария Zabbix.
- Тестовое окружение: warnings Starlette про `httpx` (для тестов просит
  `httpx2`) — на работу приложения не влияет, `pytest` зелёный.
- «Чистый прогон с нуля» и Hadoop — не делались (решение пользователя).
