#!/usr/bin/env bash
# Сканирование образа AccessDesk на уязвимости через Trivy (Docker-образ aquasec/trivy).
#
# Использование:
#   bash scripts/trivy-scan.sh                       # тег = git HEAD (short=7)
#   bash scripts/trivy-scan.sh f39b27f               # конкретный тег
#
# Что делает: качает образ из локального Docker-демона (он же собран Jenkins'ом),
# сканирует слои ОС + Python-пакеты, пишет полный JSON и текстовый отчёт в
# docs/security/trivy-<TAG>.{json,txt}. Код возврата 1, если найдены
# HIGH/CRITICAL (удобно для гейта в CI), 0 — если чисто.
#
# Сеть: Trivy тянет базу уязвимостей с ghcr.io при первом запуске (кэш в
# docker-томе trivy_cache). Если ghcr.io недоступен — смотри примечание внизу.

set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
TAG="${1:-$(git -C "$REPO" rev-parse --short=7 HEAD)}"
IMAGE="accessdesk/app:$TAG"
TRIVY_IMAGE="${TRIVY_IMAGE:-aquasec/trivy:0.77.0}"
OUT_DIR="$REPO/docs/security"
mkdir -p "$OUT_DIR"

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "Образ $IMAGE не найден в локальном Docker. Сначала соберите его (Jenkins Build image)."
  exit 2
fi

echo "=== Trivy scan: $IMAGE (image $TRIVY_IMAGE) ==="
# --exit-code 0: показываем отчёт, не валим скрипт; статус считаем сами по JSON.
docker run --rm \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v trivy_cache:/root/.cache/trivy \
  -v "$OUT_DIR":/out \
  "$TRIVY_IMAGE" image \
    --no-progress \
    --severity HIGH,CRITICAL \
    --ignore-unfixed \
    --format json \
    --output "/out/trivy-$TAG.json" \
    --exit-code 0 \
    "$IMAGE" 2>&1 | tail -5

if [ ! -s "$OUT_DIR/trivy-$TAG.json" ]; then
  echo "JSON-отчёт пуст — вероятно, Trivy не смог скачать базу уязвимостей (ghcr.io)."
  echo "Проверьте вручную: docker run --rm $TRIVY_IMAGE image $IMAGE"
  exit 3
fi

if command -v python3 >/dev/null 2>&1; then
  python3 - "$OUT_DIR/trivy-$TAG.json" "$OUT_DIR/trivy-$TAG.txt" <<'PY'
import json, sys
src, dst = sys.argv[1], sys.argv[2]
data = json.load(open(src))
lines, total = [], {"HIGH": 0, "CRITICAL": 0}
for res in data.get("Results", []):
    target = res.get("Target", "?")
    vulns = res.get("Vulnerabilities", [])
    if not vulns:
        continue
    lines.append(f"\n## {target}")
    for v in vulns:
        sev = v.get("Severity", "?")
        total[sev] = total.get(sev, 0) + 1
        fixed = v.get("FixedVersion", "-")
        lines.append(f"  {sev:8s} {v.get('VulnerabilityID','?')}  {v.get('PkgName','?')} {v.get('InstalledVersion','?')} -> {fixed}  {v.get('Title','')[:90]}")
open(dst, "w", encoding="utf-8").write(
    f"Trivy scan {data.get('ArtifactName','')}  ({data.get('CreatedAt','')})\n"
    + f"HIGH={total.get('HIGH',0)} CRITICAL={total.get('CRITICAL',0)}\n" + "\n".join(lines) + "\n")
print(f"HIGH={total.get('HIGH',0)} CRITICAL={total.get('CRITICAL',0)}  -> {dst}")
sys.exit(1 if total.get("HIGH", 0) or total.get("CRITICAL", 0) else 0)
PY
  RC=$?
else
  echo "python3 не найден — смотрите JSON: $OUT_DIR/trivy-$TAG.json"
  RC=0
fi

echo "Отчёты: $OUT_DIR/trivy-$TAG.txt и .json"
# Примечание: если ghcr.io недоступен, попробуйте зеркало базы:
#   --db-repository mirror.gcr.io/aquasecurity/trivy-db
# или скачайте trivy-db вручную и передайте --offline-scan с кэшем.
exit $RC
