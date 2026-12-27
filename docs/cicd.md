# CI/CD: Jenkins → Nexus → Helm → k3s

Полный цикл доставки AccessDesk: коммит в Git → Jenkins прогоняет проверки,
собирает образ с тегом SHA, публикует его в Nexus и сам обновляет Helm-релиз
в k3s, затем делает smoke-проверку и откатывает при её провале.

## Что в Jenkins

Задание `accessdesk-terraform-ci` (Pipeline script — в UI; та же версия лежит
в `tools/jenkins/Jenkinsfile`). Образ Jenkins — `accessdesk/jenkins:2.580.3-terraform`
(пересобран: terraform + kubectl + helm). Jenkins запущен в Docker на хосте
WSL; k3s — в ВМ libvirt.

Стадии сборки:

| Стадия | Что делает |
|---|---|
| Checkout | копирует `infra/terraform` в workspace |
| Terraform fmt | `terraform fmt -check -diff` |
| Terraform init | `terraform init -backend=false`, провайдер из локального зеркала (`TF_CLI_CONFIG_FILE`) |
| Terraform validate | `terraform validate -no-color` |
| App tests | `docker compose build app`, `up -d db cache`, `pytest -q` в контейнере (13 тестов) |
| Build image | `TAG=$(git rev-parse --short=7 HEAD)`, `docker build -t accessdesk/app:$TAG` |
| Push to Nexus | `docker login localhost:8082` (credentials `nexus-docker`), tag → `localhost:8082/accessdesk/app:$TAG`, push |
| Deploy to k3s | `helm upgrade --install accessdesk deploy/helm/accessdesk -n accessdesk --set image.tag=$TAG --atomic --wait --timeout 7m` → `rollout status` → `scripts/smoke.sh` |

Стадия `Deploy to k3s` (подробно):

1. `KUBECONFIG=/run/secrets/kubeconfig` — kubeconfig смонтирован в контейнер
   из `~/.kube/accessdesk.yaml` (владелец — пользователь WSL, uid 1000; Jenkins uid 1000).
   Файл в Git не хранится.
2. `PREV` — номер предыдущей ревизии из `helm history`.
3. `helm upgrade --install ... --atomic --wait`. `--atomic` сам откатывает
   релиз, если поды не стали готовы/не прошли пробы за timeout.
4. `kubectl rollout status deploy/accessdesk-accessdesk --timeout=180s`.
5. `scripts/smoke.sh` — `/healthz`, `/readyz`, `/login` через Ingress
   (`Host: accessdesk.local`) на `192.168.122.228`; печатает коды и `SMOKE OK`.
   Если smoke не прошёл — `helm rollback accessdesk $PREV --wait --timeout 5m`
   и сборка красная.
6. `helm history` и `kubectl get pods -o wide` печатаются в лог сборки.

## Подготовка Jenkins (один раз)

- Образ с kubectl/helm: `tools/jenkins/Dockerfile`. Важно: `releases.hashicorp.com`
  для региона отдаёт 404 / «Content not available in your region», поэтому
  terraform НЕ скачивается, а копируется из старого образа
  `accessdesk/jenkins:2.580.3-terraform`:
  `COPY --from=saved-terraform /usr/local/bin/terraform ...`
  (`Dockerfile.local-terraform` — этот вариант, он же положен как `Dockerfile`).
- `tools/jenkins/compose.yaml` монтирует:
  `${HOME}/.kube/accessdesk.yaml:/run/secrets/kubeconfig:ro`.
- Пересборка: `cd tools/jenkins && DOCKER_GID=$(getent group docker | cut -d: -f3) docker compose up -d --build`.
- Текст пайплайна вставляется в Configure → Pipeline script (Jenkins не читает
  Jenkinsfile из SCM). Перед запуском сборки нужны работающие Nexus (порт 8082)
  и Zabbix, если хотите видеть алерты; память — освобождать Zabbix на время
  сборки при нехватке.
- `Nexus` стартует 40–60 с (JVM); `curl http://localhost:8082/v2/` → `401`
  значит «жив».

## Доказательство: сборка #10 (2026-12-27 12:24 UTC)

- `13 passed` (App tests);
- Build image: тег `f39b27f` = `git rev-parse --short=7 HEAD`;
- Push to Nexus: `Login Succeeded`, `f39b27f: digest: sha256:...`;
- Deploy to k3s: `Release "accessdesk" has been upgraded`, `REVISION: 7`;
- `deployment "accessdesk-accessdesk" successfully rolled out`;
- smoke: `/healthz=200 /readyz=200 /login=200` → `SMOKE OK (ingress 192.168.122.228)`;
- поды: `accessdesk-accessdesk-67898f7c4c-*` — 2 шт. на `k3s-w-02` и `k3s-w-01`;
- образ в Deployment: `192.168.122.1:8082/accessdesk/app:f39b27f`;
- Jenkins: `Finished: SUCCESS`.

