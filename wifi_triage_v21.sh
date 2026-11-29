#!/usr/bin/env bash
# =============================================================================
# wifi_triage_v21.sh
# Database-driven, reversible wireless triage walkthrough and multi-NIC
# failover / failback controller for primary/secondary wireless interfaces,
# capability/RTNETLINK checks, Wi-Fi power-save, USB autosuspend,
# /etc/resolv.conf, firewalld/NetworkManager zones, and bounded SELinux AVC
# telemetry.
#
# Control Flow & Guardrails:
#   - Tracks status in top-level `SCRIPT_RC` (0 = pass, 2 = error or gate fail)
#     and uses `return` inside functions, falling through naturally to EOF with
#     zero `exit` statements anywhere in this file.
#   - Never uses `sed`, `set -e`, `2>/dev/null`, or `rm -rf`.
#   - Logs and prints diagnostic telemetry to stderr and SQLite (WAL mode).
#   - Only reads /sys/class/net/<if>/carrier when operstate=up so down links
#     never emit `Invalid argument`.
#   - Explicitly notes what cannot be fixed by scripting alone: physical RF/USB
#     bus (-71 / -EPROTO) faults, driver firmware bugs, missing kernel
#     capabilities (RTNETLINK EPERM), and missing SELinux policy rules.
#
# Verified HTTP & ISBN Citations:
#   - NetworkManager nmcli:
#       https://networkmanager.dev/docs/api/latest/nmcli.html
#   - NetworkManager Wireless Settings:
#       https://networkmanager.dev/docs/api/latest/settings-wireless.html
#   - firewalld Documentation:
#       https://firewalld.org/documentation/
#   - Red Hat Enterprise Linux Using SELinux:
#       https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/using_selinux/index
#   - Linux Kernel USB Power Management:
#       https://www.kernel.org/doc/html/latest/driver-api/usb/power-management.html
#   - Linux Wireless Subsystem Documentation:
#       https://wireless.docs.kernel.org/
#   - Corbet, Rubini, Kroah-Hartman, "Linux Device Drivers", 3rd ed.,
#       ISBN 978-0596005900 (sysfs, USB/PCI bus & driver state)
#   - Fall & Stevens, "TCP/IP Illustrated, Vol. 1: The Protocols", 2nd ed.,
#       ISBN 978-0321336316 (link state, ARP/neighbor resolution, IP routing)
#   - Owens, "SQLite: The Definitive Guide",
#       ISBN 978-0596521189 (embedded SQLite WAL schema and transactions)
# =============================================================================

STATE_DIR="${WIFI_TRIAGE_STATE_DIR:-$HOME/.local/state/wifi_triage_v21}"
DB_PATH="${WIFI_TRIAGE_DB_PATH:-$STATE_DIR/triage.sqlite3}"
MODE="walkthrough"
AUTO_APPLY=0
ROLLBACK_TARGET=""
PRIMARY_IF=""
SECONDARY_IF=""
TARGET_ZONE="home"
RUN_ID=""
SCRIPT_RC=0
GATE_FAILS=0
CAP_NET_ADMIN=0
CAP_SYS_ADMIN=0
SELF="$0"

log_telemetry() {
    _lvl="$1"
    shift
    _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    printf '[%s] [%s] %s\n' "$_ts" "$_lvl" "$*" >&2
}

mark_error() {
    log_telemetry "ERROR" "$*"
    SCRIPT_RC=2
    return 2
}

print_usage() {
    cat <<'USAGE'
Usage: wifi_triage_v21.sh [options]

Modes:
  (default)                Walk through all 7 triage steps with verification gates
  --failover               Evaluate primary link/route health; fail over to
                           secondary wireless NIC when primary is unhealthy
  --failback               Restore primary wireless NIC when healthy and
                           quiesce secondary wireless NIC
  --apply-safe             Non-interactive; apply reversible safe steps
  --status                 Print recent SQLite runs, snapshots, actions, gates
  --rollback <target>      Revert actions (<run_id|latest|latest-actionable>)
  --help                   Print usage and return cleanly

Options:
  --primary-if IFACE       Primary wireless interface (default: first wireless)
  --secondary-if IFACE     Secondary wireless interface (default: second wireless)
  --zone ZONE              Target firewalld/NM zone (default: home)
  --db-path PATH           SQLite database path

Uses SCRIPT_RC (0 = pass, 2 = error/gate fail) and `return` with zero `exit`.
USAGE
}

parse_cli_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                print_usage
                MODE="help"
                return 0
                ;;
            --failover)
                MODE="failover"
                shift
                ;;
            --failback)
                MODE="failback"
                shift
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
                if [ "$#" -lt 2 ]; then
                    mark_error "--rollback requires <run_id|latest|latest-actionable>"
                    return 2
                fi
                MODE="rollback"
                ROLLBACK_TARGET="$2"
                shift 2
                ;;
            --primary-if)
                if [ "$#" -lt 2 ]; then
                    mark_error "--primary-if requires IFACE"
                    return 2
                fi
                PRIMARY_IF="$2"
                shift 2
                ;;
            --secondary-if)
                if [ "$#" -lt 2 ]; then
                    mark_error "--secondary-if requires IFACE"
                    return 2
                fi
                SECONDARY_IF="$2"
                shift 2
                ;;
            --zone)
                if [ "$#" -lt 2 ]; then
                    mark_error "--zone requires ZONE"
                    return 2
                fi
                TARGET_ZONE="$2"
                shift 2
                ;;
            --db-path)
                if [ "$#" -lt 2 ]; then
                    mark_error "--db-path requires PATH"
                    return 2
                fi
                DB_PATH="$2"
                STATE_DIR="$(dirname "$DB_PATH")"
                shift 2
                ;;
            *)
                mark_error "Unknown option: $1"
                return 2
                ;;
        esac
    done
    return 0
}

