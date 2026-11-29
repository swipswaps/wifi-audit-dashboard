#!/usr/bin/env bash
# =============================================================================
# fix_sqlite_and_8787.sh — idempotent fix for ./data SQLite permissions,
#   conflicting older wifi-audit-dashboard-api-1 container, and :8787 rollout.
# Rules: no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
# =============================================================================
set -u

REPO_DIR="${REPO_DIR:-.}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$REPO_DIR/logs"
RUN_LOG="$LOG_DIR/fix_sqlite_${TS}.log"
ISSUE_LOG="$LOG_DIR/fix_sqlite_issues_${TS}.log"
ISSUE_COUNT=0
RC=0
COMPOSE=""

mkdir -p "$LOG_DIR" "$REPO_DIR/data"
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

if chmod 777 "$REPO_DIR/data" > "$LOG_DIR/.chmod_${TS}.out" 2>&1; then
  log_msg "OK: set permissions 777 on $REPO_DIR/data for container UID 1001"
else
  add_issue "CHMOD_DATA_FAIL $(cat "$LOG_DIR/.chmod_${TS}.out" 2>&1 || true)"
fi
rm -f "$LOG_DIR/.chmod_${TS}.out"

if docker ps --format '{{.Names}}' 2>&1 | grep -q '^wifi-audit-dashboard-api-1$'; then
  if docker stop wifi-audit-dashboard-api-1 > "$LOG_DIR/.stop_old_${TS}.out" 2>&1; then
    log_msg "OK: stopped conflicting container wifi-audit-dashboard-api-1"
  else
    add_issue "STOP_OLD_FAIL $(cat "$LOG_DIR/.stop_old_${TS}.out" 2>&1 || true)"
  fi
  rm -f "$LOG_DIR/.stop_old_${TS}.out"
fi

if (cd "$REPO_DIR" && $COMPOSE up -d --build --force-recreate) > "$LOG_DIR/.up_${TS}.out" 2>&1; then
  cat "$LOG_DIR/.up_${TS}.out" | tee -a "$RUN_LOG"
  log_msg "OK: compose up -d --build --force-recreate completed"
else
  add_issue "COMPOSE_UP_FAIL $(cat "$LOG_DIR/.up_${TS}.out" 2>&1 || true)"
fi
rm -f "$LOG_DIR/.up_${TS}.out"

ready=0
for i in $(seq 1 30); do
  h_resp="$(curl -sS -w '\nHTTP_CODE:%{http_code}' "http://127.0.0.1:8787/health" 2>&1 || true)"
  h_code="$(printf '%s' "$h_resp" | awk -F'HTTP_CODE:' '/HTTP_CODE:/ {print $2}' | tail -n1)"
  if [ "$h_code" = "200" ] && printf '%s' "$h_resp" | grep -q '"available_tools"'; then
    ready=1
    log_msg "OK: upgraded /health ready on attempt=${i}/30 | $h_resp"
    break
  fi
  log_msg "WAIT attempt=${i}/30 code=${h_code:-none} resp=${h_resp:-<empty>}"
  sleep 2
done

if [ "$ready" -ne 1 ]; then
  add_issue "HEALTH_FAIL /health did not return upgraded 200 payload within 60s"
  docker logs --tail 25 repo-api-1 2>&1 | tee -a "$RUN_LOG" || true
fi

for ep in "/api/devices" "/api/history?limit=5"; do
  resp="$(curl -sS -w '\nHTTP_CODE:%{http_code}' "http://127.0.0.1:8787${ep}" 2>&1 || true)"
  code="$(printf '%s' "$resp" | awk -F'HTTP_CODE:' '/HTTP_CODE:/ {print $2}' | tail -n1)"
  if [ "$code" = "200" ]; then
    log_msg "OK: GET ${ep} -> HTTP 200 | $resp"
  else
    add_issue "ENDPOINT_FAIL GET ${ep} -> HTTP ${code:-none} | $resp"
  fi
done

log_msg "DONE ISSUE_COUNT=$ISSUE_COUNT RC=$RC LOG=$RUN_LOG"
exit "$RC"
