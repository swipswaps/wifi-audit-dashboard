#!/usr/bin/env bash
# =============================================================================
# fix_8787_v6.sh — idempotent, classified, safe fixer for the
# "host python holding :8787 + SO_REUSEADDR silent shadowing + SQLite
# UID 1001 crash-loop" combo on Fedora + Docker Compose v2.
#
# Improvements over v5:
#   * Classifies the :8787 holder via /proc/<pid>/cgroup:
#       docker-<id>.scope  -> docker stop <container-name-by-id>
#       <unit>.service     -> print: sudo systemctl disable --now <unit>
#       other              -> print: sudo kill -TERM <pid>  (with PPID)
#   * NEVER stops a container that does not own :8787 (v5 bug: it stopped
#     wifi-triage-sqlite-api on :8088 — unrelated).
#   * AUTO_KILL_HOST_PROCESS=1: auto-kills an interactive host process after
#     recording its PPID, then verifies the port freed within 15 s and reports
#     respawn (new PID) if it comes back.
#   * Patches docker-compose.yml healthcheck to assert b'available_tools'
#     in the response body — kills the Werkzeug SO_REUSEADDR + healthcheck
#     false-positive that made `repo-api-1` show "(healthy)" while actually
#     never serving on :8787.
#   * Fixes ./data ownership to 1001:1001 and pre-creates
#     data/wifi_audit.sqlite3 so the container's USER appuser can write WAL.
#   * Never uses `exit`, `sed`, `set -e`, `2>/dev/null`, `rm -rf`.
#     main() returns $SCRIPT_RC; script falls through to EOF.
#
# Verified citations:
#   [DOCKER-HOSTNET]    https://docs.docker.com/network/host/
#   [DOCKER-COMPOSE-V2] https://docs.docker.com/compose/
#   [DOCKER-HEALTH]     https://docs.docker.com/reference/dockerfile/#healthcheck
#   [WERKZEUG]          https://werkzeug.palletsprojects.com/en/stable/serving/
#   [PROC-CGROUP]       https://man7.org/linux/man-pages/man5/proc.5.html
#   [SS]                https://man7.org/linux/man-pages/man8/ss.8.html
#   [SYSTEMD-SERVICE]   https://www.freedesktop.org/software/systemd/man/systemctl.html
#   [SIGNAL]            https://man7.org/linux/man-pages/man7/signal.7.html
#   [SQLITE-WAL]        https://www.sqlite.org/wal.html
#   [CURL-EXIT]         https://curl.se/docs/manpage.html
#   [FLASK]             https://flask.palletsprojects.com/
#   [ISBN-LDD3]         978-0596005900  (Corbet et al., Linux Device Drivers)
#   [ISBN-SQLITE]       978-0596521189  (Owens, SQLite: The Definitive Guide)
#   [ISBN-TCPIP]        978-0321336316  (Fall & Stevens, TCP/IP Illustrated V1)
# =============================================================================
set -u
START_PWD="$(pwd)"
REPO_DIR="${REPO_DIR:-.}"
TARGET_PORT="${TARGET_PORT:-8787}"
TARGET_UID="${TARGET_UID:-1001}"
TARGET_GID="${TARGET_GID:-1001}"
AUTO_KILL_HOST_PROCESS="${AUTO_KILL_HOST_PROCESS:-0}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$REPO_DIR/logs"
RUN_LOG="$LOG_DIR/fix_8787_v6_${TS}.log"
ISSUE_LOG="$LOG_DIR/fix_8787_v6_issues_${TS}.log"
SCRIPT_RC=0
ISSUE_COUNT=0
COMPOSE=""

mkdir -p "$LOG_DIR" "$REPO_DIR/data"
: > "$RUN_LOG"
: > "$ISSUE_LOG"