check_base_prereqs() {
    for _cmd in python3 awk grep find date uname; do
        if ! command -v "$_cmd" > /dev/null; then
            mark_error "Missing required command: $_cmd"
            return 2
        fi
    done
    if ! mkdir -p "$STATE_DIR"; then
        mark_error "Cannot create state directory: $STATE_DIR"
        return 2
    fi
    return 0
}

check_net_prereqs() {
    for _cmd in ip; do
        if ! command -v "$_cmd" > /dev/null; then
            mark_error "Missing network command: $_cmd"
            return 2
        fi
    done
    return 0
}

detect_capabilities_and_ns() {
    CAP_NET_ADMIN=0
    CAP_SYS_ADMIN=0
    if [ -r /proc/self/status ]; then
        _eff_hex="$(awk '/^CapEff:/{print $2}' /proc/self/status)"
        if [ -n "$_eff_hex" ]; then
            _cap_info="$(python3 - "$_eff_hex" <<'PYEOF'
import sys
val = int(sys.argv[1], 16)
net_admin = 1 if (val & (1 << 12)) else 0
sys_admin = 1 if (val & (1 << 21)) else 0
print(f"{net_admin} {sys_admin} 0x{val:x}")
PYEOF
)"
            CAP_NET_ADMIN="$(printf '%s' "$_cap_info" | awk '{print $1}')"
            CAP_SYS_ADMIN="$(printf '%s' "$_cap_info" | awk '{print $2}')"
            _cap_hex_norm="$(printf '%s' "$_cap_info" | awk '{print $3}')"
        else
            _cap_hex_norm="unknown"
        fi
    else
        _cap_hex_norm="unavailable"
    fi
    _net_ns="$(readlink /proc/self/ns/net || echo unknown)"
    log_telemetry "TELEMETRY" "uid=$(id -u) euid=$(id -u) cap_eff=$_cap_hex_norm cap_net_admin=$CAP_NET_ADMIN cap_sys_admin=$CAP_SYS_ADMIN net_ns=$_net_ns"
    if [ -n "$RUN_ID" ]; then
        save_diag_snapshot "runtime" "caps_ns" "uid=$(id -u) cap_eff=$_cap_hex_norm cap_net_admin=$CAP_NET_ADMIN cap_sys_admin=$CAP_SYS_ADMIN net_ns=$_net_ns"
    fi
    return 0
}

