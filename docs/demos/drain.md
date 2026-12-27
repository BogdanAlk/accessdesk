# Drain узла k3s под внешним HTTP-пробником

Как проверяли, что кластер переживает плановое выключение узла,
и что при этом реально увидел внешний клиент.

## Коротко

- AccessDesk развёрнут в k3s: Deployment `accessdesk-accessdesk` — 2 реплики,
  `podAntiAffinity` (реплики на разных узлах), PDB `minAvailable: 1`,
  rolling update `maxUnavailable: 0`, `maxSurge: 1`.
- Ingress — встроенный Traefik, переведён на 2 реплики и PDB через
  `HelmChartConfig` (`deploy/k3s/traefik-config.yaml`).
- Внешний пробник раз в 0.5 с делал `GET http://192.168.122.228/login`
  с заголовком `Host: accessdesk.local`, то есть шёл через ingress на `k3s-cp-01`.
- `kubectl drain` вытеснил поды с узла, они переехали на другие узлы,
  `kubectl uncordon` вернул узел в строй.
- До включения `preStop` сервис пережил drain, но без ошибок не обошлось:
  в окне переключения зафиксированы 2 неуспешных запроса (502 и таймаут) из 93.
- После добавления `preStop: sleep 15` (приложение и Traefik) и
  `terminationGracePeriodSeconds` 30/45 выполнен канонический замер
  (`scripts/drain-demo.sh k3s-w-02`, 12:36:05–12:36:46 UTC): **85 запросов,
  85 × `200`, `failed=0`**; drain вытеснил и под приложения, и реплику Traefik,
  новые поды поднялись на `k3s-w-01`, на `k3s-cp-01` реплики не перезапускались.

## Результаты прогонов

| Прогон (UTC) | Что делали | Всего | 200 | 502 | 000 (таймаут 3 с) |
|---|---|---:|---:|---:|---:|
| 09:25:38–09:27:47 | baseline, без drain | 265 | 265 | 0 | 0 |
| 09:32:38–09:35:58 | drain `k3s-w-01` (во время rolling update Traefik) | 408 | 406 | 1 | 1 |
| 09:58:36–09:59:23 | drain `k3s-w-02`, Traefik уже 2/2 на разных узлах | 93 | 91 | 1 | 1 |
| 12:09:46–12:10:43 | preStop включён; **вероятно** совпал с drain `k3s-w-02` (см. ниже) | 119 | 119 | 0 | 0 |
| 12:29:15–12:29:46 | контрольный замер в покое, без drain | 63 | 63 | 0 | 0 |
| 12:36:05–12:36:46 | **канонический замер**: `scripts/drain-demo.sh k3s-w-02`, drain 12:36:15–12:36:35 внутри окна | 85 | 85 | 0 | 0 |

CSV пробников лежат рядом в `docs/demos/`:
`probe-drain-20261227T092538Z.csv` (baseline),
`probe-drain-20261227T093238Z.csv`, `probe-drain-20261227T095836Z.csv`,
`probe-drain-20261227T120946Z.csv`, `probe-drain-20261227T122915Z.csv`,
`probe-drain-20261227T123605Z.csv`.

## Канонический замер после preStop (12:36 UTC) — главное доказательство

Команда: `bash scripts/drain-demo.sh k3s-w-02` — скрипт сам запускает пробник в
фоне, печатает время до/после и сводку в одном выводе.

До drain (`BEFORE 12:36:04 UTC`): AccessDesk `...-bggc7` на `k3s-cp-01` и
`...-pplhx` на `k3s-w-02`; Traefik `...-lhflc` на `k3s-cp-01` и `...-hr5ct` на
`k3s-w-02`.

Окно замера: **12:36:05–12:36:46 UTC**, `total=85 failed=0`, все 85 — `HTTP 200`.
Drain шёл **12:36:15–12:36:35 UTC** — целиком внутри окна.

```
=== DRAIN START: 2026-12-27 12:36:15 UTC ===
node/k3s-w-02 cordoned
evicting pod kube-system/traefik-66bdfbc5b4-hr5ct
evicting pod accessdesk/accessdesk-accessdesk-67898f7c4c-pplhx
pod/accessdesk-accessdesk-67898f7c4c-pplhx evicted
pod/traefik-66bdfbc5b4-hr5ct evicted
node/k3s-w-02 drained
=== DRAIN END: 2026-12-27 12:36:35 UTC ===
```

Сразу после drain: приложение — `...-2kvvr` на `k3s-w-01` (новый, 21 с) и
`...-bggc7` на `k3s-cp-01` (работал всё время, 7m16s); Traefik — `...-cprd8`
на `k3s-w-01` (21 с) и `...-lhflc` на `k3s-cp-01` (26m). В `12:36:36` —
`node/k3s-w-02 uncordoned`, все три узла `Ready`.

