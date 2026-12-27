# Архитектура AccessDesk

Документ описывает фактическое состояние стенда (декабрь 2026): что где
запущено, как связано и почему сделано так.

## Общая схема

```
        разработчик (Windows + WSL2 Ubuntu 24.04, 9 ГБ RAM)
                     │ git, docker, kubectl, helm, ansible, terraform
                     ▼
┌───────────────────────────────── хост WSL2 ────────────────────────────────┐
│ Docker                                                                     │
│  ├── Jenkins :8080 ── сборка образа через docker.sock хоста (DoD)          │
│  │      └── kubeconfig тома → helm upgrade в k3s                            │
│  ├── Nexus :8081 UI / :8082 docker-hosted ── образы accessdesk/app:<SHA>    │
│  ├── Zabbix :8085 UI, :10051 server + zabbix-db (PostgreSQL) + zabbix-web   │
│  └── compose db (PostgreSQL 16) + cache (Redis 7) — тестовый стек          │
│                                                                            │
│ Docker-сеть → libvirt NAT 192.168.122.0/24 (virbr0 192.168.122.1)          │
└──────────────────────────────────────┬─────────────────────────────────────┘
                                       │ :80 Ingress (Traefik svclb), :6443 API,
                                       │ :10050 agent, :5432/:6379 data-01
┌──────────── ВМ (KVM, cloud-init) ─────▼─────────────────────────────────────┐
│ k3s-cp-01 192.168.122.228  2 vCPU / 2048 МБ   k3s server (control-plane)    │
│ k3s-w-01  192.168.122.187  2 vCPU / 1536 МБ   k3s agent                     │
│ k3s-w-02  192.168.122.54   2 vCPU / 1536 МБ   k3s agent                     │
│ data-01   192.168.122.134  1 vCPU / 1024 МБ   PostgreSQL 16 + Redis 7       │
└─────────────────────────────────────────────────────────────────────────────┘
```

Все ВМ — Ubuntu 24.04, пользователь `devops` с ключом, sudo NOPASSWD, ssh только
по ключу. Образы — qcow2-оверлеи поверх одного базового cloud-образа.

## Приложение

- FastAPI-приложение (uvicorn, 1 процесс) — stateless: сессии в Redis, данные в
  PostgreSQL. Из этого следует, что реплики можно свободно переставлять и
  масштабировать.
- Эндпоинты: `/healthz` (процесс жив), `/readyz` (проверяет `SELECT 1` и `PING`),
  `/login` GET/POST, `/logout`, `/requests` (список, создание), `/requests/{id}`,
  `/requests/{id}/approve|reject`, `/approvals`, `/audit`.
- Безопасность: bcrypt-хеши паролей; сессия — HttpOnly-cookie `accessdesk_session`
  с SameSite=lax, в Redis `session:<sid>` c user_id и CSRF-токеном; CSRF-check
  на POST; IDOR закрыт проверкой владельца/approver (404); rate limit входа —
  5 неудач за 15 минут, блокировка в Redis; аудит в `audit_log` (jsonb details).
- Роли: `employee` (создаёт и видит свои заявки), `approver` (видит все,
  одобряет/отклоняет, видит аудит).

## k3s

- Установка Ansible-плейбуком `site-k3s.yml`, версия `v1.37.4+k3s1`, kubeconfig
  для `devops` в `/home/devops/.kube/config` (замена 127.0.0.1 на IP control-plane).
- Ресурсы в namespace `accessdesk` (Helm-релиз `accessdesk`):
  - Deployment `accessdesk-accessdesk` — 2 реплики, образ из Nexus,
    `imagePullSecrets: nexus-registry`, env из Secret `accessdesk-db`,
    readiness `/readyz`, liveness `/healthz`, requests 100m/192Mi,
    limits 500m/384Mi, preStop sleep 15, grace 30 с;
  - Service `accessdesk-accessdesk` — ClusterIP 80 → 8000;
  - Ingress `accessdesk-accessdesk` — `accessdesk.local`, class traefik;
  - PDB `accessdesk-accessdesk` — `minAvailable: 1`;
  - anti-affinity по `kubernetes.io/hostname` — реплики на разных узлах.
- В `kube-system`: Traefik (2 реплики + PDB через `HelmChartConfig`,
  preStop 15, grace 45), `svclb-traefik-*` DaemonSet с hostPort 80/443 на каждом
  узле, CoreDNS, metrics-server, local-path-provisioner.
- Доступ к Nexus из подов/узлов: `registries.yaml` содержит mirror
  `192.168.122.1:8082` → `http://192.168.122.1:8082` (лаборатория, HTTP).
  Token для pull — Secret `nexus-registry` типа dockerconfigjson.
- Ограничение: один control-plane; etcd-бэкапы не настроены.

## Данные вне кластера

`data-01` — отдельная ВМ (не в k3s), чтобы данные не зависели от жизни
кластера и его подов. PostgreSQL слушает `*:5432`, `pg_hba` пускает
`accessdesk` из `192.168.122.0/24` (scram-sha-256); Redis `bind 0.0.0.0` с
`requirepass`. Миграции — Alembic (`alembic upgrade head`), начальные данные —
`python -m app.seed` (идемпотентно). Секреты подключения — только в Kubernetes
Secret и в переменных окружения при миграции; в Git их нет.

## Доставка

