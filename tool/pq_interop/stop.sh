#!/usr/bin/env bash
# Stops the servers start.sh started, by the PIDs in their pid files.
set -euo pipefail
STATE="${SSGO_PQ_STATE:-/tmp/ssgo-pq-interop}"
for port in 22331 22332 22333 22334 22335 22336; do
  pidfile="$STATE/sshd_$port.pid"
  if [ -f "$pidfile" ]; then
    pid="$(cat "$pidfile")"
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" && echo "stopped port $port (pid $pid)"
    fi
    rm -f "$pidfile"
  fi
done
