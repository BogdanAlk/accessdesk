#!/usr/bin/env bash
# Канонический drain-замер: внешний HTTP-пробник и drain узла в одном выводе,
# с отметками времени до/после. Окно пробника накрывает drain и переезд подов.
#
# Использование:
#   bash scripts/drain-demo.sh k3s-w-02
#
# Узел подставить по фактическому размещению подов: нужен тот, где стоят
# и под приложения, и реплика Traefik (проверка ниже печатает оба списка).
# Требуется kubectl с доступом к кластеру (KUBECONFIG на хосте WSL).

set -u

NODE="${1:-k3s-w-02}"
cd "$(dirname "$0")/.."

OUT=/tmp/probe-drain.out
CSV_DIR=docs/demos

echo "=== BEFORE: $(date -u '+%Y-%m-%d %H:%M:%S UTC') ==="
kubectl -n accessdesk get pods -o wide
kubectl -n kube-system get pods -o wide -l app.kubernetes.io/name=traefik

# Пробник в фоне; сводку он печатает по SIGTERM (trap INT TERM в probe-ingress.sh).
bash scripts/probe-ingress.sh > "$OUT" 2>&1 &
PROBE=$!
sleep 10
echo "=== probe: $(head -1 "$OUT") ==="

echo "=== DRAIN START: $(date -u '+%Y-%m-%d %H:%M:%S UTC') ==="
kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=180s
echo "=== DRAIN END:   $(date -u '+%Y-%m-%d %H:%M:%S UTC') ==="

kubectl -n accessdesk get pods -o wide
kubectl -n kube-system get pods -o wide -l app.kubernetes.io/name=traefik
kubectl uncordon "$NODE"
echo "=== UNCORDON:    $(date -u '+%Y-%m-%d %H:%M:%S UTC') ==="
kubectl get nodes

sleep 10
kill -TERM "$PROBE" 2>/dev/null
wait "$PROBE" 2>/dev/null

echo "=== PROBE OUTPUT ==="
cat "$OUT"
echo "=== DONE: $(date -u '+%Y-%m-%d %H:%M:%S UTC') ==="