Первый зелёный прогон нового пайплайна: #9 упал на `Push to Nexus`
(`connection refused` — Nexus был остановлен), после его запуска #10 прошёл
целиком. Это нормальный порядок: пайплайн честно показал отсутствие
зависимости.

## Helm rollback: демонстрация

`helm history accessdesk -n accessdesk`:

| REV | CHART | STATUS | DESCRIPTION |
|---|---|---|---|
| 1 | accessdesk-0.1.0 | superseded | Install complete |
| 2 | accessdesk-0.1.1 | superseded | Upgrade complete (preStop + Traefik preStop) |
| 3 | accessdesk-0.1.1 | failed | Upgrade "accessdesk" failed: context deadline exceeded |
| 4 | accessdesk-0.1.1 | superseded | Rollback to 2 |
| 5 | accessdesk-0.1.0 | superseded | Rollback to 1 |
| 6 | accessdesk-0.1.1 | superseded | Rollback to 2 |
| 7 | accessdesk-0.1.1 | deployed | Upgrade complete (образ f39b27f) |

### «Плохой релиз» — несуществующий тег образа

```bash
helm upgrade accessdesk deploy/helm/accessdesk -n accessdesk \
  --set image.tag=deadbee --atomic --wait --timeout 2m
```

Ревизия 3 — `failed: context deadline exceeded`: новые поды не смогли
скачать `.../accessdesk/app:deadbee` (ImagePullBackOff), `--atomic` сам
откатил релиз на ревизию 2. Итог: `helm history` показывает `failed` и
`Rollback to 2`, приложение осталось на прежнем образе; `scripts/smoke.sh`
после этого дал `SMOKE OK`.

### Ручной откат и возврат

```bash
helm rollback accessdesk 1 -n accessdesk --wait --timeout 5m   # rev 5 (чарт 0.1.0, без preStop)
helm rollback accessdesk 2 -n accessdesk --wait --timeout 5m   # rev 6 (чарт 0.1.1, preStop вернулся)
```

Обе команды проверены: `helm history` показывает ревизии 5 и 6, поды
обновлялись, после возврата на 2 lifecycle.preStop снова в манифесте
(`kubectl -n accessdesk get deploy accessdesk-accessdesk -o jsonpath='{.spec.template.spec.containers[0].lifecycle}'`).

### Что стоит помнить на защите

- Ревизия в Helm — это снимок чарта+values конкретного выпуска; `--atomic`
  делает дополнительную ревизию `Rollback to N`, номер которой = номер
  последней ревизии на момент отката.
- `--atomic` лечит неуспешный upgrade, но не «тихо сломанный» релиз: для
  этого нужен `smoke.sh` после rollout'а (в пайплайне — есть).
- `helm rollback N` восстанавливает состояние, но не переписывает историю:
  старые `failed`-ревизии остаются видны.

## Скрипты

- `scripts/smoke.sh` — smoke-проверка (`/healthz`, `/readyz`, `/login`):
  сначала пробует Ingress на `192.168.122.228` (с `Host: accessdesk.local`),
  затем остальные узлы, затем `kubectl port-forward` (для запуска оттуда,
  откуда сеть ВМ недоступна). Код возврата 0 — `SMOKE OK`.
- `scripts/probe-ingress.sh` — длительный внешний пробник для drain-демо.
- `tools/zabbix/*.py` — настройка мониторинга (не входит в пайплайн).

## Ограничения

- Пайплайн запускается вручную (Build Now) — ручной prod-деплой по коммиту,
  разумный компромисс для стенда; автоматического триггера на push нет.
- Нет стадии сканирования образа (Trivy) — «плюс» из плана, отложено.
- kubeconfig смонтирован в Jenkins — это доступ к кластеру; файл не в Git,
  но в идеале кластер выдаёт Jenkins короткоживущий токен через ServiceAccount.
- `terraform fmt/init/validate` и тесты приложения идут в одном пайплайне;
  `terraform plan/apply` пайплайн не делает (только проверки конфигурации).
- Кэши Docker-образов и слоёв ускоряют сборку; `docker build` в Jenkins —
  python:3.12-slim из кэша.