run_db_op() {
    python3 - "$DB_PATH" "$@" <<'PYEOF'
import json
import os
import sqlite3
import sys

db_path = sys.argv[1]
op = sys.argv[2]
parent = os.path.dirname(db_path)
if parent:
    os.makedirs(parent, exist_ok=True)

conn = sqlite3.connect(db_path)
conn.execute("PRAGMA journal_mode=WAL")
conn.execute("PRAGMA foreign_keys=ON")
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
  rc_code INTEGER NOT NULL,
  rollback_cmd TEXT NOT NULL,
  rolled_back INTEGER NOT NULL DEFAULT 0,
  executed_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS verifications (
  verify_id INTEGER PRIMARY KEY AUTOINCREMENT,
  run_id INTEGER NOT NULL REFERENCES runs(run_id),
  gate_name TEXT NOT NULL,
  gate_ok INTEGER NOT NULL,
  details TEXT NOT NULL,
  checked_at TEXT NOT NULL
);
""")

rc_out = 0
try:
    if op == "create_run":
        cur.execute(
            "INSERT INTO runs (started_at, hostname, kernel_release, notes) VALUES (?,?,?,?)",
            tuple(sys.argv[3:7]),
        )
        conn.commit()
        print(cur.lastrowid)
    elif op == "save_snapshot":
        raw_payload = sys.argv[7]
        try:
            json.loads(raw_payload)
            payload_str = raw_payload
        except Exception:
            payload_str = json.dumps({"raw": raw_payload})
        cur.execute(
            "INSERT INTO snapshots (run_id, captured_at, category, item_key, payload_json) VALUES (?,?,?,?,?)",
            (int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6], payload_str),
        )
        conn.commit()
    elif op == "record_action":
        cur.execute(
            "INSERT INTO actions (run_id, step_name, command_str, rc_code, rollback_cmd, rolled_back, executed_at) VALUES (?,?,?,?,?,0,?)",
            (int(sys.argv[3]), sys.argv[4], sys.argv[5], int(sys.argv[6]), sys.argv[7], sys.argv[8]),
        )
        conn.commit()
    elif op == "record_verification":
        cur.execute(
            "INSERT INTO verifications (run_id, gate_name, gate_ok, details, checked_at) VALUES (?,?,?,?,?)",
            (int(sys.argv[3]), sys.argv[4], int(sys.argv[5]), sys.argv[6], sys.argv[7]),
        )
        conn.commit()
    elif op == "status":
        queries = [
            ("RUNS", "SELECT run_id,started_at,hostname,kernel_release,notes FROM runs ORDER BY run_id DESC LIMIT 5"),
            ("SNAPSHOTS", "SELECT snap_id,run_id,category,item_key,captured_at FROM snapshots ORDER BY snap_id DESC LIMIT 12"),
            ("ACTIONS", "SELECT action_id,run_id,step_name,rc_code,rolled_back,command_str,rollback_cmd FROM actions ORDER BY action_id DESC LIMIT 20"),
            ("GATES", "SELECT verify_id,run_id,gate_name,gate_ok,details FROM verifications ORDER BY verify_id DESC LIMIT 20"),
        ]
        for title, sql in queries:
            print(f"=== {title} ===")
            for row in cur.execute(sql):
                print(" | ".join(str(col) for col in row))
    elif op == "list_rollback":
        target = sys.argv[3]
        if target == "latest":
            row = cur.execute("SELECT run_id FROM runs ORDER BY run_id DESC LIMIT 1").fetchone()
            rid = row[0] if row else None
        elif target == "latest-actionable":
            row = cur.execute(
                "SELECT run_id FROM actions WHERE rolled_back=0 ORDER BY action_id DESC LIMIT 1"
            ).fetchone()
            rid = row[0] if row else None
        else:
            rid = int(target)
        if rid is None:
            print("NO_RUNS", file=sys.stderr)
            rc_out = 2
        else:
            print(f"RUN_ID\t{rid}")
            for row in cur.execute(
                "SELECT action_id, step_name, rollback_cmd FROM actions WHERE run_id=? AND rolled_back=0 ORDER BY action_id DESC",
                (rid,),
            ):
                print(f"{row[0]}\t{row[1]}\t{row[2]}")
    elif op == "mark_rolled_back":
        c2 = cur.execute("UPDATE actions SET rolled_back=1 WHERE action_id=?", (int(sys.argv[3]),))
        conn.commit()
        print(f"ROLLED_BACK_ROWS={c2.rowcount}")
        if c2.rowcount < 1:
            rc_out = 2
    else:
        print(f"Unknown db op: {op}", file=sys.stderr)
        rc_out = 2
except Exception as exc:
    print(f"DB_ERROR: {exc}", file=sys.stderr)
    rc_out = 2
finally:
    conn.close()

if rc_out != 0:
    print(f"DB_STATUS_CODE={rc_out}", file=sys.stderr)
PYEOF
}

save_diag_snapshot() {
    _cat="$1"
    _key="$2"
    _val="$3"
    _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    run_db_op save_snapshot "$RUN_ID" "$_ts" "$_cat" "$_key" "$_val"
    return 0
}

record_gate_result() {
    _gname="$1"
    _ok="$2"
    _info="$3"
    _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    run_db_op record_verification "$RUN_ID" "$_gname" "$_ok" "$_info" "$_ts"
    if [ "$_ok" -eq 1 ]; then
        log_telemetry "GATE:PASS" "$_gname — $_info"
    else
        log_telemetry "GATE:FAIL" "$_gname — $_info"
        GATE_FAILS=$((GATE_FAILS + 1))
    fi
    return 0
}

run_tracked_action() {
    _step="$1"
    _cmd="$2"
    _rb="$3"
    _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    log_telemetry "EXEC" "[$_step] $_cmd"
    bash -c "$_cmd"
    _rc=$?
    if [ "$_rc" -ne 0 ] && [ "$CAP_NET_ADMIN" -eq 0 ]; then
        log_telemetry "GUIDE" "Resolution for RTNETLINK answers: Operation not permitted -> run with sudo/CAP_NET_ADMIN"
    fi
    run_db_op record_action "$RUN_ID" "$_step" "$_cmd" "$_rc" "$_rb" "$_ts"
    return "$_rc"
}

prompt_step() {
    _msg="$1"
    if [ "$AUTO_APPLY" -eq 1 ]; then
        log_telemetry "AUTO" "$_msg -> applying (--apply-safe)"
        return 0
    fi
    if ! ( : > /dev/tty ) > /dev/null; then
        log_telemetry "SKIP" "No writable /dev/tty; skipping: $_msg"
        return 2
    fi
    printf '%s [y/N]: ' "$_msg" > /dev/tty
    _ans=""
    if ! IFS= read -r _ans < /dev/tty; then
        return 2
    fi
    case "$_ans" in
        y|Y|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

show_status_mode() {
    run_db_op status
    return 0
}

run_rollback_mode() {
    detect_capabilities_and_ns
    _rb_listing="$(run_db_op list_rollback "$ROLLBACK_TARGET")"
    _rid="$(printf '%s\n' "$_rb_listing" | awk -F'\t' '$1=="RUN_ID"{print $2}')"
    if [ -z "$_rid" ]; then
        mark_error "Rollback target not found: $ROLLBACK_TARGET"
        return 2
    fi
    log_telemetry "ROLLBACK" "Reverting actions for run_id=$_rid (cap_net_admin=$CAP_NET_ADMIN)"
    _found=0
    _pending_unreverted=0
    while IFS=$'\t' read -r _aid _sname _rbcmd; do
        [ -z "$_aid" ] && continue
        [ "$_aid" = "RUN_ID" ] && continue
        _found=1
        if [ -z "$_rbcmd" ] || [ "$_rbcmd" = "NONE" ]; then
            log_telemetry "ROLLBACK" "aid=$_aid ($_sname): no rollback command; marking rolled_back"
            _m_out="$(run_db_op mark_rolled_back "$_aid")"
            log_telemetry "DB" "aid=$_aid $_m_out"
            continue
        fi
        log_telemetry "ROLLBACK" "aid=$_aid ($_sname): $_rbcmd"
        bash -c "$_rbcmd"
        _rrc=$?
        if [ "$_rrc" -eq 0 ]; then
            _m_out="$(run_db_op mark_rolled_back "$_aid")"
            log_telemetry "DB" "aid=$_aid $_m_out"
        else
            _pending_unreverted=$((_pending_unreverted + 1))
            if [ "$CAP_NET_ADMIN" -eq 0 ]; then
                log_telemetry "GUIDE" "Resolution for RTNETLINK answers: Operation not permitted -> re-run --rollback $_rid with sudo/CAP_NET_ADMIN"
            fi
            SCRIPT_RC=2
        fi
    done <<< "$_rb_listing"
    if [ "$_found" -eq 0 ]; then
        log_telemetry "ROLLBACK" "No pending rollback actions for run_id=$_rid"
    elif [ "$_pending_unreverted" -gt 0 ]; then
        log_telemetry "GUIDE" "Pending un-reverted rollback actions=$_pending_unreverted for run_id=$_rid"
    fi
    return "$SCRIPT_RC"
}

discover_wireless_ifaces() {
    _wifi_list="$(python3 - <<'PYEOF'
import glob, os
ifaces = sorted(os.path.basename(os.path.dirname(p)) for p in glob.glob("/sys/class/net/*/wireless"))
print(" ".join(ifaces))
PYEOF
)"
    log_telemetry "TELEMETRY" "detected_wireless_ifaces=${_wifi_list:-none}"
    if [ -z "$PRIMARY_IF" ]; then
        PRIMARY_IF="$(printf '%s\n' "$_wifi_list" | awk '{print $1}')"
    fi
    if [ -z "$SECONDARY_IF" ]; then
        SECONDARY_IF="$(printf '%s\n' "$_wifi_list" | awk '{print $2}')"
    fi
    return 0
}

read_safe_carrier() {
    _if="$1"
    _op="$2"
    if [ "$_op" != "up" ]; then
        printf '%s\n' "na_down"
        return 0
    fi
    if [ -r "/sys/class/net/$_if/carrier" ]; then
        _c="$(cat "/sys/class/net/$_if/carrier" || true)"
        [ -n "$_c" ] && printf '%s\n' "$_c" || printf '%s\n' "unknown"
        return 0
    fi
    printf '%s\n' "unknown"
    return 0
}

emit_iface_telemetry() {
    _if="$1"
    [ -z "$_if" ] && return 0
    if [ ! -d "/sys/class/net/$_if" ]; then
        log_telemetry "TELEMETRY" "iface=$_if present=no"
        return 0
    fi
    _op="$(cat "/sys/class/net/$_if/operstate")"
    _car="$(read_safe_carrier "$_if" "$_op")"
    _drv="unknown"
    if [ -L "/sys/class/net/$_if/device/driver" ]; then
        _drv="$(basename "$(readlink -f "/sys/class/net/$_if/device/driver")")"
    fi
    _conn="n/a"
    if command -v nmcli > /dev/null; then
        _conn="$(nmcli -t -f DEVICE,CONNECTION device status | awk -F':' -v d="$_if" '$1==d {print ($2=="" ? "none" : $2)}')"
        [ -z "$_conn" ] && _conn="none"
    fi
    _addr_cnt="$(ip -o addr show dev "$_if" | awk 'END{print NR+0}')"
    _rt_cnt="$(ip route show default dev "$_if" | awk 'END{print NR+0}')"
    log_telemetry "TELEMETRY" "iface=$_if operstate=$_op carrier=$_car driver=$_drv addrs=$_addr_cnt def_routes=$_rt_cnt nm_conn=$_conn"
    save_diag_snapshot "telemetry" "iface:$_if" "operstate=$_op carrier=$_car driver=$_drv addrs=$_addr_cnt def_routes=$_rt_cnt nm_conn=$_conn"
    return 0
}

is_iface_healthy() {
    _if="$1"
    [ -z "$_if" ] && return 1
    [ ! -d "/sys/class/net/$_if" ] && return 1
    _op="$(cat "/sys/class/net/$_if/operstate")"
    [ "$_op" != "up" ] && return 1
    _car="$(read_safe_carrier "$_if" "$_op")"
    _addr_cnt="$(ip -o addr show dev "$_if" | awk 'END{print NR+0}')"
    _has_rt="$(ip route show default dev "$_if" | head -n 1)"
    if [ "$_car" = "1" ] && [ "$_addr_cnt" -gt 0 ] && [ -n "$_has_rt" ]; then
        return 0
    fi
    return 1
}

attempt_link_recovery() {
    _if="$1"
    [ -z "$_if" ] && return 1
    _st="$(cat "/sys/class/net/$_if/operstate")"
    [ "$_st" = "up" ] && return 0
    log_telemetry "WARN" "$_if operstate=$_st; attempting link/NM recovery"
    if command -v nmcli > /dev/null && nmcli -t -f DEVICE device status | grep -q "^${_if}:"; then
        nmcli device connect "$_if" > /dev/null || true
    else
        ip link set dev "$_if" up || true
    fi
    sleep 2
    _st2="$(cat "/sys/class/net/$_if/operstate")"
    if [ "$_st2" = "up" ]; then
        log_telemetry "INFO" "$_if recovered to operstate=up"
        return 0
    fi
    if [ "$CAP_NET_ADMIN" -eq 0 ]; then
        log_telemetry "GUIDE" "Resolution for RTNETLINK answers: Operation not permitted -> run with sudo/CAP_NET_ADMIN"
    fi
    return 1
}

perform_multi_nic_failover() {
    log_telemetry "STEP" "Multi-NIC failover evaluation (primary=${PRIMARY_IF:-none} secondary=${SECONDARY_IF:-none})"
    if [ -z "$PRIMARY_IF" ] || [ ! -d "/sys/class/net/$PRIMARY_IF" ]; then
        mark_error "Primary wireless interface '$PRIMARY_IF' not present"
        return 2
    fi
    if is_iface_healthy "$PRIMARY_IF"; then
        log_telemetry "INFO" "Primary '$PRIMARY_IF' healthy; keeping secondary '${SECONDARY_IF:-none}' quiesced"
        if [ -n "$SECONDARY_IF" ] && [ -d "/sys/class/net/$SECONDARY_IF" ]; then
            _sec_st="$(cat "/sys/class/net/$SECONDARY_IF/operstate")"
            if [ "$_sec_st" != "down" ]; then
                run_tracked_action "failover_quiesce_secondary" \
                    "ip link set dev '$SECONDARY_IF' down" \
                    "ip link set dev '$SECONDARY_IF' up" || true
            fi
        fi
        record_gate_result "gate_primary_wifi_up" 1 "primary=$PRIMARY_IF healthy"
        record_gate_result "gate_failover_ready" 1 "primary=$PRIMARY_IF active; secondary=${SECONDARY_IF:-none} standby"
        return 0
    fi

    log_telemetry "WARN" "Primary '$PRIMARY_IF' unhealthy; attempting primary recovery before failover"
    attempt_link_recovery "$PRIMARY_IF" || true
    if is_iface_healthy "$PRIMARY_IF"; then
        record_gate_result "gate_primary_wifi_up" 1 "primary=$PRIMARY_IF recovered"
        record_gate_result "gate_failover_ready" 1 "primary=$PRIMARY_IF recovered without secondary switch"
        return 0
    fi

    if [ -z "$SECONDARY_IF" ] || [ ! -d "/sys/class/net/$SECONDARY_IF" ]; then
        record_gate_result "gate_failover_ready" 0 "primary=$PRIMARY_IF unhealthy and no secondary NIC '$SECONDARY_IF' available"
        return 2
    fi

    _fo_cmd="ip link set dev '$SECONDARY_IF' up"
    if command -v nmcli > /dev/null && nmcli -t -f DEVICE device status | grep -q "^${SECONDARY_IF}:"; then
        _fo_cmd="ip link set dev '$SECONDARY_IF' up && nmcli device connect '$SECONDARY_IF'"
    fi
    run_tracked_action "failover_activate_secondary" \
        "$_fo_cmd" \
        "ip link set dev '$SECONDARY_IF' down" || true
    sleep 2
    if is_iface_healthy "$SECONDARY_IF"; then
        record_gate_result "gate_failover_ready" 1 "failed over from $PRIMARY_IF to $SECONDARY_IF"
        return 0
    fi
    record_gate_result "gate_failover_ready" 0 "failover to $SECONDARY_IF incomplete (check CAP_NET_ADMIN / RF / AP / DHCP)"
    return 2
}

perform_multi_nic_failback() {
    log_telemetry "STEP" "Multi-NIC failback evaluation (primary=${PRIMARY_IF:-none} secondary=${SECONDARY_IF:-none})"
    if [ -z "$PRIMARY_IF" ] || [ ! -d "/sys/class/net/$PRIMARY_IF" ]; then
        mark_error "Primary wireless interface '$PRIMARY_IF' not present"
        return 2
    fi
    _fb_cmd="ip link set dev '$PRIMARY_IF' up"
    if command -v nmcli > /dev/null && nmcli -t -f DEVICE device status | grep -q "^${PRIMARY_IF}:"; then
        _fb_cmd="ip link set dev '$PRIMARY_IF' up && nmcli device connect '$PRIMARY_IF'"
    fi
    if ! is_iface_healthy "$PRIMARY_IF"; then
        run_tracked_action "failback_activate_primary" \
            "$_fb_cmd" \
            "ip link set dev '$PRIMARY_IF' down" || true
        sleep 2
    fi
    if is_iface_healthy "$PRIMARY_IF"; then
        if [ -n "$SECONDARY_IF" ] && [ -d "/sys/class/net/$SECONDARY_IF" ]; then
            _sec_st="$(cat "/sys/class/net/$SECONDARY_IF/operstate")"
            if [ "$_sec_st" != "down" ]; then
                run_tracked_action "failback_quiesce_secondary" \
                    "ip link set dev '$SECONDARY_IF' down" \
                    "ip link set dev '$SECONDARY_IF' up" || true
            fi
        fi
        record_gate_result "gate_primary_wifi_up" 1 "primary=$PRIMARY_IF healthy after failback"
        record_gate_result "gate_failback_ready" 1 "primary=$PRIMARY_IF restored; secondary=${SECONDARY_IF:-none} quiesced"
        return 0
    fi
    record_gate_result "gate_failback_ready" 0 "primary=$PRIMARY_IF not healthy for failback"
    return 2
}

apply_zone_safely() {
    _if="$1"
    [ -z "$_if" ] && return 0
    [ ! -d "/sys/class/net/$_if" ] && return 0
    if ! command -v firewall-cmd > /dev/null; then
        log_telemetry "SKIP" "firewall-cmd unavailable; zone step skipped for $_if"
        return 0
    fi

    _cur_fw="$(firewall-cmd --get-zone-of-interface="$_if")"
    log_telemetry "TELEMETRY" "iface=$_if firewalld_zone=$_cur_fw target_zone=$TARGET_ZONE"

    _active_conn=""
    if command -v nmcli > /dev/null; then
        _active_conn="$(nmcli -t -f NAME,DEVICE connection show --active | awk -F':' -v d="$_if" '{gsub(/\\\\:/,":",$1); if($2==d) {print $1}}')"
    fi

    if [ -n "$_active_conn" ]; then
        _cur_nm="$(nmcli -g connection.zone connection show "$_active_conn")"
        if [ "$_cur_nm" = "$TARGET_ZONE" ] && [ "$_cur_fw" = "$TARGET_ZONE" ]; then
            log_telemetry "SKIP" "$_if already aligned to zone $TARGET_ZONE (conn=$_active_conn)"
        else
            prompt_step "Set NM conn '$_active_conn' zone to '$TARGET_ZONE' (was '$_cur_nm') and reapply $_if"
            _rc=$?
            if [ "$_rc" -eq 0 ]; then
                run_tracked_action "nm_zone:$_if" \
                    "nmcli connection modify '$_active_conn' connection.zone '$TARGET_ZONE' && nmcli device reapply '$_if'" \
                    "nmcli connection modify '$_active_conn' connection.zone '$_cur_nm' && nmcli device reapply '$_if'"
            fi
        fi
    else
        log_telemetry "INFO" "No active NM connection profile on $_if; using direct firewalld zone path"
        if [ "$_cur_fw" = "$TARGET_ZONE" ]; then
            log_telemetry "SKIP" "$_if firewalld zone already $TARGET_ZONE"
        else
            prompt_step "Bind $_if to firewalld zone '$TARGET_ZONE' (current: '$_cur_fw')"
            _rc=$?
            if [ "$_rc" -eq 0 ]; then
                if [ -z "$_cur_fw" ] || [ "$_cur_fw" = "no zone" ]; then
                    _do_cmd="firewall-cmd --zone='$TARGET_ZONE' --add-interface='$_if' --permanent && firewall-cmd --reload"
                    _undo_cmd="firewall-cmd --zone='$TARGET_ZONE' --remove-interface='$_if' --permanent && firewall-cmd --reload"
                else
                    _do_cmd="firewall-cmd --zone='$TARGET_ZONE' --change-interface='$_if' --permanent && firewall-cmd --reload"
                    _undo_cmd="firewall-cmd --zone='$_cur_fw' --change-interface='$_if' --permanent && firewall-cmd --reload"
                fi
                run_tracked_action "fw_zone:$_if" "$_do_cmd" "$_undo_cmd"
            fi
        fi
    fi

    _after_fw="$(firewall-cmd --get-zone-of-interface="$_if")"
    _after_nm="n/a"
    if [ -n "$_active_conn" ] && command -v nmcli > /dev/null; then
        _after_nm="$(nmcli -g connection.zone connection show "$_active_conn")"
    fi
    if [ "$_after_fw" = "$TARGET_ZONE" ] || [ "$_after_nm" = "$TARGET_ZONE" ]; then
        record_gate_result "gate_fw_zone:$_if" 1 "fw=$_after_fw nm=$_after_nm conn=${_active_conn:-none}"
    else
        record_gate_result "gate_fw_zone:$_if" 0 "fw=$_after_fw nm=$_after_nm expected=$TARGET_ZONE"
    fi
    return 0
}

run_walkthrough_mode() {
    _now="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    RUN_ID="$(run_db_op create_run "$_now" "$(uname -n)" "$(uname -r)" "wifi_triage_v21")"
    if [ -z "$RUN_ID" ]; then
        mark_error "Failed to initialize SQLite run"
        return 2
    fi
    log_telemetry "INFO" "Started run_id=$RUN_ID db=$DB_PATH"

    # Step 1/7: Capability, namespace & RTNETLINK permission check.
    log_telemetry "STEP" "1/7 Capability, namespace & RTNETLINK permission check"
    detect_capabilities_and_ns
    if [ "$CAP_NET_ADMIN" -eq 1 ]; then
        record_gate_result "gate_cap_net_admin" 1 "CAP_NET_ADMIN active; RTNETLINK link state mutations permitted"
    else
        log_telemetry "GUIDE" "Resolution for RTNETLINK answers: Operation not permitted -> run with sudo/CAP_NET_ADMIN"
        record_gate_result "gate_cap_net_admin" 0 "CAP_NET_ADMIN missing (cap_net_admin=0)"
    fi

    save_diag_snapshot "network" "ip_addr" "$(ip -j addr)"
    save_diag_snapshot "network" "ip_route" "$(ip -j route)"
    if command -v nmcli > /dev/null; then
        save_diag_snapshot "network" "nm_devices" "$(nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status)"
        save_diag_snapshot "network" "nm_active_conns" "$(nmcli -t -f NAME,UUID,TYPE,DEVICE connection show --active)"
    fi
    if command -v dmesg > /dev/null; then
        _dmesg_out="$(dmesg -T | tail -n 300 || true)"
        save_diag_snapshot "kernel" "dmesg_tail" "$_dmesg_out"
    fi

    discover_wireless_ifaces
    log_telemetry "INFO" "primary=${PRIMARY_IF:-n/a} secondary=${SECONDARY_IF:-n/a} target_zone=$TARGET_ZONE"
    emit_iface_telemetry "$PRIMARY_IF"
    emit_iface_telemetry "$SECONDARY_IF"

    # Step 2/7: Quiesce secondary Wi-Fi interface and check primary link state.
    log_telemetry "STEP" "2/7 Dual Wi-Fi contention & primary link check"
    if [ -n "$SECONDARY_IF" ] && [ -d "/sys/class/net/$SECONDARY_IF" ]; then
        _sec_st="$(cat "/sys/class/net/$SECONDARY_IF/operstate")"
        if [ "$_sec_st" = "down" ]; then
            log_telemetry "SKIP" "Secondary '$SECONDARY_IF' already down"
            record_gate_result "gate_secondary_wifi_down" 1 "$SECONDARY_IF operstate=down (already)"
        else
            _pri_pre="unknown"
            [ -n "$PRIMARY_IF" ] && [ -d "/sys/class/net/$PRIMARY_IF" ] && _pri_pre="$(cat "/sys/class/net/$PRIMARY_IF/operstate")"
            prompt_step "Bring secondary '$SECONDARY_IF' down (primary '$PRIMARY_IF' operstate=$_pri_pre)"
            _rc=$?
            if [ "$_rc" -eq 0 ]; then
                run_tracked_action "quiesce_secondary_wifi" \
                    "ip link set dev '$SECONDARY_IF' down" \
                    "ip link set dev '$SECONDARY_IF' up"
            fi
            _sec_st2="$(cat "/sys/class/net/$SECONDARY_IF/operstate")"
            if [ "$_sec_st2" = "down" ]; then
                record_gate_result "gate_secondary_wifi_down" 1 "$SECONDARY_IF operstate=$_sec_st2"
            else
                record_gate_result "gate_secondary_wifi_down" 0 "$SECONDARY_IF operstate=$_sec_st2 (cap_net_admin=$CAP_NET_ADMIN)"
            fi
        fi
    else
        log_telemetry "SKIP" "No secondary wireless interface to quiesce"
    fi

    if [ -n "$PRIMARY_IF" ] && [ -d "/sys/class/net/$PRIMARY_IF" ]; then
        _pri_st="$(cat "/sys/class/net/$PRIMARY_IF/operstate")"
        if [ "$_pri_st" != "up" ]; then
            attempt_link_recovery "$PRIMARY_IF" || true
        fi
        _pri_st2="$(cat "/sys/class/net/$PRIMARY_IF/operstate")"
        if [ "$_pri_st2" = "up" ]; then
            record_gate_result "gate_primary_wifi_up" 1 "primary=$PRIMARY_IF operstate=$_pri_st2"
        else
            record_gate_result "gate_primary_wifi_up" 0 "primary=$PRIMARY_IF operstate=$_pri_st2"
        fi
    fi

    # Step 3/7: Disable Wi-Fi power save when supported.
    log_telemetry "STEP" "3/7 Wi-Fi power-save check"
    if [ -n "$PRIMARY_IF" ] && command -v iw > /dev/null; then
        _ps_cur="$(iw dev "$PRIMARY_IF" get power_save)"
        if printf '%s' "$_ps_cur" | grep -qi 'off'; then
            record_gate_result "gate_powersave_off" 1 "$_ps_cur (already off)"
        else
            prompt_step "Disable Wi-Fi power save on '$PRIMARY_IF' (current: $_ps_cur)"
            _rc=$?
            if [ "$_rc" -eq 0 ]; then
                run_tracked_action "disable_wifi_powersave" \
                    "iw dev '$PRIMARY_IF' set power_save off" \
                    "NONE"
            fi
            _ps_after="$(iw dev "$PRIMARY_IF" get power_save)"
            if printf '%s' "$_ps_after" | grep -qi 'off'; then
                record_gate_result "gate_powersave_off" 1 "$_ps_after"
            else
                record_gate_result "gate_powersave_off" 0 "$_ps_after"
            fi
        fi
    fi

    # Step 4/7: Set USB power/control='on' for rtl8xxxu USB devices.
    log_telemetry "STEP" "4/7 USB autosuspend check for rtl8xxxu devices"
    _usb_ctrls="$(python3 - <<'PYEOF'
import glob, os
found = []
for ctrl in sorted(glob.glob("/sys/bus/usb/devices/*/power/control")):
    dev_dir = os.path.dirname(os.path.dirname(ctrl))
    for sub in glob.glob(os.path.join(dev_dir, "*-*:*")):
        drv_link = os.path.join(sub, "driver")
        if os.path.islink(drv_link) and os.path.basename(os.path.realpath(drv_link)) == "rtl8xxxu":
            found.append(ctrl)
            break
print("\n".join(found))
PYEOF
)"
    if [ -n "$_usb_ctrls" ]; then
        while IFS= read -r _ctrl; do
            [ -z "$_ctrl" ] && continue
            _prev_ctrl="$(cat "$_ctrl")"
            if [ "$_prev_ctrl" = "on" ]; then
                record_gate_result "gate_usb_autosuspend:$_ctrl" 1 "$_ctrl=on (already)"
                continue
            fi
            prompt_step "Set USB power/control=on at $_ctrl (current: $_prev_ctrl)"
            _rc=$?
            if [ "$_rc" -eq 0 ]; then
                run_tracked_action "usb_autosuspend_off" \
                    "printf '%s\\n' on > '$_ctrl'" \
                    "printf '%s\\n' '$_prev_ctrl' > '$_ctrl'"
            fi
            _now_ctrl="$(cat "$_ctrl")"
            if [ "$_now_ctrl" = "on" ]; then
                record_gate_result "gate_usb_autosuspend:$_ctrl" 1 "$_ctrl=$_now_ctrl"
            else
                record_gate_result "gate_usb_autosuspend:$_ctrl" 0 "$_ctrl=$_now_ctrl"
            fi
        done <<< "$_usb_ctrls"
    fi

    # Step 5/7: Inspect /etc/resolv.conf attributes, immutable flag, and SELinux context.
    log_telemetry "STEP" "5/7 /etc/resolv.conf diagnostics and label/attribute check"
    _resolv_path="/etc/resolv.conf"
    if [ -e "$_resolv_path" ]; then
        _r_stat="$(stat -c 'mode=%a uid=%u gid=%g size=%s' "$_resolv_path")"
        _r_attr="n/a"
        command -v lsattr > /dev/null && _r_attr="$(lsattr "$_resolv_path")"
        _r_ctx="n/a"
        command -v ls > /dev/null && _r_ctx="$(ls -Z "$_resolv_path")"
        save_diag_snapshot "dns" "resolv_meta" "stat=$_r_stat | attr=$_r_attr | ctx=$_r_ctx"
        if getent hosts localhost > /dev/null; then
            record_gate_result "gate_dns_resolve" 1 "getent hosts localhost succeeded"
        else
            record_gate_result "gate_dns_resolve" 0 "getent hosts localhost failed"
        fi
    fi

    # Step 6/7: Align wireless interface zones cleanly across NM and firewalld.
    log_telemetry "STEP" "6/7 Firewall / NetworkManager zone alignment"
    if command -v firewall-cmd > /dev/null; then
        _zones_out="$(firewall-cmd --get-zones)"
        _zone_ok="$(printf '%s\n' "$_zones_out" | awk -v z="$TARGET_ZONE" '{for(i=1;i<=NF;i++) if($i==z) found=1} END{print found ? 1 : 0}')"
        if [ "$_zone_ok" -ne 1 ]; then
            mark_error "Target zone '$TARGET_ZONE' is not valid; available: $_zones_out"
            return 2
        fi
        for _wif in $PRIMARY_IF $SECONDARY_IF; do
            [ -z "$_wif" ] && continue
            apply_zone_safely "$_wif"
        done
    fi

    # Step 7/7: Bounded SELinux AVC telemetry and common path context check.
    log_telemetry "STEP" "7/7 SELinux AVC telemetry check"
    if command -v getenforce > /dev/null; then
        _se_mode="$(getenforce)"
        save_diag_snapshot "selinux" "mode" "$_se_mode"
        if [ "$_se_mode" != "Disabled" ]; then
            _avc_lines=""
            if command -v journalctl > /dev/null; then
                _avc_lines="$(journalctl -b _TRANSPORT=audit --since '30 minutes ago' --no-pager | grep 'type=AVC' | tail -n 200 || true)"
            fi
            _avc_count=0
            if [ -n "$_avc_lines" ]; then
                _avc_count="$(printf '%s\n' "$_avc_lines" | grep -c 'type=AVC' || true)"
            fi
            save_diag_snapshot "selinux" "avc_recent" "$_avc_lines"
            if [ "$_avc_count" -eq 0 ]; then
                record_gate_result "gate_selinux_avc" 1 "0 recent AVC entries in bounded telemetry"
            else
                record_gate_result "gate_selinux_avc" 0 "$_avc_count recent AVC entries (inspect with audit2why)"
            fi
        else
            record_gate_result "gate_selinux_avc" 1 "SELinux mode is Disabled"
        fi
    fi

    log_telemetry "INFO" "Completed run_id=$RUN_ID gate_fails=$GATE_FAILS"
    log_telemetry "INFO" "Unscriptable limits: physical RF/USB bus faults, firmware bugs, missing capabilities (RTNETLINK EPERM), and missing SELinux policy rules."
    if [ "$GATE_FAILS" -gt 0 ]; then
        SCRIPT_RC=2
    fi
    return "$SCRIPT_RC"
}

run_failover_mode() {
    _now="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    RUN_ID="$(run_db_op create_run "$_now" "$(uname -n)" "$(uname -r)" "wifi_triage_v21_failover")"
    if [ -z "$RUN_ID" ]; then
        mark_error "Failed to initialize SQLite run"
        return 2
    fi
    detect_capabilities_and_ns
    discover_wireless_ifaces
    emit_iface_telemetry "$PRIMARY_IF"
    emit_iface_telemetry "$SECONDARY_IF"
    perform_multi_nic_failover || true
    if [ "$GATE_FAILS" -gt 0 ]; then
        SCRIPT_RC=2
    fi
    return "$SCRIPT_RC"
}

run_failback_mode() {
    _now="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    RUN_ID="$(run_db_op create_run "$_now" "$(uname -n)" "$(uname -r)" "wifi_triage_v21_failback")"
    if [ -z "$RUN_ID" ]; then
        mark_error "Failed to initialize SQLite run"
        return 2
    fi
    detect_capabilities_and_ns
    discover_wireless_ifaces
    emit_iface_telemetry "$PRIMARY_IF"
    emit_iface_telemetry "$SECONDARY_IF"
    perform_multi_nic_failback || true
    if [ "$GATE_FAILS" -gt 0 ]; then
        SCRIPT_RC=2
    fi
    return "$SCRIPT_RC"
}

main() {
    SCRIPT_RC=0
    GATE_FAILS=0
    parse_cli_args "$@"
    if [ "$SCRIPT_RC" -ne 0 ]; then
        return "$SCRIPT_RC"
    fi
    if [ "$MODE" = "help" ]; then
        return 0
    fi
    check_base_prereqs
    if [ "$SCRIPT_RC" -ne 0 ]; then
        return "$SCRIPT_RC"
    fi
    check_net_prereqs
    if [ "$SCRIPT_RC" -ne 0 ]; then
        return "$SCRIPT_RC"
    fi

    case "$MODE" in
        status)
            show_status_mode
            return "$SCRIPT_RC"
            ;;
        rollback)
            run_rollback_mode
            return "$SCRIPT_RC"
            ;;
        failover)
            run_failover_mode
            return "$SCRIPT_RC"
            ;;
        failback)
            run_failback_mode
            return "$SCRIPT_RC"
            ;;
        walkthrough)
            run_walkthrough_mode
            return "$SCRIPT_RC"
            ;;
    esac
    return "$SCRIPT_RC"
}

main "$@"
# Natural fall-through to EOF; zero `exit` statements anywhere in this file.
