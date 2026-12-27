# AccessDesk

Портал заявок на ИТ-доступ: сотрудник создаёт заявку на ресурс, согласующий
одобряет или отклоняет её, все действия пишутся в журнал аудита.
Репозиторий содержит не только приложение, но и всю его эксплуатацию:
инфраструктуру как код, доставку, кластер, мониторинг и разбор аварии.

```
Git → Jenkins → Nexus (образ с тегом SHA) → Helm → k3s → Ingress
        │              │                        │
     тесты, fmt   Docker hosted          2 реплики, PDB, anti-affinity
                                              │
                          PostgreSQL + Redis (data-01, вне кластера)
                          Zabbix 7.0 (SMTP + Telegram) — вне кластера
```

## Что уже работает (проверено)

| Блок | Состояние |
|---|---|
| Приложение | FastAPI + Jinja2, PostgreSQL, Redis, 13 тестов `pytest` — passed |
| Инфраструктура | Terraform (libvirt) создаёт 4 ВМ Ubuntu 24.04; Ansible настраивает ОС, k3s, данные, registry, Zabbix-агентов |
| k3s | `v1.37.4+k3s1`, 1 control-plane + 2 worker, все `Ready` |
| Данные | PostgreSQL 16 + Redis 7 на отдельной ВМ `data-01` вне кластера; Alembic `0001`, seed выполнен |
| Helm-чарт | `accessdesk-0.1.1`: 2 реплики, `maxUnavailable: 0`, anti-affinity, PDB `minAvailable: 1`, preStop, пробы, Ingress Traefik. **0.1.2**: TLS на Ingress (Secret `accessdesk-tls`, самоподписанный), HTTP→HTTPS 308 (Traefik Middleware), `COOKIE_SECURE=1` |
| Ingress | Traefik 2 реплики + PDB `minAvailable: 1` (HelmChartConfig), preStop; HTTPS termination + редирект |
| CI/CD | Jenkins #10: fmt/init/validate → 13 тестов → образ `<SHA>` → push в Nexus → `helm upgrade --install --atomic --wait` → rollout → smoke → SUCCESS. Следующая сборка (после #10): **SUCCESS**, образ `f2033ab` (fastapi 0.133.0 / starlette 1.3.1 / python-multipart 0.0.30), `13 passed in 16.40s`, smoke по HTTPS |
| Ревизии Helm | 1 Install → 2 preStop → 3 failed (плохой тег `deadbee`, откат `--atomic`) → 4 откат → 5/6 ручные `helm rollback` → 7 `deployed` образ `f39b27f` → **8 `deployed` accessdesk-0.1.2** (TLS на Ingress, образ `f2033ab`, 15:18:47 UTC) |
| Мониторинг | Zabbix 7.0.33: агенты на 4 ВМ, веб-сценарий `/login` через Ingress, порты 5432/6379, systemd k3s; алерты SMTP Mail.ru + Telegram |
| Авария | PostgreSQL остановлен → PROBLEM через 24 с, симптом у пользователя через 51 с, RESOLVED через 1m 0s, 4 письма; `docs/demos/zabbix-incident.md` |
| Drain | до preStop — 2 ошибки из 93; после `preStop: sleep 15` на приложении и Traefik канонический замер `scripts/drain-demo.sh k3s-w-02` (12:36 UTC, drain 12:36:15–12:36:35 внутри окна 12:36:05–12:36:46) — **85/85 `200`, failed=0** |
| Wazuh | 4.14.12 single-node (manager+indexer+dashboard) на хосте, агенты на 4 ВМ `Active`; FIM realtime `/etc/hosts` → rule 550 (level 7, T1565.001, diff); SSH-перебор с несуществующим пользователем → rule 5710 (level 5) и 5712 brute force (level 10, T1110); разбор Disconnected после `wazuh-control restart` через Ansible — лечить через systemd |
| Trivy | старый образ `f39b27f`: 6 HIGH, 0 CRITICAL → новый образ **`f2033ab`**: **HIGH=0 CRITICAL=0** (`scripts/trivy-scan.sh f2033ab`, 15:23:26 UTC); отчёты `docs/security/trivy-f2033ab.{txt,json}` |
| Доусиление | **Готово:** часовой пояс Zabbix Admin `Europe/Samara`; пароли Wazuh сменены; своё правило **100300** (level 10, проверено); интеграция `custom-telegram` включена; **TLS на Ingress** (Helm 0.1.2, самоподписанный сертификат + Secret `accessdesk-tls`, HTTP→HTTPS 301, `COOKIE_SECURE=1`, HTTPS `/login` 200, smoke OK); зависимости `fastapi 0.133.0`, `starlette 1.3.1`, `python-multipart 0.0.30` (13 тестов passed, Jenkins SUCCESS). Журнал: `docs/hardening-log.md` |