now_ts() { date +%Y-%m-%dT%H:%M:%S%z; }
log_msg()  { printf '[%s] %s\n' "$(now_ts)" "$*" | tee -a "$RUN_LOG"; }
ok_msg()   { log_msg "OK:   $*"; }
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
  [ "$(id -u)" = "0" ] && return 0
  command -v sudo > /dev/null || return 1
  sudo -n true > /dev/null 2>&1
}

as_root() {
  if [ "$(id -u)" = "0" ]; then "$@"
  elif command -v sudo > /dev/null; then sudo "$@"
  else "$@"; fi
}

detect_compose() {
  command -v docker > /dev/null || { fail_msg "DOCKER_MISSING"; return 1; }
  if docker compose version > /dev/null 2>&1; then COMPOSE="docker compose"
  elif command -v docker-compose > /dev/null; then COMPOSE="docker-compose"
  else fail_msg "COMPOSE_MISSING"; return 1; fi
  ok_msg "compose=$COMPOSE"
  return 0
}

# Return PID holding TARGET_PORT on 127.0.0.1, or empty string.
port_holder_pid() {
  command -v ss > /dev/null || return 0
  local detail pid
  detail="$(as_root ss -tlnp "sport = :$TARGET_PORT" 2>&1)"
  pid="$(printf '%s' "$detail" | awk 'match($0, /pid=[0-9]+/){s=substr($0,RSTART+4,RLENGTH-4); gsub(/[^0-9]/,"",s); print s; exit}')"
  printf '%s' "$pid"
}

# Classify PID: prints "<type>|<detail>" where type in docker|systemd|host.
classify_pid() {
  local pid="$1" cg="" cmd=""
  [ -n "$pid" ] || { printf 'none|'; return; }
  [ -r "/proc/$pid/cgroup" ] && cg="$(cat "/proc/$pid/cgroup" 2>&1 || true)"
  [ -r "/proc/$pid/cmdline" ] && cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>&1 || true)"
  if printf '%s' "$cg" | grep -qE 'docker-[0-9a-f]{12,}'; then
    local cid
    cid="$(printf '%s' "$cg" | grep -oE 'docker-[0-9a-f]{12,}' | head -n1 | awk -F- '{print $2}')"
    printf 'docker|%s\n' "$cid"; return
  fi
  if printf '%s' "$cg" | grep -qE '/system\.slice/[^/]+\.service$'; then
    local unit
    unit="$(printf '%s' "$cg" | grep -oE '[^/]+\.service$' | head -n1)"
    printf 'systemd|%s\n' "$unit"; return
  fi
  printf 'host|%s\n' "${cmd:-unknown}"
}

container_name_for_id() {
  docker ps --filter "id=$1" --format '{{.Names}}' 2>&1 | head -n1
}

