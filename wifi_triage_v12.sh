#!/usr/bin/env bash
# =============================================================================
# wifi_triage_v12.sh — verification / soak / persistence companion to v11.
# Shares v11's SQLite DB (same STATE_DIR, same schema; CREATE IF NOT EXISTS).
#
# Modes:
#   --verify  [--iface IF]                       functional health check (read-only)
#   --soak    <sec> [--iface IF]                 sustained monitor; rc=2 on any drop
#   --lock-primary <iface> [--secondary <iface>] NM autoconnect-priority + autoconnect=no
#   --status                                     same DB view as v11
#   --deep                                       force ausearch even if journal clean
#
# Verified Citations:
#   [NM-CLI]   https://networkmanager.dev/docs/api/latest/nmcli.html
#   [NM-WIFI]  https://networkmanager.dev/docs/api/latest/settings-wireless.html
#   [FWD]      https://firewalld.org/documentation/
#   [SELINUX]  https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/using_selinux/index
#   [USB-PM]   https://docs.kernel.org/driver-api/usb/power-management.html
#   [WIRELESS] https://wireless.docs.kernel.org/
#   [LDD3]     ISBN 978-0596005900
#   [TCPIP1]   ISBN 978-0321336316  (end-to-end verification vs. interface state)
#   [SQLITE]   ISBN 978-0596521189
#
# Rules: no `exit`, no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`,
#        no subprocess.run. SCRIPT_RC (0 ok / 2 fail) via return + fall-through.
# =============================================================================

STATE_DIR="${WIFI_TRIAGE_STATE_DIR:-$HOME/.local/state/wifi_triage_v11}"
DB_PATH="${WIFI_TRIAGE_DB_PATH:-$STATE_DIR/triage.sqlite3}"
MODE=""; RUN_ID=""; IFACE=""; SOAK_SEC=0; DEEP=0; SELF="$0"
LOCK_PRIMARY=""; LOCK_SECONDARY=""
SCRIPT_RC=0; GATE_FAILS=0

log_msg() { _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"; printf '[%s] [%s] %s\n' "$_ts" "$1" "${*:2}" >&2; }
die()     { log_msg "ERROR" "$*"; SCRIPT_RC=2; return 2; }
explain() { printf '\n--- %s ---\n' "$*" >&2; }

usage() {
    cat <<'USAGE'
Usage: wifi_triage_v12.sh <mode> [options]
  --verify                       Functional health check (read-only)
  --soak <sec>                   Sample every 10 s for <sec>; rc=2 on any drop
  --lock-primary <iface>         Persist primary iface via NM autoconnect-priority
  --secondary <iface>            With --lock-primary: set secondary autoconnect=no
  --status                       Same view as wifi_triage_v11.sh --status
  --iface <iface>                Override auto-detected primary for verify/soak
  --deep                         Force ausearch even when journalctl is clean
  --db-path <path>               Override SQLite path
  --help                         This text
Shares v11's SQLite DB so snapshots and gates coexist.
Exit / status flows via $SCRIPT_RC; the script never calls `exit`.
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help) usage; MODE="help"; return 0 ;;
            --verify) MODE="verify"; shift ;;
            --soak) [ "$#" -lt 2 ] && { die "--soak requires <seconds>"; return 2; }
                    MODE="soak"; SOAK_SEC="$2"; shift 2 ;;
            --lock-primary) [ "$#" -lt 2 ] && { die "--lock-primary requires <iface>"; return 2; }
                            MODE="lock"; LOCK_PRIMARY="$2"; shift 2 ;;
            --secondary) [ "$#" -lt 2 ] && { die "--secondary requires <iface>"; return 2; }
                         LOCK_SECONDARY="$2"; shift 2 ;;
            --status) MODE="status"; shift ;;
            --iface) [ "$#" -lt 2 ] && { die "--iface requires <iface>"; return 2; }
                     IFACE="$2"; shift 2 ;;
            --deep) DEEP=1; shift ;;
            --db-path) [ "$#" -lt 2 ] && { die "--db-path requires <path>"; return 2; }
                       DB_PATH="$2"; STATE_DIR="$(dirname "$DB_PATH")"; shift 2 ;;
            *) die "Unknown option: $1"; return 2 ;;
        esac
    done
    [ -z "$MODE" ] && { die "no mode given (try --verify / --soak / --lock-primary / --status / --help)"; return 2; }
    return 0
}

