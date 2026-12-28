#!/usr/bin/env bash
# Quits GhostPen while clients keep asking its model service, on a private X
# display: it must exit with 0 each time. Like e2e.sh, it needs Oriel's
# scripts/headless.sh (ORIEL_REPO or ../oriel) and python3.
#   tests/quit.sh [rounds] [ghostpen]     (default 10, zig-out/bin/ghostpen)
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -z "${ORIEL_HEADLESS_INNER:-}" ]; then exec "${ORIEL_REPO:-$here/../oriel}/scripts/headless.sh" "$0" "$@"; fi
rounds=${1:-10} app=${2:-$here/zig-out/bin/ghostpen} address=127.0.0.1:18771

pid="" clients=""
tmp=$(mktemp -d); trap 'kill $pid $clients 2>/dev/null; rm -rf "$tmp"' EXIT
export GSK_RENDERER=cairo XDG_RUNTIME_DIR=$tmp/run GHOSTPEN_STT_BIND=$address
export XDG_DATA_HOME=$tmp/data XDG_CONFIG_HOME=$tmp/config XDG_CACHE_HOME=$tmp/cache
mkdir -m 700 "$XDG_RUNTIME_DIR"
cat > "$tmp/clients.py" <<'P'
import socket, sys, threading, time
host, port = sys.argv[1].split(":")
def ask():
    while True:
        try:
            with socket.create_connection((host, int(port)), 1) as s:
                while True:
                    s.sendall(b"GET /v1/models HTTP/1.1\r\nHost: %s\r\n\r\n" % sys.argv[1].encode())
                    if not s.recv(65536): break
        except OSError: time.sleep(0.01)
for _ in range(12): threading.Thread(target=ask, daemon=True).start()
time.sleep(60)
P
failed=0
for round in $(seq "$rounds"); do
  "$app" > "$tmp/app.log" 2>&1 & pid=$!
  for _ in $(seq 100); do curl -sf -m 1 -o /dev/null "http://$address/health" && break; sleep 0.1; done
  curl -sf -m 5 -o /dev/null "http://$address/v1/models" || { echo "FAIL: the model service doesn't answer"; exit 1; }
  python3 "$tmp/clients.py" $address & clients=$!
  sleep 0.7; kill -TERM $pid; wait $pid; code=$?
  kill $clients; wait $clients 2>/dev/null
  if [ $code != 0 ]; then
    failed=$((failed + 1)); echo "round $round: exit code $code"
    grep -aE -A3 "exception|panic|Segmentation" "$tmp/app.log"
  fi
done
[ $failed = 0 ] && echo "ok: $rounds quits" || { echo "FAIL: $failed of $rounds quits"; exit 1; }
