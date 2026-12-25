#!/usr/bin/env bash
# Load scenarios for Pocket Server. Deploy the fixtures first:
#   head -c 5242880 /dev/urandom > examples/static-site/large.bin
#   pocket deploy examples/static-site --name bench
#   pocket deploy examples/go-wasm      (needs Go)
set -euo pipefail
HOST=${HOST:?set HOST to the iPhone IP}
PORT=${PORT:-8080}
MGMT=${MGMT:-9000}
DURATION=${DURATION:-30s}
CONCURRENCY=${CONCURRENCY:-10}
OUT=results/$(date +%Y%m%d-%H%M%S).txt
mkdir -p results
command -v hey >/dev/null || { echo "install hey: brew install hey"; exit 1; }

metrics() { curl -s -H "Authorization: Bearer ${POCKET_TOKEN:-}" "http://$HOST:$MGMT/metrics" || true; }

{
  echo "# Pocket Server benchmark $(date)"; echo
  echo "## static-small";  hey -z "$DURATION" -c "$CONCURRENCY" "http://$HOST:$PORT/bench/"
  echo "## static-large";  hey -z "$DURATION" -c 4 "http://$HOST:$PORT/bench/large.bin"
  echo "## js-function";   hey -z "$DURATION" -c "$CONCURRENCY" "http://$HOST:$PORT/todo/api/todos"
  echo "## wasm-function"; hey -z "$DURATION" -c 2 "http://$HOST:$PORT/go-api/hello"
  echo "## slow-clients"
  for i in $(seq 1 50); do (exec 3<>/dev/tcp/$HOST/$PORT; printf 'GET / HTTP/1.1\r\nHost: x\r\n' >&3; sleep 20) & done
  sleep 2; curl -s -o /dev/null -w "while saturated: %{http_code}\n" "http://$HOST:$PORT/bench/"; wait
  echo "## malformed"
  for payload in 'GARBAGE\r\n\r\n' 'GET / HTTP/9.9\r\n\r\n' 'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 99999999999\r\n\r\n'; do
    printf "$payload" | nc -w 2 "$HOST" "$PORT" | head -1 || true
  done
  curl -s -o /dev/null -w "after malformed: %{http_code}\n" "http://$HOST:$PORT/bench/"
  echo "## metrics"; metrics; echo
} | tee "$OUT"

if [ "${ENDURANCE:-0}" = 1 ]; then
  echo "Endurance: 8h at low load, sampling metrics every 5 minutes"
  END=$(( $(date +%s) + 8*3600 ))
  while [ "$(date +%s)" -lt "$END" ]; do
    hey -z 5m -q 5 -c 5 "http://$HOST:$PORT/bench/" > /dev/null
    echo "$(date -u +%FT%TZ) $(metrics)" >> "results/endurance.ndjson"
  done
fi
