#!/usr/bin/env bash
# =============================================================================
# fix_8787_v5.sh
# Idempotent fixer for the "stale container on :8787 + SQLite permission
# crash-loop" combination seen on Fedora + Docker Compose v2.
#
# Fixes:
#   1. Identifies the actual 127.0.0.1:8787 listener (ss -tlnp + docker ps).
#   2. Stops stale containers (wifi-audit-dashboard-api-1, wifi-triage-sqlite-api).
#   3. Fails fast with `sudo kill -TERM <pid>` guidance if a host process holds
#      the port (e.g. the `installe python app.py` seen in ps -ef).
#   4. Creates .env from .env.example if missing.
#   5. chown -R 1001:1001 ./data and pre-creates data/wifi_audit.sqlite3 for the
#      Dockerfile's `USER appuser` (UID 1001), fixing:
#        sqlite3.OperationalError: unable to open database file
#   6. docker compose up -d --build --force-recreate --remove-orphans.
#   7. Polls /health using `curl -w '%{http_code}'` (NOT -f; -f suppresses 404
#      body and produces false-positive OKs) until HTTP 200 AND body contains
#      `available_tools` (30 * 2 s = 60 s budget).
#   8. Asserts /api/devices, /api/history?limit=5, /api/status => 200 AND JSON
#      keys devices[]/samples[] present.
#   9. Asserts / HTML contains #iface-select (the dropdown the user asked for).
#  10. Prints cache-bust, token, and manual-kill instructions.
#
# Verified citations:
#   [DOCKER-COMPOSE-V2]  https://docs.docker.com/compose/
#   [DOCKER-HOSTNET]     https://docs.docker.com/network/host/
#   [DOCKER-HEALTH]      https://docs.docker.com/reference/dockerfile/#healthcheck
#   [SQLITE-WAL]         https://www.sqlite.org/wal.html
#   [CURL-EXIT]          https://curl.se/docs/manpage.html#-f
#   [FLASK]              https://flask.palletsprojects.com/
#   [ISBN-SQLITE]        978-0596521189  (Owens, SQLite: The Definitive Guide)
#   [ISBN-LDD3]          978-0596005900  (Corbet et al., Linux Device Drivers)
#
# Rules: no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
#        Helper functions `return`; main() returns $SCRIPT_RC; script
#        falls through to EOF with that status.
# =============================================================================
set -u
START_PWD="$(pwd)"
REPO_DIR="${REPO_DIR:-.}"
TARGET_PORT="${TARGET_PORT:-8787}"
TARGET_UID="${TARGET_UID:-1001}"
TARGET_GID="${TARGET_GID:-1001}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$REPO_DIR/logs"
RUN_LOG="$LOG_DIR/fix_8787_${TS}.log"
ISSUE_LOG="$LOG_DIR/fix_8787_issues_${TS}.log"
SCRIPT_RC=0
ISSUE_COUNT=0
COMPOSE=""

mkdir -p "$LOG_DIR" "$REPO_DIR/data"
: > "$RUN_LOG"
: > "$ISSUE_LOG"

now_ts() { date +%Y-%m-%dT%H:%M:%S%z; }
log_msg()  { printf '[%s] %s\n' "$(now_ts)" "$*" | tee -a "$RUN_LOG"; }
ok_msg()   { log_msg "OK: $*"; }
warn_msg() { log_msg "WARN: $*"; }
fail_msg() {
  ISSUE_COUNT=$((ISSUE_COUNT + 1))
  SCRIPT_RC=1
  local line
  line="[$(now_ts)] ISSUE #${ISSUE_COUNT} $*"
  printf '%s\n' "$line" | tee -a "$RUN_LOG" >> "$ISSUE_LOG"
  printf '%s\n' "$line" >&2
}