## Архитектура

```
Хост WSL2 (Ubuntu 24.04, 9 ГБ)                         ВМ libvirt 192.168.122.0/24
├── Docker                                              ├── k3s-cp-01 (.228) control-plane
│   ├── Jenkins :8080   (docker-out-of-docker)          ├── k3s-w-01  (.187) worker
│   ├── Nexus   :8081 UI, :8082 docker-hosted           ├── k3s-w-02  (.54)  worker
│   ├── Zabbix  :8085 UI, :10051 Zabbix server          └── data-01   (.134) PostgreSQL 16, Redis 7
│   │   └── zabbix-db (PostgreSQL)                      k3s: помимо приложения — Traefik (Ingress),
│   └── compose db/cache (стек для тестов приложения)       coredns, metrics-server, local-path
└── Terraform state, kubeconfig (~/.kube/accessdesk.yaml) — в Git не хранятся
```

Подробно: [docs/architecture.md](docs/architecture.md).

## Приложение

| Файл | Назначение |
|---|---|
| `app/app/main.py` | `/healthz`, `/readyz` (проверяет PostgreSQL и Redis), `/login` (bcrypt, сессии в Redis, rate limit 5 неудач / 15 мин, аудит), `/logout` |
| `app/app/requests_router.py` | `/requests` (создание, валидация, CSRF), `/requests/{id}` (владелец или approver, иначе 404), `/approve`, `/reject` (approver, повторное решение → 409), `/approvals`, `/audit` |
| `app/app/security.py` | сессии Redis `session:<sid>` с CSRF, TTL; счётчики неудачных входов; блокировка |
| `app/app/models.py`, `db.py`, `seed.py` | SQLAlchemy: users, resources, access_requests, audit_log; идемпотентный seed |
| `app/migrations` | Alembic `0001_initial` |
| `app/tests` | 13 тестов (auth, requests, CSRF, IDOR, rate limit) на отдельной БД `accessdesk_test` и Redis DB 1 |
| `app/Dockerfile` | multi-stage python:3.12-slim, non-root `appuser` (uid 10001) |

## Инфраструктура

```
infra/terraform/        main.tf, cloud-init.yaml.tftpl, terraform.rc (зеркало провайдера)
infra/ansible/          inventory.ini, site-base.yml, site-k3s.yml, site-data.yml,
                        site-registry.yml, site-zabbix.yml, site-time.yml, roles/
```

- Terraform: `dmacvicar/libvirt 0.8.3`, `for_each` по `local.vms`; единый базовый
  cloud-образ Ubuntu 24.04 и qcow2-оверлеи; cloud-init: пользователь `devops`,
  ключ `~/.ssh/accessdesk_ed25519.pub`, sudo NOPASSWD, пароль заблокирован, ssh только по ключу.
- State локальный (`terraform/terraform.tfstate`, в `.gitignore`).
- Ansible: `site-base` — пакеты, UTC, chrony, sshd hardening; `site-k3s` — k3s
  `v1.37.4+k3s1` (server/agent), kubeconfig `/home/devops/.kube/config`;
  `site-data` — PostgreSQL/Redis на `data-01`, доступ из `192.168.122.0/24`;
  `site-registry` — `/etc/rancher/k3s/registries.yaml`: зеркало
  `192.168.122.1:8082` по HTTP (лаборатория; в production — HTTPS);
  `site-zabbix` — `zabbix-agent2` 7.0; `site-time` — `makestep 1.0 3` + шаг часов сейчас.

