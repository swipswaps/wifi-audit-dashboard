#!/usr/bin/env bash
# ==============================================================================
# wifi_triage_v8.sh — One-Shot Idempotent SQLite-Backed Linux Wi-Fi, USB,
#                     resolv.conf, firewalld & SELinux Recovery Tool
#
# Verified References:
#   - NetworkManager CLI: https://networkmanager.dev/docs/api/latest/nmcli.html
#   - firewalld Docs: https://firewalld.org/documentation/
#   - RHEL 9 SELinux Guide: https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/using_selinux/index
#   - Linux Kernel USB Power Mgmt: https://docs.kernel.org/driver-api/usb/power-management.html
#   - SQLite: The Definitive Guide (ISBN 978-0596521189)
# ==============================================================================

STATE_DIR="${WIFI_TRIAGE_STATE_DIR:-${PWD}/.wifi_triage_v8}"
DB_PATH="${WIFI_TRIAGE_DB_PATH:-${STATE_DIR}/triage_state.sqlite3}"
TELEMETRY_LOG="${WIFI_TRIAGE_LOG_PATH:-${STATE_DIR}/diagnostic_telemetry.log}"
MODE="walkthrough"
AUTO_APPLY=0
SHOW_HELP=0
ROLLBACK_RUN_ID=""
PRIMARY_IF=""
SECONDARY_IF=""
TARGET_ZONE="home"
SCRIPT_RC=0

print_usage() {
    cat <<'USAGE'
Usage: wifi_triage_v8.sh [--apply-safe] [--status] [--rollback <run_id|latest>]
       [--primary-if <iface>] [--secondary-if <iface>] [--zone <zone>]
       [--db-path <path>] [--log-path <path>] [--help]
USAGE
}

emit_log() {
    lvl="$1"; shift
    ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    line="[$ts] [$lvl] $*"
    printf '%s\n' "$line"
    if [ -n "$TELEMETRY_LOG" ] && [ -d "$(dirname "$TELEMETRY_LOG")" ]; then
        printf '%s\n' "$line" >> "$TELEMETRY_LOG"
    fi
}

emit_tel() {
    title="$1"; body="$2"
    ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    printf '\n--- [%s] TELEMETRY: %s ---\n%s\n' "$ts" "$title" "$body"
    if [ -n "$TELEMETRY_LOG" ] && [ -d "$(dirname "$TELEMETRY_LOG")" ]; then
        printf '\n--- [%s] TELEMETRY: %s ---\n%s\n' "$ts" "$title" "$body" >> "$TELEMETRY_LOG"
    fi
}

fail_rc2() {
    emit_log "ERROR" "$*"
    SCRIPT_RC=2
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) SHOW_HELP=1; shift ;;
            --apply-safe) AUTO_APPLY=1; shift ;;
            --status) MODE="status"; shift ;;
            --rollback)
                MODE="rollback"
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail_rc2 "--rollback requires <run_id|latest>"; return 2; fi
                ROLLBACK_RUN_ID="$2"; shift 2 ;;
            --primary-if)
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail_rc2 "--primary-if requires <iface>"; return 2; fi
                PRIMARY_IF="$2"; shift 2 ;;
            --secondary-if)
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail_rc2 "--secondary-if requires <iface>"; return 2; fi
                SECONDARY_IF="$2"; shift 2 ;;
            --zone)
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail_rc2 "--zone requires <zone>"; return 2; fi
                TARGET_ZONE="$2"; shift 2 ;;
            --db-path)
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail_rc2 "--db-path requires <path>"; return 2; fi
                DB_PATH="$2"; STATE_DIR="$(dirname "$DB_PATH")"; shift 2 ;;
            --log-path)
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then fail_rc2 "--log-path requires <path>"; return 2; fi
                TELEMETRY_LOG="$2"; shift 2 ;;
            *) fail_rc2 "Unknown option: $1"; return 2 ;;
        esac
    done
    return 0
}