preflight() {
    for _c in python3 awk grep find date uname; do
        command -v "$_c" > /dev/null || { die "Missing: $_c"; return 2; }
    done
    mkdir -p "$STATE_DIR" || { die "Cannot create $STATE_DIR"; return 2; }
    return 0
}

sqlop() {
    python3 - "$DB_PATH" "$@" <<'PYEOF'
import json, os, sqlite3, sys
db, op = sys.argv[1], sys.argv[2]
os.makedirs(os.path.dirname(db), exist_ok=True)
conn = sqlite3.connect(db)
conn.execute("PRAGMA journal_mode=WAL"); conn.execute("PRAGMA foreign_keys=ON")
cur = conn.cursor()
cur.executescript("""
CREATE TABLE IF NOT EXISTS runs (run_id INTEGER PRIMARY KEY AUTOINCREMENT, started_at TEXT, hostname TEXT, kernel_release TEXT, notes TEXT);
CREATE TABLE IF NOT EXISTS snapshots (snap_id INTEGER PRIMARY KEY AUTOINCREMENT, run_id INTEGER, captured_at TEXT, category TEXT, item_key TEXT, payload_json TEXT);
CREATE TABLE IF NOT EXISTS actions (action_id INTEGER PRIMARY KEY AUTOINCREMENT, run_id INTEGER, step_name TEXT, command_str TEXT, exit_code INTEGER, rollback_cmd TEXT, rolled_back INTEGER DEFAULT 0, executed_at TEXT);
CREATE TABLE IF NOT EXISTS verifications (verify_id INTEGER PRIMARY KEY AUTOINCREMENT, run_id INTEGER, gate_name TEXT, passed INTEGER, details TEXT, checked_at TEXT);
CREATE TABLE IF NOT EXISTS run_results (run_id INTEGER PRIMARY KEY, finished_at TEXT, script_rc INTEGER, gate_fails INTEGER);
""")
try:
    if op == "create_run":
        cur.execute("INSERT INTO runs VALUES (NULL,?,?,?,?)", sys.argv[3:7]); conn.commit(); print(cur.lastrowid)
    elif op == "record_action":
        cur.execute("INSERT INTO actions VALUES (NULL,?,?,?,?,?,0,?)", (int(sys.argv[3]), sys.argv[4], sys.argv[5], int(sys.argv[6]), sys.argv[7], sys.argv[8])); conn.commit()
    elif op == "record_verification":
        cur.execute("INSERT INTO verifications VALUES (NULL,?,?,?,?,?)", (int(sys.argv[3]), sys.argv[4], int(sys.argv[5]), sys.argv[6], sys.argv[7])); conn.commit()
    elif op == "mark_run_result":
        cur.execute("INSERT OR REPLACE INTO run_results VALUES (?,?,?,?)", (int(sys.argv[3]), sys.argv[4], int(sys.argv[5]), int(sys.argv[6]))); conn.commit()
    elif op == "status":
        print("=== RUNS (with outcome) ===")
        q = ("SELECT r.run_id, r.started_at, COALESCE(rr.script_rc,-1), COALESCE(rr.gate_fails,-1) "
             "FROM runs r LEFT JOIN run_results rr ON r.run_id=rr.run_id ORDER BY r.run_id DESC LIMIT 10")
        for r in cur.execute(q): print(f"run={r[0]} ts={r[1]} rc={r[2]} gate_fails={r[3]}")
        print("=== RECENT GATES ===")
        for r in cur.execute("SELECT verify_id,run_id,gate_name,passed,details FROM verifications ORDER BY verify_id DESC LIMIT 25"):
            print(" | ".join(str(x) for x in r))
    else: sys.exit(2)
except Exception as exc:
    print(f"SQLOP_ERROR: {exc}", file=sys.stderr); sys.exit(2)
finally: conn.close()
PYEOF
}

