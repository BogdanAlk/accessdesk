#!/usr/bin/env bash
# Wazuh FIM real-time демо для AccessDesk.
#   1. кладёт agent.conf (realtime на /etc/hosts) в общую папку группы default
#   2. перезапускает wazuh.manager (docker), чтобы разослать конфиг агентам
#   3. перезапускает wazuh-agent на k3s-cp-01 через systemd (агент забирает merged-конфиг)
#   4. меняет /etc/hosts и ждёт НОВЫЙ FIM-алерт (rule.id 550..554 или 100300)
#   5. печатает сводку по алерту и последние строки integrations.log
#
# Использование:  bash tools/wazuh/fim-demo.sh
# ВАЖНО: агента перезапускать только через systemctl, НЕ через
# `/var/ossec/bin/wazuh-control restart` из Ansible: процесс, запущенный так,
# живёт в cgroup ansible-сессии и умирает (SIGTERM) при её закрытии —
# именно поэтому k3s-cp-01 стал Disconnected.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
export ANSIBLE_CONFIG="$REPO/infra/ansible/ansible.cfg"
MANAGER=$(docker ps -qf name=wazuh.manager)
[ -n "$MANAGER" ] || { echo "wazuh.manager не запущен"; exit 1; }
WAZUH_DIR="$HOME/wazuh-docker/single-node"
ALERTS=/var/ossec/logs/alerts/alerts.json

echo "=== 1. agent.conf для группы default ==="
if docker exec "$MANAGER" grep -q 'realtime="yes"' /var/ossec/etc/shared/default/agent.conf 2>/dev/null; then
  echo "agent.conf уже содержит realtime=yes"
else
  docker exec -i "$MANAGER" tee /var/ossec/etc/shared/default/agent.conf >/dev/null < "$REPO/tools/wazuh/agent.conf"
  echo "скопирован tools/wazuh/agent.conf"
fi

echo
echo "=== 2. Перезапуск менеджера (docker compose restart wazuh.manager) ==="
docker compose -f "$WAZUH_DIR/docker-compose.yml" restart wazuh.manager >/dev/null
sleep 30
echo "ждём, пока все агенты станут Active (до 120 с)..."
for i in $(seq 1 24); do
  CTL=$(docker exec "$MANAGER" /var/ossec/bin/agent_control -l 2>/dev/null || true)
  if [ "$(grep -c 'Active' <<<"$CTL" || true)" -ge 4 ] && ! grep -q 'Disconnected' <<<"$CTL"; then
    echo "все агенты Active"; break
  fi
  sleep 5
done
docker exec "$MANAGER" /var/ossec/bin/agent_control -l || true

echo
echo "=== 3. Перезапуск wazuh-agent на k3s-cp-01 ЧЕРЕЗ systemd ==="
ansible k3s-cp-01 -b -m systemd -a 'name=wazuh-agent state=restarted' >/dev/null
echo "  systemd: wazuh-agent restarted (k3s-cp-01)"
sleep 25
docker exec "$MANAGER" /var/ossec/bin/agent_control -l | grep -E 'k3s-cp-01|Name' || true

# Считаем ВСЕ строки alerts.json до изменения — потом смотрим только новые.
lines_in_alerts() { docker exec "$MANAGER" sh -c "wc -l < $ALERTS 2>/dev/null" | tr -d '\r '; }
BEFORE=$(lines_in_alerts)
echo "строк в alerts.json до изменения: $BEFORE"

echo
echo "=== 4. Меняем /etc/hosts на k3s-cp-01 ==="
ansible k3s-cp-01 -b -m shell -a 'echo "# wazuh fim realtime $(date -u)" >> /etc/hosts'

echo
echo "=== 5. Ждём НОВЫЙ FIM-алерт (rule.id 550..554 или 100300), до 180 с ==="
NEW=""
for i in $(seq 1 36); do
  NOW=$(lines_in_alerts)
  if [ "${NOW:-0}" -gt "$BEFORE" ]; then
    # все строки, добавленные с момента BEFORE (файл только дописывается)
    NEW=$(docker exec "$MANAGER" sh -c "tail -n +$((BEFORE + 1)) $ALERTS" || true)
    if grep -qE '"id":"(550|551|552|553|554|100300)"' <<<"$NEW"; then
      break
    fi
  fi
  [ $((i % 6)) -eq 0 ] && echo "  ...ждём (строк $NOW, было $BEFORE)"
  sleep 5
done

if [ -n "$NEW" ]; then
  # скрипт — во временный файл, JSON-строки — через stdin (heredoc и pipe одновременно нельзя)
  SUM_PY=$(mktemp)
  cat > "$SUM_PY" <<'PY'
import json, sys
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        a = json.loads(line)
    except Exception:
        continue
    r, s, ag = a.get("rule", {}), a.get("syscheck", {}), a.get("agent", {})
    print(a.get("timestamp"), "| rule", r.get("id"), "| level", r.get("level"),
          "|", ag.get("name"), "|", s.get("path"), "|", r.get("description"))
    print("   groups:", ",".join(r.get("groups", [])))
    if s.get("diff"):
        print("   diff:", repr(s.get("diff")))
PY
  echo "$NEW" | python3 "$SUM_PY"
  rm -f "$SUM_PY"
else
  echo "новых алертов не появилось — проверь: docker exec $MANAGER tail -40 /var/ossec/logs/ossec.log"
fi

echo
echo "=== 6. Интеграция Telegram ==="
if docker exec "$MANAGER" sh -c 'test -s /var/ossec/logs/integrations.log'; then
  docker exec "$MANAGER" tail -3 /var/ossec/logs/integrations.log | cut -c1-300
else
  echo "  /var/ossec/logs/integrations.log пуст или отсутствует — интеграция ещё не отправляла"
  echo "  диагностика: docker exec $MANAGER grep -i 'custom-telegram' /var/ossec/logs/ossec.log | tail -3"
fi