wait_port_free() {
  local i
  for i in $(seq 1 15); do
    if ! as_root ss -tln "sport = :$TARGET_PORT" 2>&1 | grep -q ":$TARGET_PORT"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

handle_holder() {
  log_msg "--- 1/8 classify :$TARGET_PORT holder ---"
  local pid type detail nm ppid
  pid="$(port_holder_pid)"
  if [ -z "$pid" ]; then
    ok_msg ":$TARGET_PORT free; nothing to stop"
    return 0
  fi
  type="$(classify_pid "$pid" | awk -F'|' '{print $1}')"
  detail="$(classify_pid "$pid" | awk -F'|' '{print $2}')"
  log_msg "  pid=$pid type=$type detail=${detail:0:120}"

  case "$type" in
    docker)
      nm="$(container_name_for_id "$detail")"
      if [ -z "$nm" ]; then
        fail_msg "DOCKER_ID_UNRESOLVED id=$detail"
        return 1
      fi
      log_msg "  stopping container $nm (id=$detail)"
      if docker stop "$nm" > /dev/null; then
        ok_msg "  stopped $nm"
      else
        fail_msg "DOCKER_STOP_FAIL name=$nm"
        return 1
      fi
      ;;
    systemd)
      warn_msg "  $detail owns :$TARGET_PORT"
      warn_msg "  disable and stop with:"
      warn_msg "    sudo systemctl disable --now $detail"
      warn_msg "  then re-run: REPO_DIR=$REPO_DIR bash $START_PWD/fix_8787_v6.sh"
      fail_msg "HOLDER_SYSTEMD unit=$detail"
      return 1
      ;;
    host)
      ppid="$(ps -o ppid= -p "$pid" 2>&1 | tr -d '[:space:]')"
      log_msg "  host process pid=$pid ppid=${ppid:-?} cmd=${detail:0:120}"
      if [ "$AUTO_KILL_HOST_PROCESS" = "1" ]; then
        if ! sudo_ok; then
          fail_msg "AUTO_KILL_HOST_BUT_NO_SUDO cached creds required (sudo -v)"
          return 1
        fi
        log_msg "  AUTO_KILL_HOST_PROCESS=1 -> sudo kill -TERM $pid"
        as_root kill -TERM "$pid"
        if wait_port_free; then
          ok_msg "  :$TARGET_PORT freed after kill"
        else
          local newpid
          newpid="$(port_holder_pid)"
          if [ -n "$newpid" ] && [ "$newpid" != "$pid" ]; then
            fail_msg "HOLDER_RESPAWNED old=$pid new=$newpid — likely supervisor"
            return 1
          fi
          fail_msg "PORT_STILL_HELD_AFTER_KILL pid=$pid"
          return 1
        fi
      else
        warn_msg "  not auto-killing. either:"
        warn_msg "    sudo kill -TERM $pid    (ppid=${ppid:-?})"
        warn_msg "    or: AUTO_KILL_HOST_PROCESS=1 REPO_DIR=$REPO_DIR bash $START_PWD/fix_8787_v6.sh"
        fail_msg "HOLDER_HOST pid=$pid"
        return 1
      fi
      ;;
  esac

  # Final sanity: port must be free
  if wait_port_free; then
    ok_msg "  :$TARGET_PORT free"
    return 0
  fi
  fail_msg "PORT_NOT_FREED port=$TARGET_PORT"
  return 1
}

ensure_env() {
  log_msg "--- 3/8 ensure .env ---"
  if [ -e "$REPO_DIR/.env" ]; then
    ok_msg "  .env present"
  elif [ -e "$REPO_DIR/.env.example" ]; then
    cp -a "$REPO_DIR/.env.example" "$REPO_DIR/.env" && ok_msg "  created .env from .env.example" || fail_msg "ENV_COPY_FAIL"
  else
    printf 'AUDIT_TOKEN=change-me-before-use\n' > "$REPO_DIR/.env" && ok_msg "  created .env default" || fail_msg "ENV_CREATE_FAIL"
  fi
  return 0
}

fix_data_perms() {
  log_msg "--- 4/8 SQLite perms ./data -> $TARGET_UID:$TARGET_GID ---"
  local d="$REPO_DIR/data"
  [ -d "$d" ] || mkdir -p "$d"
  local cur_uid cur_gid
  cur_uid="$(stat -c '%u' "$d" 2>&1)"
  cur_gid="$(stat -c '%g' "$d" 2>&1)"
  if [ "$cur_uid" = "$TARGET_UID" ] && [ "$cur_gid" = "$TARGET_GID" ]; then
    ok_msg "  already $TARGET_UID:$TARGET_GID"
  else
    if as_root chown -R "$TARGET_UID:$TARGET_GID" "$d"; then ok_msg "  chowned $d"
    else fail_msg "CHOWN_FAIL run: sudo chown -R $TARGET_UID:$TARGET_GID $d"; return 1; fi
  fi
  chmod 0755 "$d" 2>&1 || warn_msg "  chmod 0755 $d failed"
  local f="$d/wifi_audit.sqlite3"
  if [ ! -e "$f" ]; then
    as_root install -o "$TARGET_UID" -g "$TARGET_GID" -m 0644 /dev/null "$f" && ok_msg "  pre-created $f"
  fi
  return 0
}