## Docker Compose и Nexus

- `deploy/compose/` — локальный стек приложения за Nginx (HTTPS, самоподписанный
  сертификат, редирект 80→443, security-заголовки, `Secure` cookie). Используется
  для разработки и тестов Jenkins (`db`, `cache`).
- `tools/nexus/compose.yaml` — Nexus 3.99.2, репозиторий `docker-hosted`
  (HTTP 8082, `Allow redeploy`, realm `DockerToken`). Образы: `accessdesk/app:<SHA>`.
- `tools/jenkins/compose.yaml` — Jenkins 2.580.3 + Terraform 1.17.3 + kubectl 1.37.4
  + helm 3.16.3; том `jenkins_home`, сокет Docker хоста, kubeconfig
  `~/.kube/accessdesk.yaml` → `/run/secrets/kubeconfig:ro`.

## CI/CD

`tools/jenkins/Jenkinsfile` (то же вставлено в Pipeline script задания
`accessdesk-terraform-ci`):

1. Terraform fmt / init (`-backend=false`, локальное зеркало) / validate
2. App tests — `docker compose build app`, `up -d db cache`, `pytest -q` → 13 passed
3. Build image — `TAG=$(git rev-parse --short=7 HEAD)` → `accessdesk/app:$TAG`
4. Push to Nexus — credentials `nexus-docker`, `localhost:8082/accessdesk/app:$TAG`
5. Deploy to k3s — `helm upgrade --install ... --set image.tag=$TAG --atomic --wait --timeout 7m`,
   `kubectl rollout status`, `scripts/smoke.sh` (`/healthz`, `/readyz`, `/login` через Ingress);
   smoke не прошёл → `helm rollback` на предыдущую ревизию, сборка красная.

Подробно с доказательствами и таблицей ревизий: [docs/cicd.md](docs/cicd.md).

## Kubernetes

```
deploy/helm/accessdesk/     Chart.yaml, values.yaml, templates/
deploy/k3s/traefik-config.yaml   HelmChartConfig: Traefik 2 реплики, PDB, preStop
```

- 2 реплики, `requiredDuringSchedulingIgnoredDuringExecution` anti-affinity —
  реплики на разных узлах.
- `RollingUpdate`: `maxUnavailable: 0`, `maxSurge: 1`, PDB `minAvailable: 1`.
- `preStop: sleep 15`, `terminationGracePeriodSeconds: 30`; Traefik — preStop 15, grace 45.
- Readiness `/readyz` (PostgreSQL + Redis), liveness `/healthz`.
- `imagePullSecrets: nexus-registry` (создан в namespace вручную);
  `secret accessdesk-db` (`DATABASE_URL`, `REDIS_URL` на data-01) — оба вне Git.
- Ingress: `accessdesk.local` → Service → 8000; **HTTPS** (TLS termination в
  Traefik, самоподписанный сертификат для `accessdesk.local`, Secret
  `accessdesk-tls` создаётся `scripts/tls-cert.sh`, в Git не хранится).
  Внешний вход с хоста:
  `curl -k --resolve accessdesk.local:443:192.168.122.228 https://accessdesk.local/login`;
  HTTP (`http://…/login`) отвечает **308** на HTTPS (Traefik Middleware
  `redirectScheme`, шаблон `templates/https-redirect.yaml`).
  `COOKIE_SECURE=1` в кластере (cookie сессии только по HTTPS).

## Мониторинг и авария

