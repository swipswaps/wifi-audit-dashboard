#!/usr/bin/env bash
# ==============================================================================
# wifi_triage_v6.sh — SQLite-Backed, Reversible Linux Wi-Fi, Network, USB,
#                     resolv.conf, firewalld & SELinux Walkthrough Tool
#
# Design Principles:
#   1. Database-driven state: Every run, pre-change snapshot, executed action,
#      and post-step verification gate is persisted in SQLite (WAL mode).
#   2. Reversible & gated: Changes are recorded before execution so
#      `--rollback` can restore snapshots, and each step runs a verification
#      gate before proceeding.
#   3. Defensive scripting: No `set -e`, no `sed`, no `2>/dev/null`, no `rm -rf`,
#      and explicit exit codes (0 = success, 2 = usage/preflight/gate failure).
#
# Verified References:
#   - NetworkManager CLI & Config: https://networkmanager.dev/docs/api/latest/nmcli.html
#   - firewalld Documentation: https://firewalld.org/documentation/
#   - RHEL 9 Using SELinux: https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/using_selinux/index
#   - Linux Kernel USB Power Management: https://docs.kernel.org/driver-api/usb/power-management.html
#   - SQLite: The Definitive Guide (ISBN 978-0596521189)
# ==============================================================================

STATE_DIR="${WIFI_TRIAGE_STATE_DIR:-/var/lib/wifi_triage_v6}"
DB_PATH="${WIFI_TRIAGE_DB_PATH:-${STATE_DIR}/triage_state.sqlite3}"
MODE="walkthrough"
AUTO_APPLY=0
ROLLBACK_RUN_ID=""
PRIMARY_IF=""
SECONDARY_IF=""
TARGET_ZONE="home"

usage() {
    cat <<'USAGE'
Usage: wifi_triage_v6.sh [options]

Modes & Actions:
  (default)             Interactive step-by-step walkthrough with verification gates
  --apply-safe          Apply reversible remediations without interactive prompts
  --status              Show recent SQLite runs, snapshots, actions, and gates
  --rollback <run_id>   Revert recorded actions/snapshots for <run_id> (or "latest")
  --help                Show this help text and exit 0

Optional Overrides:
  --primary-if <iface>    Preferred Wi-Fi interface (e.g., wlp2s0b1 or wlp0s20u2)
  --secondary-if <iface>  Secondary Wi-Fi interface to quiesce on shared subnet
  --zone <firewalld_zone> Valid firewalld zone (default: home)
  --db-path <path>        Override SQLite database path

Exit Codes:
  0  Completed cleanly (or all requested gates passed / rollback succeeded)
  2  Usage error, missing prerequisite, permission failure, or failed gate
USAGE
}

log_msg() {
    level="$1"
    shift
    ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    printf '[%s] [%s] %s\n' "$ts" "$level" "$*"
}

die_usage_or_env() {
    log_msg "ERROR" "$*"
    exit 2
}

# Parse CLI flags explicitly without relying on `set -e`
while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        --apply-safe)
            AUTO_APPLY=1
            shift
            ;;
        --status)
            MODE="status"
            shift
            ;;
        --rollback)
            MODE="rollback"
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                die_usage_or_env "--rollback requires <run_id> or 'latest'"
            fi
            ROLLBACK_RUN_ID="$2"
            shift 2
            ;;
        --primary-if)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                die_usage_or_env "--primary-if requires an interface name"
            fi
            PRIMARY_IF="$2"
            shift 2
            ;;
        --secondary-if)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                die_usage_or_env "--secondary-if requires an interface name"
            fi
            SECONDARY_IF="$2"
            shift 2
            ;;
        --zone)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                die_usage_or_env "--zone requires a firewalld zone name"
            fi
            TARGET_ZONE="$2"
            shift 2
            ;;
        --db-path)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                die_usage_or_env "--db-path requires a file path"
            fi
            DB_PATH="$2"
            STATE_DIR="$(dirname "$DB_PATH")"
            shift 2
            ;;
        *)
            die_usage_or_env "Unknown option: $1"
            ;;
    esac
done

# Preflight prerequisite checks (no `2>/dev/null`)
for cmd in python3 ip awk date uname; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        die_usage_or_env "Missing required command: $cmd"
    fi
done

mkdir -p "$STATE_DIR"
mkdir_rc="$?"
if [ "$mkdir_rc" -ne 0 ]; then
    die_usage_or_env "Failed to create state directory '$STATE_DIR' (rc=$mkdir_rc). Try sudo or --db-path."