- Git — локальный репозиторий `~/accessdesk` (ветка main).
- Jenkins (Docker, `tools/jenkins`) — задание `accessdesk-terraform-ci`:
  Terraform fmt/init/validate → тесты в compose-стеке → `docker build` с тегом
  `<short SHA>` → push в Nexus `localhost:8082` → `helm upgrade --install --atomic --wait`
  с `--set image.tag=$TAG` → rollout status → `scripts/smoke.sh` → при провале
  `helm rollback`. Билд #10 — SUCCESS, ревизия Helm 7, образ `f39b27f`.
- Nexus хранит образы по тегу SHA; тег `latest` не используется.
- Jenkins использует Docker-сокет хоста (docker-out-of-docker) и смонтированный
  kubeconfig; собственный образ содержит terraform (скопирован из прежнего
  образа — сайт HashiCorp отдаёт 404 по региону), kubectl, helm.

## Мониторинг

- Zabbix 7.0.33 — Docker Compose на хосте, **вне k3s**: мониторинг должен
  пережить отказ кластера. Компоненты: `zabbix-db` (PostgreSQL 16),
  `zabbix-server` (:10051), `zabbix-web` (:8085 → 8080).
- Агенты `zabbix-agent2` 7.0 — на всех 4 ВМ, пассивные проверки (сервер ходит
  на `192.168.122.x:10050`), шаблон «Linux by Zabbix agent».
- Конфигурация — идемпотентным скриптом через JSON-RPC API (`tools/zabbix/setup.py`):
  группа `AccessDesk`, 4 хоста, хост `accessdesk-ingress` с веб-сценарием
  `GET http://192.168.122.228/login` (`Host: accessdesk.local`, 200, 30 с),
  триггеры: веб-сценарий не проходит; порт 5432/6379 на data-01 = 0;
  systemd `k3s`/`k3s-agent` ≠ active.
- Уведомления: SMTP Mail.ru (`smtp.mail.ru:465`, SSL, пароль приложения) и
  Telegram-вебхук (официальный шаблон) с `http_proxy` на Koala Clash
  (Windows, `172.23.240.1:7890`), потому что api.telegram.org из сети стенда
  недоступен напрямую. Действие «AccessDesk: notify Admin» шлёт по всем media
  пользователя Admin, плюс notify all involved при восстановлении.
- Проверки: `tools/zabbix/incident_report.py` (события и статусы алертов),
  postmortem аварии — `docs/demos/zabbix-incident.md`.

## Надёжность и эксплуатация

- Приложение: 2 реплики, PDB, anti-affinity, rolling update `maxUnavailable: 0`;
  Traefik — 2 реплики + PDB + preStop. Drain узла проверен: сервис живёт,
  реплики переезжают.
- До preStop на drain приходились 2 ошибки из 93 (502 и таймаут). После
  включения `preStop: sleep 15` на приложении и Traefik и grace 30/45 —
  канонический замер `scripts/drain-demo.sh k3s-w-02` (12:36 UTC): drain
  12:36:15–12:36:35 внутри окна пробника 12:36:05–12:36:46, **85/85 `200`,
  `failed=0`**. Подробности — `docs/demos/drain.md`.
- Мониторинг: обнаружение отказа БД за 24 с, письма в пределах минуты,
  авто-закрытие после восстановления; триггеры на одной неудачной проверке
  (риск ложных срабатываний).
- Часы ВМ: после сна ноутбука отставали (apt «Release file not valid yet»,
  Zabbix time sync). `site-time.yml`: `makestep 1.0 3` в chrony + шаг сейчас;
  время всех ВМ совпало с хостом.
- Известные ограничения перечислены в README (TLS на ingress, rate limit по
  логину, аудит только на уровне кода, отсутствие Trivy/etcd-бэкапов,
  ручной запуск пайплайна).

## Решения и компромиссы

| Решение | Почему | Цена |
|---|---|---|
| Zabbix вместо Grafana/Prometheus | Grafana уже была на учебном стенде; Zabbix — классический корпоративный мониторинг с агентами и триггерами | нет метрик приложения `/metrics`; более тяжёлый стек |
| Zabbix вне k3s | мониторинг должен пережить отказ кластера | отдельный стек на хосте, ручное управление |
| data-01 отдельной ВМ | данные вне кластера, независимость от подов | ещё одна ВМ в и так тесной памяти (9 ГБ) |
| Nexus на HTTP + registries.yaml mirror | лаборатория; избегаем возни с TLS-сертификатами для registry | HTTP без TLS — только для тестового стенда |
| Jenkins в Docker с docker.sock | просто и быстро, уже был опыт | сокет даёт контейнеру права root на хосте — для лаборатории приемлемо, для production нужен аналог Kaniko/Buildah |
| kubeconfig в контейнере Jenkins | быстрый доступ к кластеру | лучше ServiceAccount с короткоживущим токеном |
| terraform из старого образа | releases.hashicorp.com отдаёт 404 по региону | нестандартная сборка, зафиксировано в Dockerfile |
| Telegram через прокси Koala Clash | прямой доступ к api.telegram.org закрыт | уведомления зависят от запущенного прокси и IP шлюза WSL |
| HelmChartConfig для Traefik | k3s управляет Traefik сам, values докидываются штатно | значения дублируются в двух местах (чарт и конфиг k3s) |
| Локальный Terraform state | учебная лаборатория, один инженер | нет блокировок и бэкапа; для команды — S3/MinIO backend |