record_gate() {
    _gate="$1"; _passed="$2"; _details="$3"
    sqlop record_verification "$RUN_ID" "$_gate" "$_passed" "$_details" "$(date '+%Y-%m-%dT%H:%M:%S%z')"
    if [ "$_passed" -eq 1 ]; then log_msg "GATE:PASS" "$_gate — $_details"
    else log_msg "GATE:FAIL" "$_gate — $_details"; GATE_FAILS=$((GATE_FAILS+1)); fi
}
exec_action() {
    _step="$1"; _cmd="$2"; _rb="$3"
    log_msg "EXEC" "[$_step] $_cmd"
    bash -c "$_cmd"; _rc=$?
    sqlop record_action "$RUN_ID" "$_step" "$_cmd" "$_rc" "$_rb" "$(date '+%Y-%m-%dT%H:%M:%S%z')"
    return "$_rc"
}
confirm_step() {
    _p="$1"
    ( : > /dev/tty ) 2>&1 || { log_msg "SKIP" "no /dev/tty"; return 2; }
    printf '%s [y/N]: ' "$_p" > /dev/tty
    _a=""; IFS= read -r _a < /dev/tty || return 2
    case "$_a" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

pick_iface() {
    [ -n "$IFACE" ] && { printf '%s' "$IFACE"; return 0; }
    python3 - <<'PYEOF'
import glob, os
ifs = sorted(os.path.basename(os.path.dirname(p)) for p in glob.glob("/sys/class/net/*/wireless"))
print(ifs[0] if ifs else "")
PYEOF
}

gateway_of() {
    ip route show default 2>&1 | awk '$1=="default" && $2=="via" {print $3; exit}'
}

# ---------------------------------------------------------------- --verify ----
avc_scan_journal() {
    _mins="$1"
    command -v journalctl > /dev/null || return 0
    journalctl -b _TRANSPORT=audit --since "${_mins} min ago" --no-pager 2>&1 | grep -c 'type=AVC' || true
}

do_verify() {
    RUN_ID="$(sqlop create_run "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$(uname -n)" "$(uname -r)" "v12-verify")"
    _if="$(pick_iface)"
    [ -z "$_if" ] && { die "no wireless iface detected"; return 2; }
    explain "v12 --verify on $_if"

    # 1. default route present
    _gw="$(gateway_of)"
    if [ -n "$_gw" ]; then record_gate "v12_gate_route" 1 "default via $_gw"
    else record_gate "v12_gate_route" 0 "no default route"; fi

    # 2. gateway ICMP (3 probes, 2 s timeout)
    if [ -n "$_gw" ] && command -v ping > /dev/null; then
        ping -c 3 -W 2 "$_gw" > /dev/null
        _prc=$?
        [ "$_prc" -eq 0 ] && record_gate "v12_gate_ping" 1 "3/3 to $_gw" \
                          || record_gate "v12_gate_ping" 0 "ping rc=$_prc to $_gw"
    else
        record_gate "v12_gate_ping" 0 "ping unavailable or no gateway"
    fi

    # 3. iw link reports Connected-to
    if command -v iw > /dev/null; then
        _lnk="$(iw dev "$_if" link 2>&1)"
        if printf '%s' "$_lnk" | grep -qi 'Connected to'; then
            _ssid="$(printf '%s\n' "$_lnk" | awk -F'SSID: ' '/SSID:/{print $2; exit}')"
            _sig="$(printf '%s\n' "$_lnk" | awk -F'signal: ' '/signal:/{print $2; exit}')"
            record_gate "v12_gate_link" 1 "$_if connected ssid=${_ssid:-?} signal=${_sig:-?}"
        else
            record_gate "v12_gate_link" 0 "$_if not connected (iw link empty/unassociated)"
        fi
    fi

    # 4. journal scan last 10 min for handshake/deauth/driver faults
    if command -v journalctl > /dev/null; then
        _j="$(journalctl -b -k --since '10 min ago' --no-pager 2>&1 | \
              grep -iE 'deauth|disassoc|4WAY_HANDSHAKE|b43.*firmware|rtl8xxxu.*reset|-71' | tail -n 50)"
        if [ -z "$_j" ]; then record_gate "v12_gate_kernel_10min" 1 "no deauth/disassoc/-71 in last 10 min"
        else
            _n="$(printf '%s\n' "$_j" | grep -c '' || true)"
            record_gate "v12_gate_kernel_10min" 0 "$_n kernel fault lines in last 10 min (see: journalctl -b -k --since '10 min ago')"
        fi
    fi

    # 5. ausearch: only if --deep, or journal showed >0 AVCs
    if command -v ausearch > /dev/null && command -v timeout > /dev/null; then
        _jc="$(avc_scan_journal 10)"
        if [ "$DEEP" -eq 1 ] || [ "${_jc:-0}" -gt 0 ]; then
            log_msg "INFO" "ausearch run (deep=$DEEP, journal_avc=$_jc)"
            _au="$(timeout 5 ausearch -m AVC -ts today 2>&1)"
            [ "$?" -eq 124 ] && log_msg "WARN" "ausearch timeout (non-fatal)"
            _ac="$(printf '%s\n' "$_au" | grep -c 'type=AVC' || true)"
            [ "$_ac" -eq 0 ] && record_gate "v12_gate_avc_deep" 1 "0 today"
            [ "$_ac" -gt 0 ] && record_gate "v12_gate_avc_deep" 0 "$_ac today (audit2why)"
        else
            log_msg "SKIP" "ausearch skipped (journal clean; use --deep to force)"
        fi
    fi

    [ "$GATE_FAILS" -gt 0 ] && SCRIPT_RC=2
    sqlop mark_run_result "$RUN_ID" "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$SCRIPT_RC" "$GATE_FAILS"
    log_msg "INFO" "verify done run=$RUN_ID rc=$SCRIPT_RC gate_fails=$GATE_FAILS"
    return "$SCRIPT_RC"
}

# ----------------------------------------------------------------- --soak -----
do_soak() {
    [ "$SOAK_SEC" -ge 10 ] || { die "--soak requires >= 10 s"; return 2; }
    RUN_ID="$(sqlop create_run "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$(uname -n)" "$(uname -r)" "v12-soak-${SOAK_SEC}s")"
    _if="$(pick_iface)"
    [ -z "$_if" ] && { die "no wireless iface detected"; return 2; }
    _gw="$(gateway_of)"
    [ -z "$_gw" ] && { die "no default gateway; cannot soak"; return 2; }
    explain "v12 --soak ${SOAK_SEC}s on $_if (gw=$_gw), sampling every 10 s"

    _t0="$(date +%s)"
    _tend=$((_t0 + SOAK_SEC))
    _drops=0; _samples=0; _last_bssid=""; _last_state=""
    while :; do
        _now="$(date +%s)"
        [ "$_now" -ge "$_tend" ] && break
        _samples=$((_samples + 1))
        _st="$(cat "/sys/class/net/$_if/operstate" 2>&1)"
        _bssid=""
        command -v iw > /dev/null && _bssid="$(iw dev "$_if" link 2>&1 | awk '/Connected to/{print $3; exit}')"
        _ping_ok=0
        command -v ping > /dev/null && ping -c 1 -W 1 "$_gw" > /dev/null && _ping_ok=1
        _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
        if [ "$_st" != "$_last_state" ] || [ "$_bssid" != "$_last_bssid" ] || [ "$_ping_ok" -eq 0 ]; then
            printf '%s [SOAK] sample=%d state=%s bssid=%s ping=%d\n' "$_ts" "$_samples" "$_st" "${_bssid:-none}" "$_ping_ok" >&2
        fi
        if [ "$_st" != "up" ] || [ "$_ping_ok" -eq 0 ]; then
            _drops=$((_drops + 1))
            log_msg "DROP" "sample=$_samples state=$_st bssid=${_bssid:-none} ping=$_ping_ok"
        fi
        _last_state="$_st"; _last_bssid="$_bssid"
        sleep 10
    done

    if [ "$_drops" -eq 0 ]; then
        record_gate "v12_gate_soak" 1 "${SOAK_SEC}s, $_samples samples, 0 drops"
    else
        record_gate "v12_gate_soak" 0 "${SOAK_SEC}s, $_samples samples, $_drops drops"
    fi
    [ "$GATE_FAILS" -gt 0 ] && SCRIPT_RC=2
    sqlop mark_run_result "$RUN_ID" "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$SCRIPT_RC" "$GATE_FAILS"
    log_msg "INFO" "soak done run=$RUN_ID rc=$SCRIPT_RC drops=$_drops/$_samples"
    return "$SCRIPT_RC"
}

# ---------------------------------------------------------- --lock-primary ---
find_conn() {
    command -v nmcli > /dev/null || return 0
    nmcli -t -f NAME,DEVICE connection show --active 2>&1 \
      | awk -F':' -v d="$1" '{gsub(/\\\\:/,":",$1); if($2==d) print $1; exit}'
}

do_lock() {
    command -v nmcli > /dev/null || { die "nmcli not present; cannot lock"; return 2; }
    [ -d "/sys/class/net/$LOCK_PRIMARY" ] || { die "no such iface: $LOCK_PRIMARY"; return 2; }
    _pc="$(find_conn "$LOCK_PRIMARY")"
    [ -z "$_pc" ] && { die "$LOCK_PRIMARY not NM-managed (no active connection); cannot lock"; return 2; }

    RUN_ID="$(sqlop create_run "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$(uname -n)" "$(uname -r)" "v12-lock-primary")"
    explain "v12 --lock-primary $LOCK_PRIMARY (conn=$_pc)"

    _old_pri="$(nmcli -g connection.autoconnect-priority connection show "$_pc" 2>&1)"
    _old_ac="$(nmcli -g connection.autoconnect connection show "$_pc" 2>&1)"
    log_msg "INFO" "primary conn=$_pc autoconnect=$_old_ac priority=$_old_pri"
    confirm_step "Set $_pc autoconnect=yes autoconnect-priority=10 (was ac=$_old_ac pri=$_old_pri)"
    [ "$?" -eq 0 ] && exec_action "lock_primary:$_pc" \
        "nmcli connection modify '$_pc' connection.autoconnect yes connection.autoconnect-priority 10" \
        "nmcli connection modify '$_pc' connection.autoconnect '$_old_ac' connection.autoconnect-priority '$_old_pri'"

    if [ -n "$LOCK_SECONDARY" ] && [ -d "/sys/class/net/$LOCK_SECONDARY" ]; then
        _sc="$(find_conn "$LOCK_SECONDARY")"
        if [ -z "$_sc" ]; then
            log_msg "WARN" "$LOCK_SECONDARY not NM-managed; cannot set autoconnect=no on a profile"
        else
            _s_old="$(nmcli -g connection.autoconnect connection show "$_sc" 2>&1)"
            confirm_step "Set $_sc autoconnect=no (was $_s_old)"
            [ "$?" -eq 0 ] && exec_action "lock_secondary:$_sc" \
                "nmcli connection modify '$_sc' connection.autoconnect no" \
                "nmcli connection modify '$_sc' connection.autoconnect '$_s_old'"
        fi
    fi

    _now_pri="$(nmcli -g connection.autoconnect-priority connection show "$_pc" 2>&1)"
    if [ "$_now_pri" = "10" ]; then record_gate "v12_gate_lock_primary" 1 "$_pc priority=10"
    else record_gate "v12_gate_lock_primary" 0 "$_pc priority=$_now_pri (expected 10)"; fi

    [ "$GATE_FAILS" -gt 0 ] && SCRIPT_RC=2
    sqlop mark_run_result "$RUN_ID" "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$SCRIPT_RC" "$GATE_FAILS"
    log_msg "INFO" "lock done run=$RUN_ID rc=$SCRIPT_RC"
    return "$SCRIPT_RC"
}

# ------------------------------------------------------------------- main -----
main() {
    SCRIPT_RC=0; GATE_FAILS=0
    parse_args "$@" || return "$SCRIPT_RC"
    [ "$MODE" = "help" ] && { usage; return 0; }
    preflight || return "$SCRIPT_RC"
    case "$MODE" in
        status) sqlop status;       return "$SCRIPT_RC" ;;
        verify) do_verify;          return "$SCRIPT_RC" ;;
        soak)   do_soak;            return "$SCRIPT_RC" ;;
        lock)   do_lock;            return "$SCRIPT_RC" ;;
    esac
    return "$SCRIPT_RC"
}

main "$@"
# EOF — no `exit`; main's status is $SCRIPT_RC