Итог: **с `preStop: sleep 15` на приложении и на Traefik и
`terminationGracePeriodSeconds` 30/45 плановый drain узла, на котором жили
и под приложения, и реплика ingress, прошёл без единой ошибки для внешнего
клиента — 85 из 85 запросов `200`.** Для сравнения: без preStop в том же
сценарии было 2 ошибки на 93 запроса.

## Показательный прогон: drain k3s-w-02 (09:58 UTC)

Перед прогоном:

- `traefik` Deployment `2/2`: `...swvtk` на `k3s-cp-01`, `...mfffw` на `k3s-w-02`;
- AccessDesk `2/2`: `...x9qsj` на `k3s-cp-01`, `...zvw9v` на `k3s-w-02`;
- все узлы `Ready`, PDB `traefik` и `accessdesk-accessdesk` — `minAvailable: 1`.

В одном окне WSL запущен пробник:

```bash
cd ~/accessdesk
bash scripts/probe-ingress.sh
# probe started: http://192.168.122.228/login (Host: accessdesk.local), interval 0.5s
```

В другом окне — drain узла:

```bash
kubectl drain k3s-w-02 --ignore-daemonsets --delete-emptydir-data --timeout=180s
```

Вывод:

```
node/k3s-w-02 cordoned
Warning: ignoring DaemonSet-managed Pods: kube-system/svclb-traefik-f3ed2180-dhj5b
evicting pod kube-system/traefik-5f488cf5c6-mfffw
evicting pod accessdesk/accessdesk-accessdesk-8867f97b9-zvw9v
pod/accessdesk-accessdesk-8867f97b9-zvw9v evicted
pod/traefik-5f488cf5c6-mfffw evicted
node/k3s-w-02 drained
```

Сразу после drain:

```
NAME                                    READY   STATUS    RESTARTS   AGE    NODE
accessdesk-accessdesk-8867f97b9-72c52   0/1     Running   0          10s    k3s-w-01
accessdesk-accessdesk-8867f97b9-x9qsj   1/1     Running   0          45m    k3s-cp-01
traefik-5f488cf5c6-nsv8n                0/1     Running   0          10s    k3s-w-01
traefik-5f488cf5c6-swvtk                1/1     Running   0          27m    k3s-cp-01
```

Новые поды (и приложения, и Traefik) получили IP на `k3s-w-01`; на `k3s-cp-01`
реплики не перезапускались. Затем узел возвращён:

```bash
kubectl uncordon k3s-w-02
kubectl -n kube-system rollout status deploy/traefik --timeout=120s
kubectl -n accessdesk rollout status deploy/accessdesk-accessdesk --timeout=120s
# deployment "traefik" successfully rolled out
# deployment "accessdesk-accessdesk" successfully rolled out
```

Сводка пробника:

```
start_utc: 2026-12-27T09:58:36Z
end_utc:   2026-12-27T09:59:23Z
total=93 failed=2
  HTTP 000: 1
  HTTP 200: 91
  HTTP 502: 1
```

Строки с ошибками:

```
09:58:54 ERROR code=502 time=0.003655s
09:58:58 ERROR code=000 time=2.999484s
```

Оба запроса попали в окно drain; после них до остановки пробника (09:59:23)
шли только `200`. Новые поды стартовали, `rollout status` обеих Deployment
завершился успешно.

## Промежуточный прогон: drain k3s-w-01 (09:32 UTC)

Этот прогон шёл сразу после применения `HelmChartConfig` (Traefik переводился
на 2 реплики). Новая реплика на `k3s-w-02` ещё докачивала образ, поэтому
фактически работала одна старая реплика Traefik. Drain `k3s-w-01` вытеснил
и её, и под приложения. Пробник поймал 2 ошибки (`09:32:47` 502 и
`09:32:51` таймаут) — ожидаемо, так как ingress в этот момент был в одном
экземпляре. Этот прогон показателен не как проверка HA, а как пример того,
что drain во время rolling update (или при одной реплике ingress) ломает
доступность.

## Почему 2 ошибки, хотя реплики 2/2

- PDB `minAvailable: 1` гарантирует, что при добровольном вытеснении в кластере
  останется работающий под, а не что каждый HTTP-запрос в момент переключения
  получит `200`.
- При eviction пода трафика (Traefik на вытесняемом узле, либо backend-пода)
  Service endpoint'ы и правила iptables/kube-proxy на узлах обновляются
  не мгновенно. В это короткое окно часть запросов может попасть на уже
  останавливаемый под (502) или повиснуть до таймаута (000).
- База данных и Redis здесь ни при чём: они на отдельной ВМ `data-01`
  (`192.168.122.134`) вне кластера и не переезжали.

## Ранние прогоны после включения preStop (2026-12-27 12:09–12:29 UTC)

Ниже — прогоны до канонического замера 12:36 UTC (он описан выше и является
основным доказательством). Эти замеры оставлены для полноты.

В Helm 0.1.1 добавлены `preStop: sleep 15` для приложения и для Traefik
(`HelmChartConfig`), `terminationGracePeriodSeconds` 30/45. После обновления
чарта и переката Traefik две реплики приложения — на `k3s-w-02` и `k3s-cp-01`,
две реплики Traefik — на `k3s-w-02` и `k3s-w-01`.