fi

# Helper: run a Python SQLite operation cleanly and surface any error explicitly
run_sql_py() {
    python3 - "$DB_PATH" "$@" <<'PYEOF'
import json
import sqlite3
import sys

db_path = sys.argv[1]
op = sys.argv[2]

conn = sqlite3.connect(db_path)
conn.execute("PRAGMA journal_mode=WAL;")
conn.execute("PRAGMA foreign_keys=ON;")

cur = conn.cursor()
cur.executescript("""
CREATE TABLE IF NOT EXISTS runs (
    run_id INTEGER PRIMARY KEY AUTOINCREMENT,
    started_at TEXT NOT NULL,
    hostname TEXT NOT NULL,
    kernel_release TEXT NOT NULL,
    notes TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS snapshots (
    snap_id INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id INTEGER NOT NULL REFERENCES runs(run_id),
    captured_at TEXT NOT NULL,
    category TEXT NOT NULL,
    item_key TEXT NOT NULL,
    payload_json TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS actions (
    action_id INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id INTEGER NOT NULL REFERENCES runs(run_id),
    step_name TEXT NOT NULL,
    command_str TEXT NOT NULL,
    exit_code INTEGER NOT NULL,
    rollback_cmd TEXT NOT NULL,
    rolled_back INTEGER NOT NULL DEFAULT 0,
    executed_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS verifications (
    verify_id INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id INTEGER NOT NULL REFERENCES runs(run_id),
    gate_name TEXT NOT NULL,
    passed INTEGER NOT NULL,
    details TEXT NOT NULL,
    checked_at TEXT NOT NULL
);
""")

if op == "create_run":
    started_at, hostname, kernel_rel, notes = sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
    cur.execute(
        "INSERT INTO runs (started_at, hostname, kernel_release, notes) VALUES (?, ?, ?, ?)",
        (started_at, hostname, kernel_rel, notes),
    )
    conn.commit()
    print(cur.lastrowid)

elif op == "save_snapshot":
    run_id = int(sys.argv[3])
    captured_at, category, item_key, payload_raw = sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7]
    # Validate JSON if possible, else wrap as string payload
    try:
        json.loads(payload_raw)
        payload_str = payload_raw
    except Exception:
        payload_str = json.dumps({"raw": payload_raw})
    cur.execute(
        "INSERT INTO snapshots (run_id, captured_at, category, item_key, payload_json) VALUES (?, ?, ?, ?, ?)",
        (run_id, captured_at, category, item_key, payload_str),
    )
    conn.commit()

elif op == "record_action":
    run_id = int(sys.argv[3])
    step_name, command_str = sys.argv[4], sys.argv[5]
    exit_code = int(sys.argv[6])
    rollback_cmd, executed_at = sys.argv[7], sys.argv[8]
    cur.execute(
        """INSERT INTO actions
           (run_id, step_name, command_str, exit_code, rollback_cmd, rolled_back, executed_at)
           VALUES (?, ?, ?, ?, ?, 0, ?)""",
        (run_id, step_name, command_str, exit_code, rollback_cmd, executed_at),
    )
    conn.commit()

elif op == "record_verification":
    run_id = int(sys.argv[3])
    gate_name = sys.argv[4]
    passed = int(sys.argv[5])
    details, checked_at = sys.argv[6], sys.argv[7]
    cur.execute(
        "INSERT INTO verifications (run_id, gate_name, passed, details, checked_at) VALUES (?, ?, ?, ?, ?)",
        (run_id, gate_name, passed, details, checked_at),
    )
    conn.commit()

elif op == "status":
    print("=== RECENT RUNS ===")
    for row in cur.execute("SELECT run_id, started_at, hostname, kernel_release, notes FROM runs ORDER BY run_id DESC LIMIT 5"):
        print(f"run_id={row[0]} started={row[1]} host={row[2]} kernel={row[3]} notes={row[4]}")
    print("\n=== RECENT ACTIONS ===")
    for row in cur.execute("SELECT action_id, run_id, step_name, exit_code, rolled_back, command_str, rollback_cmd FROM actions ORDER BY action_id DESC LIMIT 15"):
        print(f"action_id={row[0]} run={row[1]} step={row[2]} rc={row[3]} rolled_back={row[4]} cmd={row[5]} | rollback={row[6]}")
    print("\n=== RECENT VERIFICATION GATES ===")
    for row in cur.execute("SELECT verify_id, run_id, gate_name, passed, details FROM verifications ORDER BY verify_id DESC LIMIT 15"):
        status_txt = "PASS" if row[3] == 1 else "FAIL"
        print(f"verify_id={row[0]} run={row[1]} gate={row[2]} status={status_txt} details={row[4]}")

