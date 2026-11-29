#!/usr/bin/env bash
set -u
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
THRESHOLD="${THRESHOLD:-10}"
INTERVAL="${INTERVAL:-60}"
cd "$ROOT" || return 2

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

gw() { ip route show default | awk '$1=="default" && $2=="via" {print $3; exit}'; }

wifi() {
  for n in /sys/class/net/wl*; do
    [ -e "$n" ] || continue
    printf '%s\n' "${n##*/}"
  done | head -n1
}

loss_pct() {
  local g="$1"
  [ -n "$g" ] || { printf '100\n'; return 0; }
  ping -c 20 -i 0.2 -W 1 "$g" | awk '/packet loss/ {gsub(/%/,"",$6); print int($6)}'
}

degraded_kernel() {
  dmesg -T 2>&1 | tail -n 200 | grep -iE 'deauth|disassoc|4WAY_HANDSHAKE|rtl8xxxu.*reset|-71' | tail -n 1
}

start_stack() {
  log "starting compose stack"
  if docker compose version > /dev/null 2>&1; then
    docker compose up -d --build
  elif command -v docker-compose > /dev/null; then
    docker-compose up -d --build
  else
    log "docker compose not available"
    return 1
  fi
  for _i in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:8787/health" > /dev/null 2>&1; then
      log "API healthy"
      if command -v xdg-open > /dev/null; then
        xdg-open "http://127.0.0.1:8787/#audit" > /dev/null 2>&1 &
      fi
      return 0
    fi
    sleep 2
  done
  log "API did not become healthy"
  return 1
}

log "detection loop: threshold=${THRESHOLD}% interval=${INTERVAL}s"
while :; do
  g="$(gw)"
  w="$(wifi)"
  l="$(loss_pct "$g")"
  k="$(degraded_kernel)"
  log "iface=$w gw=$g loss=${l}%"
  if [ -n "$l" ] && [ "$l" -gt "$THRESHOLD" ] || [ -n "$k" ]; then
    log "degradation detected (loss=${l}%, kernel='${k:-none}')"
    start_stack
  fi
  sleep "$INTERVAL"
done
