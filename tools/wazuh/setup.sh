#!/usr/bin/env bash
# Поднять Wazuh 4.14 (single-node: manager + indexer + dashboard) на хосте WSL.
# Официальный wazuh-docker клонируется в ~/wazuh-docker (вне репозитория AccessDesk).
#
# Требования: Docker с compose v2, ~3 ГБ RAM (indexer 1 ГБ heap), доступ к github.com
# и к registry (docker hub/github container registry).
#
# Использование:  bash tools/wazuh/setup.sh [--rotate-passwords]
#   --rotate-passwords — после подъёма стека сменить дефолтные пароли
#   (admin, kibanaserver, wazuh-wui) скриптом rotate-passwords.sh.
set -euo pipefail

DEST="${WAZUH_DIR:-$HOME/wazuh-docker}"
TAG="${WAZUH_TAG:-v4.14.12}"
ROTATE=0
for arg in "$@"; do
  case "$arg" in
    --rotate-passwords) ROTATE=1 ;;
    *) echo "Неизвестный аргумент: $arg"; exit 2 ;;
  esac
done

echo "=== 1. Проверка памяти и docker ==="
free -h | head -2
docker info >/dev/null || { echo "Docker не доступен"; exit 1; }

echo
echo "=== 2. Официальный wazuh-docker $TAG в $DEST ==="
if [ ! -d "$DEST/single-node" ]; then
  git clone --depth 1 --branch "$TAG" https://github.com/wazuh/wazuh-docker.git "$DEST" \
    || { echo "git clone не удался — сеть до github? попробуйте позже"; exit 2; }
else
  echo "уже склонирован: $DEST"
fi

echo
echo "=== 3. vm.max_map_count для OpenSearch/Wazuh indexer ==="
CUR=$(cat /proc/sys/vm/max_map_count)
if [ "$CUR" -lt 262144 ]; then
  sudo sysctl -w vm.max_map_count=262144
else
  echo "уже $CUR"
fi

cd "$DEST/single-node"

echo
echo "=== 4. Генерация сертификатов (один раз) ==="
if [ ! -f config/wazuh_indexer_ssl_certs/root-ca.pem ]; then
  docker compose -f generate-indexer-certs.yml run --rm generator
else
  echo "сертификаты уже есть"
fi

echo
echo "=== 5. Запуск стека ==="
docker compose up -d

echo
echo "=== 6. Ожидание готовности (до 3 минут) ==="
for i in $(seq 1 36); do
  PS=$(docker compose ps --format '{{.Name}} {{.Status}}' 2>/dev/null || true)
  echo "$PS" | tr '\n' ';'; echo
  if echo "$PS" | grep -qi 'wazuh-manager.*healthy' && echo "$PS" | grep -qi 'wazuh-indexer.*healthy'; then
    echo "оба healthy"
    break
  fi
  sleep 5
done

echo
echo "=== 7. Итог ==="
docker compose ps
echo
if [ "$ROTATE" = 1 ]; then
  echo "=== 8. Смена дефолтных паролей ==="
  WAZUH_DIR="$DEST/single-node" bash "$(cd "$(dirname "$0")" && pwd)/rotate-passwords.sh"
else
  echo "Dashboard: https://localhost:443  (admin / SecretPassword — ДЕФОЛТ из docker-compose.yml)."
  echo "Сменить дефолты:  bash tools/wazuh/setup.sh --rotate-passwords   (или напрямую rotate-passwords.sh)."
fi
echo "Manager API: https://localhost:55000"
echo "Проверка агентов (после установки):  docker exec \\$(docker ps -qf name=wazuh.manager) /var/ossec/bin/agent_control -l"