`tools/zabbix/compose.yaml` (Zabbix 7.0.33: zabbix-db, zabbix-server, zabbix-web :8085)
запущен на хосте вне k3s. `tools/zabbix/setup.py` через JSON-RPC API создаёт
группу, 4 хоста с шаблоном «Linux by Zabbix agent», хост `accessdesk-ingress`
с веб-сценарием, триггеры на порт PostgreSQL/Redis, systemd `k3s`/`k3s-agent`.
`tools/zabbix/notify_setup.py` — тип медиа SMTP Mail.ru и Telegram (официальный
вебхук, `http_proxy` Koala Clash), действие «AccessDesk: notify Admin»,
уведомления о восстановлении. `tools/zabbix/incident_report.py` — отчёт по
событиям и алертам для postmortem. `tools/zabbix/set_timezone.py` — часовой
пояс пользователя Admin `Europe/Samara` (время в письмах `{EVENT.TIME}` —
местное, сами события в БД по-прежнему UTC). Веб-сценарий после перехода на
HTTPS ходит на `https://accessdesk.local/login` (имя прописано в
`extra_hosts` zabbix-server) с `verify_peer=0, verify_host=0` — самоподписанный
сертификат в лаборатории.

- Документация: [docs/zabbix.md](docs/zabbix.md).
- Управляемая авария: [docs/demos/zabbix-incident.md](docs/demos/zabbix-incident.md) —
  остановка PostgreSQL на data-01: обнаружение 24 с, симптом через 51 с,
  длительность 1m 0s, 4 письма (2 PROBLEM + 2 RESOLVED), Telegram-тест доставлен.

## Wazuh (мониторинг безопасности)

Wazuh 4.14.12 single-node (manager + indexer + dashboard) — Docker Compose на
хосте WSL, вне k3s; память WSL увеличена до 13 ГБ (`~/.wslconfig`, swap 4 ГБ).
Агенты `wazuh-agent` на всех 4 ВМ, авторегистрация на `192.168.122.1:1515`,
все `Active` (ID 001–004). `tools/wazuh/` — install/demo-скрипты,
`infra/ansible/site-wazuh-agent.yml` — роль агента (GPG-ключ через `gpg --dearmor`).

- **Пароли Wazuh сменены** с дефолтов (`SecretPassword`, `kibanaserver`,
  `MyS3cr37P450r.*-`) на случайные: `tools/wazuh/rotate-passwords.sh` (хеши
  bcrypt через `hash.sh -p`, `securityadmin.sh` для применения; новые
  значения — только на хосте в `~/wazuh-docker/single-node/.accessdesk-rotated.env`,
  chmod 600, в Git не попадают).
- **Своё правило 100300** (`tools/wazuh/local_rules.xml` → `/var/ossec/etc/rules/`):
  эскалация FIM-алерта 550 для `/etc/hosts` до уровня 10 (MITRE T1565.001,
  T1071.004), группа `accessdesk_fim_critical`.
- **Уведомления Wazuh → Telegram** через `integratord` и свой скрипт
  `tools/wazuh/custom-telegram.py` (stdlib, прокси Koala Clash через
  `WAZUH_TG_PROXY`): только алерты уровня ≥10 группы `accessdesk_fim_critical`;
  настройка — `tools/wazuh/alerting-env.sh` (берёт токен бота и chat_id из
  уже настроенного Zabbix, пишет `.env` рядом с compose и добавляет
  `env_file: .env` к сервису `wazuh.manager`) и `alerting-setup.sh` (кладёт
  скрипт+обёртку в `/var/ossec/integrations` с правами `root:wazuh 750`,
  правило в `/var/ossec/etc/rules`, блок `<integration>` в
  `config/wazuh_cluster/wazuh_manager.conf` на хосте; контейнер пересоздаётся).

- FIM realtime `/etc/hosts` на `k3s-cp-01` → **rule 550** (level 7,
  T1565.001): изменение размера, mtime, md5/sha1/sha256 и **diff** с
  дописанной строкой (13:48:43 UTC).
- SSH-перебор с несуществующим пользователем → **rule 5710** (level 5,
  T1110.001) и **5712 brute force** (level 10, T1110) на `data-01` (13:40:35 UTC).