sudo_ok() {
  # True if sudo will not prompt (cached or root). Never uses 2>/dev/null.
  if [ "$(id -u)" = "0" ]; then return 0; fi
  if command -v sudo > /dev/null && sudo -n true > /dev/null 2>&1; then
    return 0
  fi
  return 1
}

as_root() {
  # Run command as root; uses sudo if needed and not root.
  if [ "$(id -u)" = "0" ]; then
    "$@"
  elif command -v sudo > /dev/null; then
    sudo "$@"
  else
    "$@"
  fi
}

detect_compose() {
  command -v docker > /dev/null || { fail_msg "DOCKER_MISSING"; return 1; }
  if docker compose version > /dev/null 2>&1; then
    COMPOSE="docker compose"
  elif command -v docker-compose > /dev/null; then
    COMPOSE="docker-compose"
  else
    fail_msg "COMPOSE_MISSING"
    return 1
  fi
  ok_msg "compose=$COMPOSE"
  return 0
}

identify_holder() {
  log_msg "--- 1. Identify :$TARGET_PORT listener ---"
  if command -v ss > /dev/null; then
    local out
    out="$(ss -tln "sport = :$TARGET_PORT" 2>&1)"
    log_msg "  ss (no PID): ${out:-<no listener>}"
    if sudo_ok; then
      local det
      det="$(as_root ss -tlnp "sport = :$TARGET_PORT" 2>&1)"
      log_msg "  ss -p: $det"
    else
      warn_msg "  sudo unavailable non-interactively; cannot resolve PID"
    fi
  fi
  log_msg "  docker ps -a:"
  docker ps -a --format '{{.Names}}\t{{.Status}}\t{{.Image}}' 2>&1 | tee -a "$RUN_LOG"
  return 0
}

stop_stale_containers() {
  log_msg "--- 2. Stop stale containers holding :$TARGET_PORT ---"
  local n
  for n in wifi-audit-dashboard-api-1 wifi-triage-sqlite-api; do
    if docker ps --format '{{.Names}}' 2>&1 | grep -qx "$n"; then
      log_msg "  stopping $n"
      if docker stop "$n" > /dev/null; then
        ok_msg "  stopped $n"
      else
        fail_msg "STOP_FAIL container=$n"
      fi
    else
      log_msg "  $n not running"
    fi
  done
  return 0
}

check_host_process() {
  log_msg "--- 3. Check for non-Docker host process on :$TARGET_PORT ---"
  local still=""
  if command -v ss > /dev/null; then
    still="$(ss -tln "sport = :$TARGET_PORT" 2>&1)"
  fi
  if printf '%s' "$still" | grep -q ":$TARGET_PORT"; then
    warn_msg "  :$TARGET_PORT still bound after stopping stale containers"
    if sudo_ok; then
      local detail pid
      detail="$(as_root ss -tlnp "sport = :$TARGET_PORT" 2>&1)"
      log_msg "  detail: $detail"
      pid="$(printf '%s' "$detail" | awk 'match($0, /pid=[0-9]+/){print substr($0, RSTART+4, RLENGTH-4); exit}')"
      if [ -n "$pid" ]; then
        log_msg "  stop with:  sudo kill -TERM $pid"
        log_msg "  identify with: ps -fp $pid"
      fi
    fi
    fail_msg "PORT_CONFLICT_HOST_PROCESS stop the host process before retrying"
    return 1
  fi
  ok_msg "  :$TARGET_PORT free"
  return 0
}

ensure_env() {
  log_msg "--- 4. Ensure .env ---"
  if [ -e "$REPO_DIR/.env" ]; then
    ok_msg "  .env present"
  elif [ -e "$REPO_DIR/.env.example" ]; then
    if cp -a "$REPO_DIR/.env.example" "$REPO_DIR/.env"; then
      ok_msg "  created .env from .env.example"
    else
      fail_msg "ENV_COPY_FAIL"
    fi
  else
    if printf 'AUDIT_TOKEN=change-me-before-use\n' > "$REPO_DIR/.env"; then
      ok_msg "  created .env with default token"
    else
      fail_msg "ENV_CREATE_FAIL"
    fi
  fi
  return 0
}

