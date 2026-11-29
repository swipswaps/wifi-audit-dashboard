#!/usr/bin/env bash
# =============================================================================
# diagnose_8787_and_sync.sh — idempotent root-cause check for :8787 listener,
#   container logs, on-disk upgrade markers, .env presence, and API routes.
# Rules: no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
# =============================================================================
set -u

REPO_DIR="${REPO_DIR:-.}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$REPO_DIR/logs"
RUN_LOG="$LOG_DIR/diag8787_${TS}.log"
ISSUE_LOG="$LOG_DIR/diag8787_issues_${TS}.log"
ISSUE_COUNT=0
RC=0
COMPOSE=""

mkdir -p "$LOG_DIR"
: > "$RUN_LOG"
: > "$ISSUE_LOG"

log_msg() {
  printf '[%s] %s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "$*" | tee -a "$RUN_LOG"
}

add_err() {
  ISSUE_COUNT=$((ISSUE_COUNT + 1))
  RC=1
  local line
  line="[$(date +%Y-%m-%dT%H:%M:%S%z)] ISSUE #${ISSUE_COUNT} $*"
  printf '%s\n' "$line" | tee -a "$RUN_LOG" >> "$ISSUE_LOG"
  printf '%s\n' "$line" >&2
}

if [ ! -e "$REPO_DIR/.env" ] && [ -e "$REPO_DIR/.env.example" ]; then
  cp -a "$REPO_DIR/.env.example" "$REPO_DIR/.env"
  log_msg "OK: created $REPO_DIR/.env from .env.example"
elif [ -e "$REPO_DIR/.env" ]; then
  log_msg "OK: $REPO_DIR/.env already exists"
fi

if command -v docker > /dev/null; then
  if docker compose version > /dev/null 2>&1; then
    COMPOSE="docker compose"
  elif command -v docker-compose > /dev/null; then
    COMPOSE="docker-compose"
  fi
fi

log_msg "--- 1. Host processes & :8787 listeners ---"
ps -ef 2>&1 | grep -E '8787|app\.py|uvicorn|docker' | tee -a "$RUN_LOG" || true
if command -v ss > /dev/null; then
  ss -tlpn 2>&1 | grep ':8787' | tee -a "$RUN_LOG" || true
fi

log_msg "--- 2. Docker containers & repo-api-1 logs ---"
if command -v docker > /dev/null; then
  docker ps -a 2>&1 | tee -a "$RUN_LOG" || true
  docker logs --tail 40 repo-api-1 2>&1 | tee -a "$RUN_LOG" || true
fi

log_msg "--- 3. Verify upgraded markers on disk ---"
if grep -q '/api/devices' "$REPO_DIR/backend/app.py" 2>&1 && grep -q '/api/history' "$REPO_DIR/backend/app.py" 2>&1; then
  log_msg "OK: backend/app.py has /api/devices and /api/history"
else
  add_err "DISK_APP_MISSING_ROUTES backend/app.py lacks /api/devices or /api/history"
fi

if grep -q 'iface-select' "$REPO_DIR/docs/index.html" 2>&1; then
  log_msg "OK: docs/index.html has #iface-select"
else
  add_err "DISK_UI_MISSING_SELECT docs/index.html lacks #iface-select"
fi

log_msg "--- 4. Probe live HTTP endpoints on 127.0.0.1:8787 ---"
h_body="$(curl -sS -w '\nHTTP_CODE:%{http_code}' "http://127.0.0.1:8787/health" 2>&1 || true)"
log_msg "HEALTH probe: $h_body"
if ! printf '%s' "$h_body" | grep -q '"available_tools"'; then
  add_err "STALE_OR_CONFLICT_8787 /health did not return upgraded JSON with available_tools"
fi

for ep in "/api/devices" "/api/history?limit=5"; do
  resp="$(curl -sS -w '\nHTTP_CODE:%{http_code}' "http://127.0.0.1:8787${ep}" 2>&1 || true)"
  code="$(printf '%s' "$resp" | awk -F'HTTP_CODE:' '/HTTP_CODE:/ {print $2}' | tail -n1)"
  if [ "$code" = "200" ]; then
    log_msg "OK: GET ${ep} -> HTTP 200 | $resp"
  else
    add_err "ENDPOINT_HTTP_FAIL GET ${ep} -> code=${code:-none} | $resp"
  fi
done

log_msg "DONE ISSUE_COUNT=$ISSUE_COUNT RC=$RC LOG=$RUN_LOG"
exit "$RC"