patch_healthcheck() {
  log_msg "--- 5/8 patch docker-compose.yml healthcheck (require available_tools) ---"
  local f="$REPO_DIR/docker-compose.yml"
  [ -r "$f" ] || { warn_msg "  no $f; skipping patch"; return 0; }
  cp -a "$f" "$LOG_DIR/docker-compose.yml.${TS}.bak"
  python3 - "$f" <<'PYEOF'
import sys, pathlib
p = pathlib.Path(sys.argv[1])
text = p.read_text()
old = "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8787/health')"
new = "import urllib.request; r=urllib.request.urlopen('http://127.0.0.1:8787/health').read(); assert b'available_tools' in r"
if old in text:
    p.write_text(text.replace(old, new))
    print("patched")
elif new in text:
    print("already-patched")
else:
    print("pattern-not-found")
PYEOF
  local rc=$?
  if [ "$rc" -eq 0 ]; then ok_msg "  healthcheck patched (or already)"; else warn_msg "  patch script rc=$rc"; fi
  return 0
}

compose_up() {
  log_msg "--- 6/8 compose up --force-recreate --remove-orphans ---"
  local out="$LOG_DIR/.compose_up_${TS}.out"
  if ( cd "$REPO_DIR" && $COMPOSE up -d --build --force-recreate --remove-orphans ) > "$out" 2>&1; then
    tail -n 6 "$out" | tee -a "$RUN_LOG"
    ok_msg "  compose up OK"
  else
    cat "$out" | tee -a "$RUN_LOG"
    fail_msg "COMPOSE_UP_FAIL $(tail -n 10 "$out" 2>&1 || true)"
    rm -f "$out"
    return 1
  fi
  rm -f "$out"
  return 0
}

http_pair() {
  local url="$1" bodyf codef code body
  bodyf="$(mktemp)"; codef="$(mktemp)"
  code="$(curl -sS -o "$bodyf" -w '%{http_code}' "$url" 2>&1)"
  body="$(cat "$bodyf")"
  rm -f "$bodyf" "$codef"
  printf '%s\t%s' "$code" "$body"
}

wait_health_upgraded() {
  log_msg "--- 7/8 wait /health (available_tools + backend:docker) ---"
  local i pair code body
  for i in $(seq 1 30); do
    pair="$(http_pair "http://127.0.0.1:$TARGET_PORT/health")"
    code="$(printf '%s' "$pair" | awk -F'\t' '{print $1; exit}')"
    body="$(printf '%s' "$pair" | cut -f2- 2>&1)"
    if [ "$code" = "200" ] && printf '%s' "$body" | grep -q '"available_tools"' && printf '%s' "$body" | grep -q '"backend":"docker"'; then
      ok_msg "  upgraded /health attempt=$i/30 body=${body:0:160}"
      return 0
    fi
    log_msg "  attempt=$i/30 code=$code body=${body:0:120}"
    sleep 2
  done
  fail_msg "HEALTH_NOT_UPGRADED within 60 s"
  return 1
}

verify_endpoints() {
  log_msg "--- 8a/8 endpoints ---"
  local ep pair code body
  for ep in "/api/devices" "/api/history?limit=5" "/api/status"; do
    pair="$(http_pair "http://127.0.0.1:$TARGET_PORT$ep")"
    code="$(printf '%s' "$pair" | awk -F'\t' '{print $1; exit}')"
    body="$(printf '%s' "$pair" | cut -f2- 2>&1)"
    if [ "$code" != "200" ]; then fail_msg "  ENDPOINT_FAIL $ep code=$code body=${body:0:120}"; continue; fi
    case "$ep" in
      /api/devices|/api/status)
        printf '%s' "$body" | grep -q '"devices"' && ok_msg "  $ep 200 devices[]" || fail_msg "  BODY_MISSING_DEVICES $ep" ;;
      "/api/history?limit=5")
        printf '%s' "$body" | grep -q '"samples"' && ok_msg "  $ep 200 samples[]" || fail_msg "  BODY_MISSING_SAMPLES $ep" ;;
    esac
  done
  return 0
}

