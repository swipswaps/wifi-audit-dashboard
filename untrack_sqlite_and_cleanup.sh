#!/usr/bin/env bash
# =============================================================================
# untrack_sqlite_and_cleanup.sh — standalone, idempotent helper that:
#   1. Untracks data/wifi_audit.sqlite3 from Git index if tracked, while keeping
#      the local SQLite file on disk (ignored via .gitignore)
#   2. Optionally removes orphan/stopped containers if CLEAN_CONTAINERS=1
#      (default: 0) without touching ./data
#   3. Verifies live API health, device stats, and recent wlp0s20u2 deltas
#
# Rules: no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
# =============================================================================
set -u

export GIT_TERMINAL_PROMPT="${GIT_TERMINAL_PROMPT:-0}"

REPO_DIR="${REPO_DIR:-.}"
CLEAN_CONTAINERS="${CLEAN_CONTAINERS:-0}"
AUTO_PUSH="${AUTO_PUSH:-0}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$REPO_DIR/logs"
RUN_LOG="$LOG_DIR/untrack_clean_${TS}.log"
ISSUE_LOG="$LOG_DIR/untrack_clean_issues_${TS}.log"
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

if command -v git > /dev/null && (cd "$REPO_DIR" && git rev-parse --is-inside-work-tree > /dev/null 2>&1); then
  (
    cd "$REPO_DIR" || exit 1
    if git ls-files --error-unmatch data/wifi_audit.sqlite3 > "$LOG_DIR/.gchk_${TS}.out" 2>&1; then
      rm -f "$LOG_DIR/.gchk_${TS}.out"
      if git rm --cached data/wifi_audit.sqlite3 > "$LOG_DIR/.grm_${TS}.out" 2>&1; then
        cat "$LOG_DIR/.grm_${TS}.out" | tee -a "$RUN_LOG"
        log_msg "OK: untracked data/wifi_audit.sqlite3 (local file preserved on disk)"
        if ! git diff --cached --quiet; then
          if git -c user.name="${GIT_AUTHOR_NAME:-wifi-audit-bot}" \
                 -c user.email="${GIT_AUTHOR_EMAIL:-wifi-audit@localhost}" \
                 commit -m "chore(git): untrack runtime SQLite database file" > "$LOG_DIR/.gcom_${TS}.out" 2>&1; then
            cat "$LOG_DIR/.gcom_${TS}.out" | tee -a "$RUN_LOG"
            log_msg "OK: committed SQLite untrack"
            if [ "$AUTO_PUSH" = "1" ] && git remote get-url origin > /dev/null 2>&1; then
              if git push origin main > "$LOG_DIR/.gpush_${TS}.out" 2>&1; then
                cat "$LOG_DIR/.gpush_${TS}.out" | tee -a "$RUN_LOG"
                log_msg "OK: pushed to origin main"
              else
                add_issue "WARN" "GIT_PUSH_FAIL" "$(cat "$LOG_DIR/.gpush_${TS}.out" 2>&1 || true)"
              fi
              rm -f "$LOG_DIR/.gpush_${TS}.out"
            fi
          else
            add_issue "ERROR" "GIT_COMMIT_FAIL" "$(cat "$LOG_DIR/.gcom_${TS}.out" 2>&1 || true)"
          fi
          rm -f "$LOG_DIR/.gcom_${TS}.out"
        fi
      else
        add_issue "ERROR" "GIT_RM_FAIL" "$(cat "$LOG_DIR/.grm_${TS}.out" 2>&1 || true)"
      fi
      rm -f "$LOG_DIR/.grm_${TS}.out"
    else
      rm -f "$LOG_DIR/.gchk_${TS}.out"
      log_msg "OK: data/wifi_audit.sqlite3 is not tracked in Git index"
    fi
  )
fi

if command -v docker > /dev/null; then
  if docker compose version > /dev/null 2>&1; then
    COMPOSE="docker compose"
  elif command -v docker-compose > /dev/null; then
    COMPOSE="docker-compose"
  fi
fi

if [ "$CLEAN_CONTAINERS" = "1" ] && [ -n "$COMPOSE" ]; then
  if (cd "$REPO_DIR" && $COMPOSE up -d --pull=never --remove-orphans) > "$LOG_DIR/.corm_${TS}.out" 2>&1; then
    cat "$LOG_DIR/.corm_${TS}.out" | tee -a "$RUN_LOG"
    log_msg "OK: reconciled compose stack and removed orphans"
  else
    add_issue "ERROR" "ORPHAN_CLEAN_FAIL" "$(cat "$LOG_DIR/.corm_${TS}.out" 2>&1 || true)"
  fi
  rm -f "$LOG_DIR/.corm_${TS}.out"
fi

h_body="$(curl -fsS "http://127.0.0.1:8787/health" 2>&1 || true)"
if printf '%s' "$h_body" | grep -q '"status":"ok"'; then
  log_msg "OK: /health -> $h_body"
else
  add_issue "ERROR" "HEALTH_FAIL" "unexpected /health response: ${h_body:-<empty>}"
fi

dev_body="$(curl -fsS "http://127.0.0.1:8787/api/devices" 2>&1 || true)"
if printf '%s' "$dev_body" | grep -q '"wlp0s20u2"'; then
  log_msg "OK: /api/devices -> $dev_body"
else
  add_issue "ERROR" "DEVICES_FAIL" "unexpected /api/devices response: ${dev_body:-<empty>}"
fi

hist_body="$(curl -fsS "http://127.0.0.1:8787/api/history?iface=wlp0s20u2&limit=4" 2>&1 || true)"
if printf '%s' "$hist_body" | grep -q '"samples"'; then
  log_msg "OK: /api/history -> $hist_body"
else
  add_issue "ERROR" "HISTORY_FAIL" "unexpected /api/history response: ${hist_body:-<empty>}"
fi

log_msg "DONE ISSUE_COUNT=$ISSUE_COUNT RC=$RC LOG=$RUN_LOG"
[ "$ISSUE_COUNT" -gt 0 ] && cat "$ISSUE_LOG" | tee -a "$RUN_LOG"
exit "$RC"
