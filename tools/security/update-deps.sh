#!/usr/bin/env bash
# Обновление зависимостей AccessDesk под исправления Trivy (6 HIGH):
#   fastapi==0.115.6 -> 0.133.0  (первая версия с поддержкой Starlette 1.x)
#   starlette==0.41.3 -> 1.3.1   (CVE-2025-62727, CVE-2026-48818, CVE-2026-54283)
#   python-multipart==0.0.20 -> 0.0.30 (CVE-2026-24486, -42561, -53539)
# Затем собирает образ и гоняет тесты в compose. При падении тестов возвращает
# app/requirements.txt из резервной копии.
#
# Использование:  bash tools/security/update-deps.sh
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
REQ="$REPO/app/requirements.txt"
[ -f "$REQ" ] || { echo "Нет $REQ"; exit 1; }
cp "$REQ" "$REQ.bak-accessdesk-deps"

python3 - "$REQ" <<'PY'
import re, sys
p = sys.argv[1]
text = open(p, encoding="utf-8").read()
new = {"fastapi": "0.133.0", "starlette": "1.3.1", "python-multipart": "0.0.30"}
found = set()
out = []
for line in text.splitlines():
    m = re.match(r"^\s*(fastapi|starlette|python-multipart)(\[[^\]]*\])?\s*(==|>=|~=|<=|>)\s*([^;#\s]+)", line, re.I)
    if m:
        name = m.group(1).lower()
        extras = m.group(2) or ""
        out.append(f"{name}{extras}=={new[name]}")
        found.add(name)
    else:
        out.append(line)
for name, ver in new.items():
    if name not in found:
        out.append(f"{name}=={ver}")
open(p, "w", encoding="utf-8").write("\n".join(out) + "\n")
print("Новые пины:")
for line in out:
    if re.match(r"^(fastapi|starlette|python-multipart)\b", line, re.I):
        print("  " + line)
PY

cd "$REPO/deploy/compose"
echo "=== build app + тесты ==="
docker compose build app
docker compose up -d db cache
if docker compose run --rm app python -m pytest -q -p no:cacheprovider; then
  echo "ТЕСТЫ ПРОШЛИ. Дальше: git add app/requirements.txt && git commit && запустить Jenkins job."
else
  echo "ТЕСТЫ УПАЛИ — возвращаю app/requirements.txt из $REQ.bak-accessdesk-deps"
  cp "$REQ.bak-accessdesk-deps" "$REQ"
  echo "Пришли вывод pytest выше — подберём совместимые версии."
  exit 1
fi