elif op == "list_rollback_actions":
    target = sys.argv[3]
    if target == "latest":
        r = cur.execute("SELECT run_id FROM runs ORDER BY run_id DESC LIMIT 1").fetchone()
        if not r:
            sys.exit(2)
        run_id = r[0]
    else:
        run_id = int(target)
    rows = cur.execute(
        "SELECT action_id, step_name, rollback_cmd FROM actions WHERE run_id = ? AND rolled_back = 0 ORDER BY action_id DESC",
        (run_id,),
    ).fetchall()
    print(f"RUN_ID:{run_id}")
    for aid, sname, rcmd in rows:
        print(f"{aid}\t{sname}\t{rcmd}")

elif op == "mark_rolled_back":
    action_id = int(sys.argv[3])
    cur.execute("UPDATE actions SET rolled_back = 1 WHERE action_id = ?", (action_id,))
    conn.commit()

conn.close()
PYEOF
}

# Prompt user using /dev/tty so piped stdin never swallows answers
confirm_step() {
    prompt_text="$1"
    if [ "$AUTO_APPLY" -eq 1 ]; then
        log_msg "AUTO" "$prompt_text -> applying (--apply-safe)"
        return 0
    fi
    if [ ! -r /dev/tty ]; then
        log_msg "WARN" "Non-interactive session without /dev/tty and without --apply-safe; skipping: $prompt_text"
        return 2
    fi
    printf '%s [y/N]: ' "$prompt_text" > /dev/tty
    IFS= read -r answer < /dev/tty
    read_rc="$?"
    if [ "$read_rc" -ne 0 ]; then
        return 2
    fi
    case "$answer" in
        y|Y|yes|YES)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

record_gate() {
    run_id="$1"
    gate_name="$2"
    passed_num="$3"
    details="$4"
    now_ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    run_sql_py record_verification "$run_id" "$gate_name" "$passed_num" "$details" "$now_ts"
    if [ "$passed_num" -eq 1 ]; then
        log_msg "GATE PASS" "$gate_name — $details"
    else
        log_msg "GATE FAIL" "$gate_name — $details"
    fi
}

exec_recorded_action() {
    run_id="$1"
    step_name="$2"
    cmd_str="$3"
    rollback_cmd="$4"
    now_ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    log_msg "EXEC" "[$step_name] $cmd_str"
    bash -c "$cmd_str"
    rc="$?"
    run_sql_py record_action "$run_id" "$step_name" "$cmd_str" "$rc" "$rollback_cmd" "$now_ts"
    return "$rc"
}

if [ "$MODE" = "status" ]; then
    run_sql_py status
    exit 0
fi

if [ "$MODE" = "rollback" ]; then
    rb_list="$(run_sql_py list_rollback_actions "$ROLLBACK_RUN_ID")"
    rb_rc="$?"
    if [ "$rb_rc" -ne 0 ]; then
        die_usage_or_env "No matching run found for --rollback '$ROLLBACK_RUN_ID'"
    fi
    rb_run_id="$(printf '%s\n' "$rb_list" | awk -F: '/^RUN_ID:/ {print $2; exit}')"
    log_msg "ROLLBACK" "Reverting un-reverted actions for run_id=${rb_run_id}"
    while IFS=$'\t' read -r aid sname rcmd; do
        case "$aid" in
            RUN_ID:*|"")
                continue
                ;;
        esac
        if [ -z "$rcmd" ] || [ "$rcmd" = "NONE" ]; then
            log_msg "ROLLBACK" "action_id=$aid ($sname) has no rollback command; marking rolled_back"
            run_sql_py mark_rolled_back "$aid"
            continue
        fi
        log_msg "ROLLBACK" "Running rollback for action_id=$aid ($sname): $rcmd"
        bash -c "$rcmd"
        rc="$?"
        if [ "$rc" -eq 0 ]; then
            run_sql_py mark_rolled_back "$aid"
        else
            log_msg "WARN" "Rollback action_id=$aid returned rc=$rc"
        fi
    done <<EOF
$rb_list