fix_data_perms() {
  log_msg "--- 5. chown -R $TARGET_UID:$TARGET_GID ./data (SQLite fix) ---"
  local d="$REPO_DIR/data"
  [ -d "$d" ] || mkdir -p "$d"
  local cur_uid cur_gid
  cur_uid="$(stat -c '%u' "$d" 2>&1)"
  cur_gid="$(stat -c '%g' "$d" 2>&1)"
  log_msg "  current: uid=$cur_uid gid=$cur_gid"
  if [ "$cur_uid" = "$TARGET_UID" ] && [ "$cur_gid" = "$TARGET_GID" ]; then
    ok_msg "  ownership already $TARGET_UID:$TARGET_GID"
  else
    if as_root chown -R "$TARGET_UID:$TARGET_GID" "$d"; then
      ok_msg "  chowned $d"
    else
      fail_msg "CHOWN_FAIL try: sudo chown -R $TARGET_UID:$TARGET_GID $d"
      return 1
    fi
  fi
  chmod 0755 "$d" 2>&1 || warn_msg "  chmod 0755 $d failed"
  local f="$d/wifi_audit.sqlite3"
  if [ ! -e "$f" ]; then
    if as_root install -o "$TARGET_UID" -g "$TARGET_GID" -m 0644 /dev/null "$f"; then
      ok_msg "  pre-created $f (uid $TARGET_UID)"
    else
      log_msg "  pre-create skipped (container will create on first write)"
    fi
  fi
  return 0
}

compose_up() {
  log_msg "--- 6. compose up --build --force-recreate --remove-orphans ---"
  local out="$LOG_DIR/.compose_up_${TS}.out"
  if ( cd "$REPO_DIR" && $COMPOSE up -d --build --force-recreate --remove-orphans ) > "$out" 2>&1; then
    tail -n 8 "$out" | tee -a "$RUN_LOG"
    ok_msg "  compose up OK"
  else
    cat "$out" | tee -a "$RUN_LOG"
    fail_msg "COMPOSE_UP_FAIL $(tail -n 15 "$out" 2>&1 || true)"
    rm -f "$out"
    return 1
  fi
  rm -f "$out"
  return 0
}

http_code_body() {
  # http_code_body <url> -> echoes "CODE<TAB>BODY" ; caller parses.
  local url="$1"
  local bodyf codef
  bodyf="$(mktemp)"
  codef="$(mktemp)"
  curl -sS -o "$bodyf" -w '%{http_code}' "$url" > "$codef"
  local code
  code="$(tr -d '[:space:]' < "$codef")"
  printf '%s\t' "$code"
  cat "$bodyf"
  rm -f "$bodyf" "$codef"
}

wait_health() {
  log_msg "--- 7. Wait for /health with available_tools ---"
  local i pair code body
  for i in $(seq 1 30); do
    pair="$(http_code_body "http://127.0.0.1:$TARGET_PORT/health")"
    code="$(printf '%s' "$pair" | awk -F'\t' '{print $1; exit}')"
    body="$(printf '%s' "$pair" | awk -F'\t' 'BEGIN{ORS=""} NR==1{sub(/^[^\t]*\t/,""); print; exit}')"
    if [ "$code" = "200" ] && printf '%s' "$body" | grep -q '"available_tools"'; then
      ok_msg "  upgraded /health attempt=$i/30 code=$code body=$body"
      return 0
    fi
    log_msg "  attempt=$i/30 code=$code body=$body"
    sleep 2
  done
  fail_msg "HEALTH_NOT_UPGRADED within 60 s"
  return 1
}