preflight() {
    for cmd in python3 ip awk date uname; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            fail_rc2 "Missing required command: $cmd"
            return 2
        fi
    done
    mkdir -p "$STATE_DIR"
    if [ "$?" -ne 0 ]; then
        fail_rc2 "Cannot create state directory '$STATE_DIR'"
        return 2
    fi
    if [ -n "$TELEMETRY_LOG" ]; then
        mkdir -p "$(dirname "$TELEMETRY_LOG")"
        if [ "$?" -ne 0 ]; then
            fail_rc2 "Cannot create log directory for '$TELEMETRY_LOG'"
            return 2
        fi
    fi
    return 0
}

sql_op() {
    python3 - "$DB_PATH" "$@" <<'PYEOF'
import json, sqlite3, sys
db_path, op = sys.argv[1], sys.argv[2]
conn = sqlite3.connect(db_path)
conn.execute("PRAGMA journal_mode=WAL;")
conn.execute("PRAGMA foreign_keys=ON;")
cur = conn.cursor()
cur.executescript("""
CREATE TABLE IF NOT EXISTS runs (
    run_id INTEGER PRIMARY KEY AUTOINCREMENT,
    started_at TEXT NOT NULL, hostname TEXT NOT NULL,
    kernel_release TEXT NOT NULL, notes TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS snapshots (
    snap_id INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id INTEGER NOT NULL REFERENCES runs(run_id),
    captured_at TEXT NOT NULL, category TEXT NOT NULL,
    item_key TEXT NOT NULL, payload_json TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS actions (
    action_id INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id INTEGER NOT NULL REFERENCES runs(run_id),
    step_name TEXT NOT NULL, command_str TEXT NOT NULL,
    exit_code INTEGER NOT NULL, rollback_cmd TEXT NOT NULL,
    rolled_back INTEGER NOT NULL DEFAULT 0, executed_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS verifications (
    verify_id INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id INTEGER NOT NULL REFERENCES runs(run_id),
    gate_name TEXT NOT NULL, passed INTEGER NOT NULL,
    details TEXT NOT NULL, checked_at TEXT NOT NULL
);
""")
if op == "create_run":
    cur.execute("INSERT INTO runs (started_at, hostname, kernel_release, notes) VALUES (?, ?, ?, ?)",
                (sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]))
    conn.commit()
    print(cur.lastrowid)
elif op == "save_snapshot":
    raw = sys.argv[7]
    try:
        json.loads(raw); payload = raw
    except Exception:
        payload = json.dumps({"raw": raw})
    cur.execute("INSERT INTO snapshots (run_id, captured_at, category, item_key, payload_json) VALUES (?, ?, ?, ?, ?)",
                (int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6], payload))
    conn.commit()
elif op == "record_action":
    cur.execute("""INSERT INTO actions
        (run_id, step_name, command_str, exit_code, rollback_cmd, rolled_back, executed_at)
        VALUES (?, ?, ?, ?, ?, 0, ?)""",
        (int(sys.argv[3]), sys.argv[4], sys.argv[5], int(sys.argv[6]), sys.argv[7], sys.argv[8]))
    conn.commit()
elif op == "record_verification":
    cur.execute("INSERT INTO verifications (run_id, gate_name, passed, details, checked_at) VALUES (?, ?, ?, ?, ?)",
                (int(sys.argv[3]), sys.argv[4], int(sys.argv[5]), sys.argv[6], sys.argv[7]))
    conn.commit()
