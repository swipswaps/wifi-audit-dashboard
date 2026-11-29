#!/usr/bin/env bash
# =============================================================================
# verify_burst_delta.sh — standalone, idempotent check that captures a
#   baseline sample on 127.0.0.1:8787, runs a bounded ping burst to generate
#   RX/TX packet & byte movement, and prints the resulting SQLite delta.
# Rules: no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
# =============================================================================
set -u

REPO_DIR="${REPO_DIR:-.}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$REPO_DIR/logs"
RUN_LOG="$LOG_DIR/burst_delta_${TS}.log"
ISSUE_LOG="$LOG_DIR/burst_delta_issues_${TS}.log"
ISSUE_COUNT=0
RC=0

mkdir -p "$LOG_DIR"
: > "$RUN_LOG"
: > "$ISSUE_LOG"

log_msg() {
  printf '[%s] %s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "$*" | tee -a "$RUN_LOG"
}

add_issue() {
  ISSUE_COUNT=$((ISSUE_COUNT + 1))
  RC=1
  local line
  line="[$(date +%Y-%m-%dT%H:%M:%S%z)] ISSUE #${ISSUE_COUNT} $*"
  printf '%s\n' "$line" | tee -a "$RUN_LOG" >> "$ISSUE_LOG"
  printf '%s\n' "$line" >&2
}

s1="$(curl -fsS "http://127.0.0.1:8787/api/devices" 2>&1 || true)"
if [ -z "$s1" ]; then
  add_issue "PRE_DEVICES_FAIL could not reach http://127.0.0.1:8787/api/devices"
fi
log_msg "PRE /api/devices: $s1"

ping_out="$LOG_DIR/.ping_${TS}.out"
if ping -c 8 -W 2 8.8.8.8 > "$ping_out" 2>&1; then
  log_msg "OK: bounded ping burst completed"
else
  log_msg "WARN: ping returned non-zero (check link): $(cat "$ping_out" 2>&1 || true)"
fi
rm -f "$ping_out"

sleep 2

s2="$(curl -fsS "http://127.0.0.1:8787/api/devices" 2>&1 || true)"
log_msg "POST /api/devices: $s2"

hist="$(curl -fsS "http://127.0.0.1:8787/api/history?iface=wlp0s20u2&limit=6" 2>&1 || true)"
if [ -n "$hist" ]; then
  log_msg "OK: GET /api/history?iface=wlp0s20u2&limit=6 -> $hist"
else
  add_issue "HISTORY_FAIL empty response from /api/history"
fi

log_msg "DONE ISSUE_COUNT=$ISSUE_COUNT RC=$RC LOG=$RUN_LOG"
[ "$ISSUE_COUNT" -gt 0 ] && cat "$ISSUE_LOG" | tee -a "$RUN_LOG"
exit "$RC"
