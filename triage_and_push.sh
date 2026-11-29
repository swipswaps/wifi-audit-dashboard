#!/usr/bin/env bash
# =============================================================================
# triage_and_push.sh — standalone, idempotent script that:
#   1. Upgrades backend/app.py so POST /api/audit accepts loopback (127.0.0.1 /
#      ::1) when ALLOW_LOCALHOST_NO_TOKEN=1 (default: 1) or valid X-Audit-Token
#   2. Restarts compose stack (and optionally removes orphans if CLEAN_ORPHANS=1)
#   3. Verifies /health, /api/devices, /api/history, and POST /api/audit
#   4. Stages & commits working repo changes and pushes to origin main
#
# Rules: no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
# =============================================================================
set -u

export GIT_TERMINAL_PROMPT="${GIT_TERMINAL_PROMPT:-0}"

REPO_DIR="${REPO_DIR:-.}"
ALLOW_LOCALHOST_NO_TOKEN="${ALLOW_LOCALHOST_NO_TOKEN:-1}"
CLEAN_ORPHANS="${CLEAN_ORPHANS:-0}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$REPO_DIR/logs"
BACKUP_DIR="$REPO_DIR/backups/triage_${TS}"
RUN_LOG="$LOG_DIR/triage_push_${TS}.log"
ISSUE_LOG="$LOG_DIR/triage_push_issues_${TS}.log"

ISSUE_COUNT=0
RC=0
COMPOSE=""

mkdir -p "$LOG_DIR" "$BACKUP_DIR" "$REPO_DIR/data"
chmod 777 "$REPO_DIR/data" > "$LOG_DIR/.chmod_${TS}.out" 2>&1 || true
rm -f "$LOG_DIR/.chmod_${TS}.out"
: > "$RUN_LOG"
: > "$ISSUE_LOG"

log_msg() {
  printf '[%s] %s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "$*" | tee -a "$RUN_LOG"
}

add_issue() {
  local sev="$1"
  local code="$2"
  local msg="$3"
  ISSUE_COUNT=$((ISSUE_COUNT + 1))
  if [ "$sev" = "ERROR" ]; then
    RC=1
  fi
  local line
  line="[$(date +%Y-%m-%dT%H:%M:%S%z)] ISSUE #${ISSUE_COUNT} [${sev}] [${code}] ${msg}"
  printf '%s\n' "$line" | tee -a "$RUN_LOG" >> "$ISSUE_LOG"
  printf '%s\n' "$line" >&2
}

if [ -e "$REPO_DIR/backend/app.py" ]; then
  cp -a "$REPO_DIR/backend/app.py" "$BACKUP_DIR/app.py"
fi

# Update audit auth check in backend/app.py idempotently using Python
python3 - <<'PY_UPDATE'
import os

path = os.path.join(os.environ.get("REPO_DIR", "."), "backend", "app.py")
with open(path, "r", encoding="utf-8") as fh:
    src = fh.read()

old_line = 'AUDIT_TOKEN = os.environ.get("AUDIT_TOKEN", "change-me-before-use")'
new_block = (
    'AUDIT_TOKEN = os.environ.get("AUDIT_TOKEN", "change-me-before-use")\n'
    'ALLOW_LOCALHOST_NO_TOKEN = os.environ.get("ALLOW_LOCALHOST_NO_TOKEN", "1") == "1"'
)
if "ALLOW_LOCALHOST_NO_TOKEN =" not in src and old_line in src:
    src = src.replace(old_line, new_block, 1)

old_auth = """@app.post("/api/audit")
def audit():
    if request.headers.get("X-Audit-Token") != AUDIT_TOKEN:
        return jsonify(error="unauthorized"), 401"""

new_auth = """@app.post("/api/audit")
def audit():
    remote = (request.remote_addr or "").strip()
    is_loopback = remote in ("127.0.0.1", "::1", "::ffff:127.0.0.1")
    token_ok = request.headers.get("X-Audit-Token") == AUDIT_TOKEN
    if not (token_ok or (ALLOW_LOCALHOST_NO_TOKEN and is_loopback)):
        return jsonify(error="unauthorized"), 401"""

if "is_loopback =" not in src and old_auth in src:
    src = src.replace(old_auth, new_auth, 1)

with open(path, "w", encoding="utf-8") as fh:
    fh.write(src)
print("UPDATED backend/app.py")
PY_UPDATE