elif op == "status":
    print("=== RECENT RUNS ===")
    for r in cur.execute("SELECT run_id, started_at, hostname, kernel_release, notes FROM runs ORDER BY run_id DESC LIMIT 5"):
        print(f"run_id={r[0]} started={r[1]} host={r[2]} kernel={r[3]} notes={r[4]}")
    print("\n=== RECENT ACTIONS ===")
    for r in cur.execute("SELECT action_id, run_id, step_name, exit_code, rolled_back, command_str, rollback_cmd FROM actions ORDER BY action_id DESC LIMIT 15"):
        print(f"action_id={r[0]} run={r[1]} step={r[2]} rc={r[3]} rb={r[4]} cmd={r[5]} | rollback={r[6]}")
    print("\n=== RECENT VERIFICATION GATES ===")
    for r in cur.execute("SELECT verify_id, run_id, gate_name, passed, details FROM verifications ORDER BY verify_id DESC LIMIT 15"):
        print(f"verify_id={r[0]} run={r[1]} gate={r[2]} status={'PASS' if r[3] == 1 else 'FAIL'} details={r[4]}")
elif op == "list_rollback_actions":
    target = sys.argv[3]
    if target == "latest":
        row = cur.execute("SELECT run_id FROM runs ORDER BY run_id DESC LIMIT 1").fetchone()
        if not row:
            print("NO_RUN_FOUND"); conn.close(); raise SystemExit(0)
        run_id = row[0]
    else:
        run_id = int(target)
    rows = cur.execute("SELECT action_id, step_name, rollback_cmd FROM actions WHERE run_id = ? AND rolled_back = 0 ORDER BY action_id DESC",
                       (run_id,)).fetchall()
    print(f"RUN_ID:{run_id}")
    for aid, sname, rcmd in rows:
        print(f"{aid}\t{sname}\t{rcmd}")
elif op == "mark_rolled_back":
    cur.execute("UPDATE actions SET rolled_back = 1 WHERE action_id = ?", (int(sys.argv[3]),))
    conn.commit()
conn.close()
PYEOF
}

confirm_step() {
    msg="$1"
    if [ "$AUTO_APPLY" -eq 1 ]; then
        emit_log "AUTO" "$msg -> applying (--apply-safe)"
        return 0
    fi
    if [ ! -r /dev/tty ]; then
        emit_log "WARN" "No /dev/tty and --apply-safe not set; skipping: $msg"
        return 2
    fi
    printf '%s [y/N]: ' "$msg" > /dev/tty
    IFS= read -r ans < /dev/tty
    if [ "$?" -ne 0 ]; then return 2; fi
    case "$ans" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

record_gate() {
    rid="$1"; gname="$2"; ok="$3"; det="$4"
    ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    sql_op record_verification "$rid" "$gname" "$ok" "$det" "$ts"
    if [ "$ok" -eq 1 ]; then emit_log "GATE PASS" "$gname — $det"
    else emit_log "GATE FAIL" "$gname — $det"
    fi
}

run_action() {
    rid="$1"; sname="$2"; cmd_s="$3"; rb_s="$4"
    ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    emit_log "EXEC" "[$sname] $cmd_s"
    bash -c "$cmd_s"
    rc="$?"
    sql_op record_action "$rid" "$sname" "$cmd_s" "$rc" "$rb_s" "$ts"
    return "$rc"
}

do_rollback() {
    rb_out="$(sql_op list_rollback_actions "$ROLLBACK_RUN_ID")"
    case "$rb_out" in
        "NO_RUN_FOUND"|"") fail_rc2 "No matching run for --rollback '$ROLLBACK_RUN_ID'"; return 2 ;;
    esac
    rb_id="$(printf '%s\n' "$rb_out" | awk -F: '/^RUN_ID:/ {print $2; exit}')"
    emit_log "ROLLBACK" "Reverting actions for run_id=${rb_id}"
    while IFS=$'\t' read -r aid sname rcmd; do
        case "$aid" in RUN_ID:*|"") continue ;; esac
        if [ -z "$rcmd" ] || [ "$rcmd" = "NONE" ]; then
            sql_op mark_rolled_back "$aid"; continue
        fi
        emit_log "ROLLBACK" "action_id=$aid ($sname): $rcmd"
        bash -c "$rcmd"
        if [ "$?" -eq 0 ]; then sql_op mark_rolled_back "$aid"
        else emit_log "WARN" "Rollback action_id=$aid failed"; SCRIPT_RC=2
        fi
    done <<EOF
$rb_out
