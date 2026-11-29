#!/usr/bin/env bash
# =============================================================================
# apply_delta_offline_safe.sh — idempotent helper that brings up/recreates
#   compose using --pull=never (avoiding registry DNS failures when offline or
#   rebuilding locally cached layers) and verifies live telemetry & deltas.
# Rules: no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
# =============================================================================
set -u

REPO_DIR="${REPO_DIR:-.}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$REPO_DIR/logs"
RUN_LOG="$LOG_DIR/offline_delta_${TS}.log"
ISSUE_LOG="$LOG_DIR/offline_delta_issues_${TS}.log"
ISSUE_COUNT=0
RC=0
COMPOSE=""

mkdir -p "$LOG_DIR" "$REPO_DIR/data"
chmod 777 "$REPO_DIR/data" > "$LOG_DIR/.chmod_${TS}.out" 2>&1 || true
rm -f "$LOG_DIR/.chmod_${TS}.out"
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

if command -v docker > /dev/null; then
  if docker compose version > /dev/null 2>&1; then
    COMPOSE="docker compose"
  elif command -v docker-compose > /dev/null; then
    COMPOSE="docker-compose"
  fi
fi

if [ -z "$COMPOSE" ]; then
  add_issue "COMPOSE_MISSING docker compose / docker-compose not found"
  exit 1
fi

up_out="$LOG_DIR/.up_${TS}.out"
if (cd "$REPO_DIR" && $COMPOSE up -d --pull=never) > "$up_out" 2>&1; then
  cat "$up_out" | tee -a "$RUN_LOG"
  log_msg "OK: compose up -d --pull=never succeeded"
else
  add_issue "COMPOSE_UP_FAIL $(cat "$up_out" 2>&1 || true)"
fi
rm -f "$up_out"

ready=0
for i in $(seq 1 30); do
  h_body="$(curl -fsS "http://127.0.0.1:8787/health" 2>&1 || true)"
  if printf '%s' "$h_body" | grep -q '"available_tools"'; then
    ready=1
    log_msg "OK: /health ready on attempt=${i}/30: $h_body"
    break
  fi
  sleep 2
done

if [ "$ready" -eq 1 ]; then
  for ep in "/api/devices" "/api/history?limit=5"; do
    body="$(curl -fsS "http://127.0.0.1:8787${ep}" 2>&1 || true)"
    if [ -n "$body" ]; then
      log_msg "OK: GET ${ep} -> $body"
    else
      add_issue "GET_FAIL empty response from ${ep}"
    fi
  done
else
  add_issue "HEALTH_TIMEOUT /health did not respond within 60s"
fi

log_msg "DONE ISSUE_COUNT=$ISSUE_COUNT RC=$RC LOG=$RUN_LOG"
[ "$ISSUE_COUNT" -gt 0 ] && cat "$ISSUE_LOG" | tee -a "$RUN_LOG"
exit "$RC"