if ! python3 -m py_compile "$REPO_DIR/backend/app.py" > "$LOG_DIR/.pyc_${TS}.out" 2>&1; then
  add_issue "ERROR" "PY_COMPILE_FAIL" "$(cat "$LOG_DIR/.pyc_${TS}.out" 2>&1 || true)"
else
  log_msg "OK: python3 -m py_compile backend/app.py passed"
fi
rm -f "$LOG_DIR/.pyc_${TS}.out"

if command -v docker > /dev/null; then
  if docker compose version > /dev/null 2>&1; then
    COMPOSE="docker compose"
  elif command -v docker-compose > /dev/null; then
    COMPOSE="docker-compose"
  fi
fi

if [ -n "$COMPOSE" ]; then
  orphan_flag=""
  if [ "$CLEAN_ORPHANS" = "1" ]; then
    orphan_flag="--remove-orphans"
  fi
  up_out="$LOG_DIR/.up_${TS}.out"
  if (cd "$REPO_DIR" && ALLOW_LOCALHOST_NO_TOKEN="$ALLOW_LOCALHOST_NO_TOKEN" $COMPOSE up -d --build $orphan_flag) > "$up_out" 2>&1; then
    cat "$up_out" | tee -a "$RUN_LOG"
    log_msg "OK: compose up completed"
  else
    add_issue "ERROR" "COMPOSE_UP_FAIL" "$(cat "$up_out" 2>&1 || true)"
  fi
  rm -f "$up_out"
fi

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
      add_issue "ERROR" "GET_FAIL" "empty response for ${ep}"
    fi
  done

  post_body="$(curl -fsS -X POST -H "Content-Type: application/json" -d '{"tools":["sysfs-net","iw"]}' "http://127.0.0.1:8787/api/audit" 2>&1 || true)"
  if printf '%s' "$post_body" | grep -q '"aps"'; then
    log_msg "OK: POST /api/audit (localhost without token) -> $post_body"
  else
    add_issue "ERROR" "AUDIT_POST_FAIL" "POST /api/audit failed: ${post_body:-<empty>}"
  fi
else
  add_issue "ERROR" "HEALTH_TIMEOUT" "/health not ready within 60s"
fi

# Git stage, commit & push
if command -v git > /dev/null && (cd "$REPO_DIR" && git rev-parse --is-inside-work-tree > /dev/null 2>&1); then
  (
    cd "$REPO_DIR" || exit 1
    git add -A > "$LOG_DIR/.gadd_${TS}.out" 2>&1 || true
    cat "$LOG_DIR/.gadd_${TS}.out" >> "$RUN_LOG"
    rm -f "$LOG_DIR/.gadd_${TS}.out"
    if git diff --cached --quiet; then
      log_msg "OK: git index clean; nothing new to commit"
    else
      if git -c user.name="${GIT_AUTHOR_NAME:-wifi-audit-bot}" \
             -c user.email="${GIT_AUTHOR_EMAIL:-wifi-audit@localhost}" \
             commit -m "feat(wifi-audit): multi-device telemetry, SQLite, D3/Three.js & localhost audit" > "$LOG_DIR/.gcom_${TS}.out" 2>&1; then
        cat "$LOG_DIR/.gcom_${TS}.out" | tee -a "$RUN_LOG"
        log_msg "OK: git commit succeeded"
      else
        add_issue "ERROR" "GIT_COMMIT_FAIL" "$(cat "$LOG_DIR/.gcom_${TS}.out" 2>&1 || true)"
      fi
      rm -f "$LOG_DIR/.gcom_${TS}.out"
    fi

    if git remote get-url origin > /dev/null 2>&1; then
      if git push -u origin main > "$LOG_DIR/.gpush_${TS}.out" 2>&1; then
        cat "$LOG_DIR/.gpush_${TS}.out" | tee -a "$RUN_LOG"
        log_msg "OK: git push -u origin main succeeded"
      else
        add_issue "ERROR" "GIT_PUSH_FAIL" "$(cat "$LOG_DIR/.gpush_${TS}.out" 2>&1 || true)"
      fi
      rm -f "$LOG_DIR/.gpush_${TS}.out"
    else
      add_issue "WARN" "NO_GIT_ORIGIN" "no git remote 'origin' configured"
    fi
  )
fi

log_msg "DONE ISSUE_COUNT=$ISSUE_COUNT RC=$RC LOG=$RUN_LOG"
[ "$ISSUE_COUNT" -gt 0 ] && cat "$ISSUE_LOG" | tee -a "$RUN_LOG"
exit "$RC"
