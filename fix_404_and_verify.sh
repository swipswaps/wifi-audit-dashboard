#!/usr/bin/env bash
# =============================================================================
# fix_404_and_verify.sh — idempotent diagnostic & force-recreate check for
#   upgraded wireless telemetry, SQLite endpoints, and UI dropdown on :8787.
# Rules: no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
# =============================================================================
set -u

REPO_DIR="${REPO_DIR:-.}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$REPO_DIR/logs"
RUN_LOG="$LOG_DIR/fix_404_${TS}.log"
ISSUE_LOG="$LOG_DIR/fix_404_issues_${TS}.log"
ISSUE_COUNT=0
RC=0
COMPOSE=""

mkdir -p "$LOG_DIR"
: > "$RUN_LOG"
: > "$ISSUE_LOG"

log_msg() {
  printf '[%s] %s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "$*" | tee -a "$RUN_LOG"
}

record_issue() {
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
  record_issue "COMPOSE_MISSING docker compose / docker-compose not found"
  exit 1
fi

log_msg "Checking listeners on :8787"
if command -v ss > /dev/null; then
  ss -tulpn 2>&1 | grep ':8787' | tee -a "$RUN_LOG" || true
fi

log_msg "Rebuilding and force-recreating compose stack in $REPO_DIR"
if ! (cd "$REPO_DIR" && $COMPOSE up -d --build --force-recreate) > "$LOG_DIR/.recreate_${TS}.out" 2>&1; then
  record_issue "COMPOSE_RECREATE_FAIL $(cat "$LOG_DIR/.recreate_${TS}.out" 2>&1 || true)"
else
  cat "$LOG_DIR/.recreate_${TS}.out" | tee -a "$RUN_LOG"
  log_msg "OK: compose force-recreated"
fi
rm -f "$LOG_DIR/.recreate_${TS}.out"

ready=0
for i in $(seq 1 30); do
  h_out="$(curl -fsS "http://127.0.0.1:8787/health" 2>&1 || true)"
  if printf '%s' "$h_out" | grep -q '"available_tools"'; then
    ready=1
    log_msg "OK: upgraded /health detected on attempt=${i}/30: $h_out"
    break
  fi
  log_msg "WAIT attempt=${i}/30 health=${h_out:-<empty>}"
  sleep 2
done

if [ "$ready" -ne 1 ]; then
  record_issue "HEALTH_NOT_UPGRADED /health did not return upgraded payload within 60s"
fi

for ep in "/api/devices" "/api/history?limit=5"; do
  resp="$(curl -fsS "http://127.0.0.1:8787${ep}" 2>&1 || true)"
  if [ -n "$resp" ] && ! printf '%s' "$resp" | grep -q '404 Not Found'; then
    log_msg "OK: GET ${ep} -> $resp"
  else
    record_issue "ENDPOINT_FAIL GET ${ep} failed or returned 404: ${resp:-<empty>}"
  fi
done

if grep -q 'iface-select' "$REPO_DIR/docs/index.html" 2>&1; then
  log_msg "OK: docs/index.html contains #iface-select dropdown"
else
  record_issue "UI_DROPDOWN_MISSING #iface-select not found in $REPO_DIR/docs/index.html"
fi

log_msg "DONE ISSUE_COUNT=$ISSUE_COUNT RC=$RC"
exit "$RC"