Drain `k3s-w-02` (сделан до прогона `site-time.yml`, который напечатал `12:10:47 UTC`):

```
evicting pod kube-system/traefik-66bdfbc5b4-t5s8t
evicting pod accessdesk/accessdesk-accessdesk-5cf58bd7f4-hmksn
pod/accessdesk-accessdesk-5cf58bd7f4-hmksn evicted
pod/traefik-66bdfbc5b4-t5s8t evicted
node/k3s-w-02 drained
```

После drain / после uncordon: под приложения — на `k3s-w-01` и `k3s-cp-01`,
Traefik — на `k3s-w-01` и `k3s-cp-01`; все три узла `Ready`.

Пробники:

| Окно (UTC) | Всего | 200 | Ошибок | Что известно |
|---|---:|---:|---:|---|
| 12:09:46–12:10:43 | 119 | 119 | 0 | drain `k3s-w-02` шёл в этом окне (по времени до `12:10:47 UTC`), но **отметок времени в выводе `kubectl drain` нет** — точное попадание drain в окно не зафиксировано |
| 12:29:15–12:29:46 | 63 | 63 | 0 | контрольный замер без drain |

**Как это трактовать.** Эти два прогона (119/119 и 63/63) — чистые, но у
первого нет отметок времени drain в одном выводе. Строгое доказательство
получено отдельно, каноническим замером 12:36 UTC выше
(`scripts/drain-demo.sh k3s-w-02`: drain 12:36:15–12:36:35 внутри окна
12:36:05–12:36:46, 85/85 `200`, `failed=0`).

## Drain k3s-w-01 после деплоя #10 (образ f39b27f)

Drain `k3s-w-01` ещё раз, уже на финальном образе `f39b27f`:

```
node/k3s-w-01 cordoned
evicting pod kube-system/traefik-66bdfbc5b4-rgt2w
evicting pod accessdesk/accessdesk-accessdesk-67898f7c4c-xxftg
pod/accessdesk-accessdesk-67898f7c4c-xxftg evicted
pod/traefik-66bdfbc5b4-rgt2w evicted
node/k3s-w-01 drained
```

После drain: приложение — `...-bggc7` на `k3s-cp-01` и `...-pplhx` на `k3s-w-02`;
Traefik — `...-hr5ct` на `k3s-w-02` и `...-lhflc` на `k3s-cp-01`; затем
`node/k3s-w-01 uncordoned`, все три узла `Ready`. Пробник в этом прогоне не
запускался — подтверждено только штатное переразмещение подов без потери
реплик и готовность узлов.

## Что это значит для эксплуатации

- Плановый drain узла с двумя репликами приложения и двумя репликами ingress
  сервис не роняет и завершается штатно. До preStop в окне переключения
  фиксировались 2 неуспешных запроса (~4 с) на 93 (502 и таймаут).
- После включения `preStop: sleep 15` на приложении и Traefik и
  `terminationGracePeriodSeconds` 30/45 канонический замер (`drain-demo.sh`,
  12:36 UTC) показал **85 из 85 запросов `200`, `failed=0`**, причём drain
  (12:36:15–12:36:35) целиком лежал внутри окна пробника (12:36:05–12:36:46).
  Это и есть доказательство «ноль ошибок при drain» после доработки.
- Дальше можно увеличить число реплик ingress, но и 2 реплик с PDB и preStop
  достаточно, чтобы сервис пережил drain одного узла.

## Воспроизведение

```bash
# окно 1 — пробник
cd ~/accessdesk
bash scripts/probe-ingress.sh

# окно 2 — проверка и drain (узел выбрать по фактическому размещению подов)
kubectl -n accessdesk get pods -o wide
kubectl -n kube-system get pods -o wide -l app.kubernetes.io/name=traefik
kubectl drain k3s-w-02 --ignore-daemonsets --delete-emptydir-data --timeout=180s
kubectl uncordon k3s-w-02
kubectl -n kube-system rollout status deploy/traefik --timeout=120s
kubectl -n accessdesk rollout status deploy/accessdesk-accessdesk --timeout=120s
# окно 1: Ctrl+C — скрипт напечатает summary
```

Одной командой, с отметками времени drain в одном выводе со сводкой пробника:

```bash
bash scripts/probe-ingress.sh > /tmp/probe-drain.out 2>&1 &
PROBE=$!; sleep 10
date -u '+drain start: %Y-%m-%d %H:%M:%S UTC'
kubectl drain k3s-w-01 --ignore-daemonsets --delete-emptydir-data --timeout=180s
kubectl -n accessdesk get pods -o wide
kubectl -n kube-system get pods -o wide -l app.kubernetes.io/name=traefik
kubectl uncordon k3s-w-01
date -u '+uncordon: %Y-%m-%d %H:%M:%S UTC'
sleep 10; kill -INT $PROBE; wait $PROBE; cat /tmp/probe-drain.out
```
