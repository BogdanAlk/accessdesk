#!/usr/bin/env bash
# Внешний HTTP-пробник через Ingress Traefik (сеть libvirt 192.168.122.0/24).
# Шлёт GET на /login с заголовком Host: accessdesk.local, пишет CSV и по Ctrl+C
# печатает сводку: всего запросов / ошибок.
#
# Использование:
#   bash scripts/probe-ingress.sh
#   URL=http://192.168.122.54/login INTERVAL=0.3 bash scripts/probe-ingress.sh
set -u

URL="${URL:-http://192.168.122.228/login}"
HOST_HEADER="${HOST_HEADER:-accessdesk.local}"
INTERVAL="${INTERVAL:-0.5}"

OUT_DIR="${OUT_DIR:-$HOME/accessdesk/docs/demos}"
mkdir -p "$OUT_DIR"
STAMP=$(date -u +"%Y%m%dT%H%M%SZ")
CSV="$OUT_DIR/probe-drain-$STAMP.csv"

TOTAL=0
FAILED=0
declare -A CODES=()

summary() {
  trap - INT TERM
  local end
  end=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  echo
  echo "=== probe summary ==="
  echo "url: $URL  Host: $HOST_HEADER"
  echo "start_utc: $START_UTC"
  echo "end_utc:   $end"
  echo "total=$TOTAL failed=$FAILED"
  for c in "${!CODES[@]}"; do
    echo "  HTTP $c: ${CODES[$c]}"
  done
  echo "csv: $CSV"
  exit 0
}

START_UTC=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
echo "timestamp_utc,http_code,time_total_s,url,host_header" > "$CSV"
trap summary INT TERM

echo "probe started: $URL (Host: $HOST_HEADER), interval ${INTERVAL}s, file $CSV"
echo "press Ctrl+C to stop and print the summary"

while true; do
  RESULT=$(curl -s -o /dev/null --max-time 3 \
    -H "Host: $HOST_HEADER" \
    -w '%{http_code} %{time_total}' "$URL" 2>/dev/null)
  CODE="${RESULT%% *}"
  TIME="${RESULT##* }"
  [ -z "$CODE" ] && CODE="000"
  TOTAL=$((TOTAL + 1))
  CODES["$CODE"]=$(( ${CODES["$CODE"]:-0} + 1 ))
  if [ "$CODE" != "200" ]; then
    FAILED=$((FAILED + 1))
    echo "$(date -u +%H:%M:%S) ERROR code=$CODE time=${TIME}s"
  fi
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ),$CODE,$TIME,$URL,$HOST_HEADER" >> "$CSV"
  sleep "$INTERVAL"
done