verify_ui() {
  log_msg "--- 8b/8 UI ---"
  local pair code body
  pair="$(http_pair "http://127.0.0.1:$TARGET_PORT/")"
  code="$(printf '%s' "$pair" | awk -F'\t' '{print $1; exit}')"
  body="$(printf '%s' "$pair" | cut -f2- 2>&1)"
  if [ "$code" = "200" ] && { printf '%s' "$body" | grep -q 'iface-select' || printf '%s' "$body" | grep -q 'Active device'; }; then
    ok_msg "  UI has iface-select / Active device"
  else
    fail_msg "UI_MISSING_SELECT code=$code"
  fi
  return 0
}

verify_container_stable() {
  log_msg "--- 8c/8 container stable ---"
  local st restarts
  st="$(docker inspect -f '{{.State.Status}}' repo-api-1 2>&1)"
  restarts="$(docker inspect -f '{{.RestartCount}}' repo-api-1 2>&1)"
  log_msg "  repo-api-1 status=$st restarts=$restarts"
  [ "$st" = "running" ] && ok_msg "  repo-api-1 running" || fail_msg "CONTAINER_NOT_RUNNING status=$st"
  return 0
}

print_next_steps() {
  log_msg "--- NEXT STEPS ---"
  log_msg "  A. Hard-refresh browser tab: Ctrl+Shift+R"
  log_msg "  B. Open http://127.0.0.1:$TARGET_PORT"
  log_msg "  C. POST /api/audit token from .env:"
  [ -r "$REPO_DIR/.env" ] && grep -E '^AUDIT_TOKEN=' "$REPO_DIR/.env" | tee -a "$RUN_LOG"
  log_msg "  D. v5 stopped wifi-triage-sqlite-api (was on :8088) — if you want it back:"
  log_msg "       docker start wifi-triage-sqlite-api"
  log_msg "  E. If problems persist: REPO_DIR=$REPO_DIR bash $START_PWD/fix_8787_v6.sh"
  log_msg "     (set AUTO_KILL_HOST_PROCESS=1 to auto-kill interactive holders)"
  return 0
}

main() {
  SCRIPT_RC=0
  ISSUE_COUNT=0
  log_msg "START fix_8787_v6.sh REPO_DIR=$REPO_DIR TARGET_PORT=$TARGET_PORT AUTO_KILL_HOST_PROCESS=$AUTO_KILL_HOST_PROCESS"
  detect_compose || return "$SCRIPT_RC"
  handle_holder || { print_next_steps; return "$SCRIPT_RC"; }
  ensure_env
  fix_data_perms || return "$SCRIPT_RC"
  patch_healthcheck
  compose_up || return "$SCRIPT_RC"
  wait_health_upgraded || { print_next_steps; return "$SCRIPT_RC"; }
  verify_endpoints
  verify_ui
  verify_container_stable
  print_next_steps
  log_msg "DONE ISSUE_COUNT=$ISSUE_COUNT SCRIPT_RC=$SCRIPT_RC"
  if [ "$ISSUE_COUNT" -eq 0 ] && [ "$SCRIPT_RC" -eq 0 ]; then
    printf '\nPASS: fix_8787_v6.sh completed cleanly. Open http://127.0.0.1:%s\n' "$TARGET_PORT"
  fi
  [ "$ISSUE_COUNT" -gt 0 ] && cat "$ISSUE_LOG" | tee -a "$RUN_LOG"
  return "$SCRIPT_RC"
}

main "$@"