- Разбор инцидента: `wazuh-control restart` через Ansible оставил процессы в
  cgroup SSH-сессии → после её закрытия агент `Disconnected`; лечить/перезапускать
  только через `systemd` (`ansible ... -m systemd -a 'name=wazuh-agent state=restarted'`).

Документы: [docs/wazuh.md](docs/wazuh.md),
[docs/demos/wazuh-attack.md](docs/demos/wazuh-attack.md).

## Безопасность зависимостей

Trivy (`scripts/trivy-scan.sh f39b27f`, старый образ) — **6 HIGH, 0 CRITICAL**
(только исправимые): `python-multipart` 0.0.20 → 0.0.30, `starlette` 0.41.3 →
1.3.1 (транзитивно из FastAPI 0.115.6). Отчёт: `docs/security/trivy-f39b27f.txt`,
порядок исправления — `docs/security/README.md`. `scripts/secret-check.sh` —
проверка на секреты в отслеживаемых файлах (учебные заглушки в белом списке).

**Исправлено:** `tools/security/update-deps.sh` поднял пины до
`fastapi==0.133.0` (первая версия с поддержкой Starlette 1.x),
`starlette==1.3.1`, `python-multipart==0.0.30`; образ `f2033ab` собран и
выкачен Jenkins'ом (Helm 0.1.2, ревизия 8), `13 passed, 2 warnings`,
`Finished: SUCCESS`. Повторный скан `bash scripts/trivy-scan.sh f2033ab`
(2026-12-27 15:23:26 UTC) — **HIGH=0 CRITICAL=0**; отчёты
`docs/security/trivy-f2033ab.txt` и `.json` в коммите `9be1419`.

## Демонстрации и отчёты

| Документ | Что внутри |
|---|---|
| [docs/demos/drain.md](docs/demos/drain.md) | drain узлов под внешним HTTP-пробником; канонический замер после preStop: 85/85 `200`; ранние замеры и разбор |
| [docs/demos/zabbix-incident.md](docs/demos/zabbix-incident.md) | postmortem управляемой аварии |
| [docs/cicd.md](docs/cicd.md) | CI/CD, сборка #10, helm rollback / плохой релиз |
| [docs/zabbix.md](docs/zabbix.md) | настройка мониторинга и ограничения |
| [docs/wazuh.md](docs/wazuh.md) | Wazuh 4.14: установка, агенты, FIM, разбор инцидента с агентом |
| [docs/demos/wazuh-attack.md](docs/demos/wazuh-attack.md) | FIM realtime (rule 550, diff) и SSH-перебор (5710/5712, MITRE T1110) |
| [docs/security/README.md](docs/security/README.md) | Trivy: было 6 HIGH на `f39b27f` → стало 0 на `f2033ab`; что обновлялось |
| [docs/hardening.md](docs/hardening.md) | доусиление: TLS на Ingress, пароли Wazuh, правило 100300 + Telegram, часовой пояс Zabbix, обновление зависимостей |
| [docs/hardening-log.md](docs/hardening-log.md) | журнал доусиления: хроника 2026-12-27, статусы и «как должно выглядеть» при проверке |

После доусиления: TLS на Ingress подтверждён с хоста (`https /login` → 200,
HTTP → 301 на `https://accessdesk.local/login`, `SMOKE OK (ingress
192.168.122.228, https)`), Helm-ревизия 8 — чарт `accessdesk-0.1.2`, образ
`f2033ab`, `STATUS: deployed` (15:18:47 UTC).

## Воспроизведение

```bash
# ВМ
cd infra/terraform && terraform init && terraform apply -auto-approve
cd ../ansible && ansible-playbook site-base.yml && ansible-playbook site-k3s.yml \
  && ansible-playbook site-data.yml && ansible-playbook site-registry.yml

# приложение
cd ~/accessdesk/deploy/compose
docker compose run --rm --no-deps -e DATABASE_URL='postgresql://accessdesk:accessdesk@192.168.122.134:5432/accessdesk' \
  -e REDIS_URL='redis://:accessdesk@192.168.122.134:6379/0' app alembic upgrade head
docker compose run --rm --no-deps -e DATABASE_URL='...' -e REDIS_URL='...' app python -m app.seed

# секреты и образ
kubectl create namespace accessdesk
kubectl -n accessdesk create secret generic accessdesk-db --from-literal=DATABASE_URL='...' --from-literal=REDIS_URL='...'
kubectl -n accessdesk create secret docker-registry nexus-registry --docker-server=192.168.122.1:8082 --docker-username=admin --docker-password=...
cd ~/accessdesk && helm upgrade --install accessdesk deploy/helm/accessdesk -n accessdesk --set image.tag=<TAG>
```