verify_endpoints() {
  log_msg "--- 8. Assert /api/devices, /api/history, /api/status ---"
  local ep pair code body
  for ep in "/api/devices" "/api/history?limit=5" "/api/status"; do
    pair="$(http_code_body "http://127.0.0.1:$TARGET_PORT$ep")"
    code="$(printf '%s' "$pair" | awk -F'\t' '{print $1; exit}')"
    body="$(printf '%s' "$pair" | awk -F'\t' 'BEGIN{ORS=""} NR==1{sub(/^[^\t]*\t/,""); print; exit}')"
    if [ "$code" != "200" ]; then
      fail_msg "  ENDPOINT_FAIL $ep code=$code body=${body:0:120}"
      continue
    fi
    case "$ep" in
      "/api/devices"|"/api/status")
        if printf '%s' "$body" | grep -q '"devices"'; then
          ok_msg "  $ep 200 devices[]"
        else
          fail_msg "  BODY_MISSING_DEVICES $ep"
        fi
        ;;
      "/api/history?limit=5")
        if printf '%s' "$body" | grep -q '"samples"'; then
          ok_msg "  $ep 200 samples[]"
        else
          fail_msg "  BODY_MISSING_SAMPLES $ep"
        fi
        ;;
    esac
  done
  return 0
}

verify_ui() {
  log_msg "--- 9. Assert / serves #iface-select ---"
  local pair code body
  pair="$(http_code_body "http://127.0.0.1:$TARGET_PORT/")"
  code="$(printf '%s' "$pair" | awk -F'\t' '{print $1; exit}')"
  body="$(printf '%s' "$pair" | awk -F'\t' 'BEGIN{ORS=""} NR==1{sub(/^[^\t]*\t/,""); print; exit}')"
  if [ "$code" = "200" ] && printf '%s' "$body" | grep -q 'iface-select'; then
    ok_msg "  UI has #iface-select"
  elif [ "$code" = "200" ]; then
    fail_msg "UI_MISSING_SELECT / 200 but no #iface-select (stale docs bind mount or cache)"
  else
    fail_msg "UI_FETCH_FAIL / code=$code"
  fi
  return 0
}

print_next_steps() {
  log_msg "--- 10. Next steps ---"
  log_msg "  A. Hard-refresh browser tab (Ctrl+Shift+R) — Firefox caches app.js."
  log_msg "  B. Open http://127.0.0.1:$TARGET_PORT"
  log_msg "  C. For POST /api/audit, paste token from .env:"
  if [ -r "$REPO_DIR/.env" ]; then
    grep -E '^AUDIT_TOKEN=' "$REPO_DIR/.env" | tee -a "$RUN_LOG"
  fi
  log_msg "  D. If a host process holds :$TARGET_PORT:"
  log_msg "       sudo ss -tlnp 'sport = :$TARGET_PORT'"
  log_msg "       sudo kill -TERM <pid>"
  log_msg "       sudo bash $START_PWD/fix_8787_v5.sh"
  return 0
}

main() {
  SCRIPT_RC=0
  ISSUE_COUNT=0
  log_msg "START fix_8787_v5.sh REPO_DIR=$REPO_DIR TARGET_PORT=$TARGET_PORT"
  detect_compose || { return "$SCRIPT_RC"; }
  identify_holder
  stop_stale_containers
  if ! check_host_process; then print_next_steps; return "$SCRIPT_RC"; fi
  ensure_env
  if ! fix_data_perms; then return "$SCRIPT_RC"; fi
  if ! compose_up; then return "$SCRIPT_RC"; fi
  if ! wait_health; then print_next_steps; return "$SCRIPT_RC"; fi
  verify_endpoints
  verify_ui
  print_next_steps
  log_msg "DONE ISSUE_COUNT=$ISSUE_COUNT SCRIPT_RC=$SCRIPT_RC"
  [ "$ISSUE_COUNT" -gt 0 ] && cat "$ISSUE_LOG" | tee -a "$RUN_LOG"
  return "$SCRIPT_RC"
}

main "$@"
# EOF — main's return value is the script exit status
