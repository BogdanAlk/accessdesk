# Сканирование образа AccessDesk (Trivy)

## Итог: 0 HIGH / 0 CRITICAL после обновления

Повторный скан образа `f2033ab` (собран Jenkins'ом после обновления
`fastapi==0.133.0`, `starlette==1.3.1`, `python-multipart==0.0.30`,
`--ignore-unfixed`, база та же Debian 13.8 / 87 пакетов ОС):

```bash
bash scripts/trivy-scan.sh f2033ab
# HIGH=0 CRITICAL=0  -> docs/security/trivy-f2033ab.txt
```

Отчёты: `docs/security/trivy-f2033ab.txt`, `docs/security/trivy-f2033ab.json` —
добавлены в коммите `9be1419` (файлы попали в git, несмотря на правило
`.gitignore` для `docs/security/trivy-*.{json,txt}`; при следующем скане
проверьте `git status`). Все 6 HIGH старого образа `f39b27f` относились к
`python-multipart` и `starlette` и закрыты обновлением. Новый образ выкачен в
кластер (Helm rev 8, чарт 0.1.2). В пайплайне гейта Trivy пока нет.

## Что и как (первый скан, до исправления)

```bash
# образ собран Jenkins'ом в сборке #10 (тег = SHA коммита)
bash scripts/trivy-scan.sh f39b27f
```

Скрипт запускает `aquasec/trivy:0.77.0` через Docker-сокет, сканирует образ
`accessdesk/app:f39b27f` (база `python:3.12-slim`, Debian 13.8, 87 пакетов ОС
+ Python-пакеты), сохраняет полный JSON и текстовый отчёт рядом:

- `docs/security/trivy-f39b27f.txt`
- `docs/security/trivy-f39b27f.json`

Фильтры: `--severity HIGH,CRITICAL --ignore-unfixed` — показываются только
уязвимости с доступным исправлением и высоким/критическим рейтингом.

## Результат (2026-12-27 12:44 UTC)

```
HIGH=6 CRITICAL=0
Detected OS family="debian" version="13.8"  pkg_num=87
python-pkg: 1 language-specific file
```

- 6 HIGH, 0 CRITICAL — все с доступным исправлением (иначе были бы скрыты
  фильтром `--ignore-unfixed`).
- Уязвимости относятся к базовому образу `python:3.12-slim` и/или pip-пакетам;
  точные ID и версии — в `trivy-f39b27f.txt`.

## Что с этим делать ( remediation )

1. **Обновить базовый образ**: `python:3.12-slim` — тег плавающий, но
   локальный кэш Docker мог застыть; пересобрать с `--pull` или закрепить
   digest свежего образа.
2. **Обновить pip-зависимости**: `requirements.txt` — bumped версии библиотек
   (FastAPI/starlette, uvicorn, sqlalchemy и т.д.), пересобрать wheels.
   Trivy покажет `PkgName InstalledVersion -> FixedVersion` — брать оттуда.
3. **Добавить гейт в Jenkins**: стадия после `Build image` —
   `bash scripts/trivy-scan.sh "$TAG"`; пока политика — «не блокировать, но
   печатать отчёт», затем — fail при CRITICAL (можно начать с `--exit-code 1
   --severity CRITICAL`).
4. Повторить скан после обновлений; цель — 0 HIGH/CRITICAL с доступным фиксом.

## Ограничения подхода

- Скан сделан **вручную**, в Jenkins как стадия не встроен (скрипт готов,
  место в пайплайне — после `Build image`).
- Проверяются только ОС-пакеты и Python-библиотеки; конфигурация (dockerfile,
  секреты, IaC) не сканируется — для этого нужны `trivy config`, `trivy fs`,
  `trivy repo` и отдельный scanner для манифестов k8s/Helm.
- База уязвимостей тянется с `ghcr.io` при первом запуске (кэш в томе
  `trivy_cache`); при недоступности ghcr.io — зеркало
  `mirror.gcr.io/aquasecurity/trivy-db`.
- `--ignore-unfixed` скрывает уязвимости без исправления; для полной картины
  запускайте без этого флага и смотрите их отдельно.