Пароли, токены и kubeconfig в репозиторий не входят; IP ВМ выдаются DHCP —
актуальные значения: `terraform output vm_ips` (в helm values и в
`tools/zabbix/setup.py` указаны текущие `.228/.187/.54/.134`).

## Ограничения (честно)

- Один control-plane — его отказ кластер не переживёт; etcd-снапшоты не настроены.
- Ingress по HTTPS с **самоподписанным** сертификатом (лаборатория; браузер
  предупреждает, `COOKIE_SECURE=1`); внешние клиенты должны доверять сертификату
  или использовать `-k`.
- Rate limit логина по имени пользователя: password spraying по разным логинам не
  ограничен, возможен DoS на конкретный логин; CSRF на форме входа нет.
- Аудит append-only только на уровне кода (БД не запрещает UPDATE/DELETE).
- Триггеры Zabbix срабатывают с одной неудачной проверки (ложные срабатывания при
  кратковременном обрыве). Время в письмах исправлено на Europe/Samara
  (`tools/zabbix/set_timezone.py`, timezone пользователя Admin).
- Telegram работает только через прокси Koala Clash (`http_proxy`); прямой доступ
  к api.telegram.org из сети стенда недоступен.
- Пайплайн запускается вручную (Build Now), Terraform plan/apply в пайплайне
  нет; kubeconfig смонтирован в Jenkins (лучше ServiceAccount-токен).
- Trivy-сканирование образа сделано вручную (`scripts/trivy-scan.sh f39b27f`,
  старый образ): `python:3.12-slim` + pip-пакеты — **6 HIGH, 0 CRITICAL**
  (только исправимые, `--ignore-unfixed`), отчёт в
  `docs/security/trivy-f39b27f.txt`. Зависимости обновлены
  (`fastapi 0.133.0`, `starlette 1.3.1`, `python-multipart 0.0.30`) и выкачены
  (`f2033ab`) — скан нового образа дал **HIGH=0 CRITICAL=0**; в пайплайне
  гейта по Trivy нет.
- Wazuh: single-node (отказ хоста WSL / indexer выключает Wazuh); пароли admin/
  kibanaserver/wazuh-wui сменены скриптом `rotate-passwords.sh` (значения — в
  файле на хосте, не в Git); FIM realtime настроен точечно на `/etc/hosts`;
  своё правило 100300 эскалирует только этот файл, Telegram-интеграция шлёт
  только группу `accessdesk_fim_critical` уровня ≥10; Active Response не
  настроен. Уведомления Wazuh идут через прокси Koala Clash, только когда он
  **включён** (состояние «Подключено»); доставку алертов 100300 в Telegram не
  фиксировали — работает через раз.
- TLS-сертификат на Ingress самоподписанный (лаборатория); для production —
  ACME/внутренний CA. На хосте имя `accessdesk.local` нужно прописать в
  `C:\Windows\System32\drivers\etc\hosts` (192.168.122.228).
- Hadoop (отдельная HDFS-лаборатория) ещё не начат.

## Стек

FastAPI 0.133.0 (Starlette 1.3.1, python-multipart 0.0.30), Jinja2, SQLAlchemy 2 + psycopg 3, Alembic, Redis 7, PostgreSQL 16,
Nginx, Docker/Compose, Terraform 1.17.3 + libvirt, Ansible 2.16, k3s 1.37.4,
Helm 3, Traefik, Jenkins 2.580.3, Nexus 3.99.2, Zabbix 7.0.33.
