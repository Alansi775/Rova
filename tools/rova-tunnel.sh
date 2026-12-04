#!/bin/bash
#
# Keep a Cloudflare quick tunnel pointing at the ROVA backend, and replace it
# when it stops working.
#
# Watching the process is not enough, and that is the whole reason this script
# exists. On 2026-12-04 `cloudflared` had been running for a day and `ps` said
# so, while its hostname had stopped resolving hours earlier: the phone showed
# no buses, the backend was perfectly healthy, and nothing on the Mac looked
# wrong. A quick tunnel's name is leased, not owned, and the lease expiring
# does not kill the process holding it.
#
# So the health check is the only thing that counts: ask the public URL for
# something and see whether the answer comes back. Two failures in a row — one
# can be a phone switching cells — and the tunnel is replaced.

set -u
PORT="${ROVA_PORT:-3111}"
LOG="${ROVA_TUNNEL_LOG:-/tmp/rova-tunnel.log}"
URL_FILE="${ROVA_TUNNEL_URL_FILE:-$HOME/.rova-tunnel-url}"
CHECK_EVERY=60
FAILURES_BEFORE_REPLACING=2

say() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

current_url() { grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$LOG" | tail -1; }

start_tunnel() {
  pkill -f "cloudflared tunnel --url http://localhost:$PORT" 2>/dev/null
  sleep 2
  : > "$LOG"
  nohup cloudflared tunnel --url "http://localhost:$PORT" >> "$LOG" 2>&1 &
  for _ in $(seq 1 30); do
    sleep 2
    local u; u=$(current_url)
    if [ -n "$u" ]; then
      echo "$u" > "$URL_FILE"
      say "tunnel up: $u"
      return 0
    fi
  done
  say "tunnel did not publish a URL within 60s"
  return 1
}

# A 404 is a healthy answer: it means the tunnel carried the request to the
# backend and the backend replied. Only "no answer at all" is a dead tunnel,
# so this needs no credentials and nothing secret is ever written here.
tunnel_answers() {
  local u; u=$(current_url)
  [ -z "$u" ] && return 1
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$u/v1/ping" 2>/dev/null)
  [ "$code" != "000" ] && [ -n "$code" ]
}

backend_up() {
  curl -s -o /dev/null --max-time 5 "http://localhost:$PORT/v1/ping" 2>/dev/null
  [ $? -ne 7 ]
}

say "supervisor starting for port $PORT"
start_tunnel || true
fails=0
while true; do
  sleep "$CHECK_EVERY"
  # Nothing to tunnel to: wait rather than cycling a tunnel at a dead port.
  if ! backend_up; then
    say "backend on :$PORT is not answering — waiting"
    continue
  fi
  if tunnel_answers; then
    fails=0
  else
    fails=$((fails + 1))
    say "tunnel check failed ($fails/$FAILURES_BEFORE_REPLACING)"
    if [ "$fails" -ge "$FAILURES_BEFORE_REPLACING" ]; then
      say "replacing the tunnel"
      start_tunnel || true
      fails=0
    fi
  fi
done
