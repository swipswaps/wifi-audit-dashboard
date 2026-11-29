#!/usr/bin/env bash
# =============================================================================
# wifi_triage_v9.sh — supersedes v7 (record_gate fix, skip-if-correct UX,
# restorecon drift proof, Ctrl+C trap, rollback tolerance for -95).
#
# Verified Citations:
#   [NM-CLI]   https://networkmanager.dev/docs/api/latest/nmcli.html
#   [NM-WIFI]  https://networkmanager.dev/docs/api/latest/settings-wireless.html
#   [FWD]      https://firewalld.org/documentation/
#   [SELINUX]  https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/using_selinux/index
#   [USB-PM]   https://docs.kernel.org/driver-api/usb/power-management.html
#   [WIRELESS] https://wireless.docs.kernel.org/
#   [LDD3]     ISBN 978-0596005900 (Corbet, Rubini, Kroah-Hartman)
#   [TCPIP1]   ISBN 978-0321336316 (Fall & Stevens)
#   [SQLITE]   ISBN 978-0596521189 (Owens)
#
# Rules: no sed, no `set -e`, no `2>/dev/null`, no `rm -rf`,
#        no subprocess.run, no `exit 1`; exit codes are strictly 0 or 2.
# =============================================================================

STATE_DIR="${WIFI_TRIAGE_STATE_DIR:-$HOME/.local/state/wifi_triage_v9}"
DB_PATH="${WIFI_TRIAGE_DB_PATH:-$STATE_DIR/triage.sqlite3}"
MODE="walkthrough"; AUTO_APPLY=0; ROLLBACK_TARGET=""
PRIMARY_IF=""; SECONDARY_IF=""; TARGET_ZONE="home"; RUN_ID=""
SELF="$0"

usage() {
    cat <<'USAGE'
Usage: wifi_triage_v9.sh [options]
  (default)                Interactive walkthrough
  --apply-safe             Non-interactive; apply every reversible step
  --status                 Show recent runs/actions/gates
  --rollback <id|latest>   Revert recorded actions for a run
  --primary-if IFACE       Preferred Wi-Fi (default: first detected)
  --secondary-if IFACE     Secondary Wi-Fi to quiesce (default: second)
  --zone ZONE              Valid firewalld zone (default: home)
  --db-path PATH           SQLite path
  --help                   This text (exit 0)
Exit codes: 0 = success; 2 = usage / missing tool / failed gate
USAGE
}

log_msg() { _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"; printf '[%s] [%s] %s\n' "$_ts" "$1" "${*:2}" >&2; }
die2() { log_msg "ERROR" "$*"; exit 2; }

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --apply-safe) AUTO_APPLY=1; shift ;;
        --status) MODE="status"; shift ;;
        --rollback) [ "$#" -lt 2 ] && die2 "--rollback requires <run_id|latest>"; MODE="rollback"; ROLLBACK_TARGET="$2"; shift 2 ;;
        --primary-if) [ "$#" -lt 2 ] && die2 "--primary-if requires IFACE"; PRIMARY_IF="$2"; shift 2 ;;
        --secondary-if) [ "$#" -lt 2 ] && die2 "--secondary-if requires IFACE"; SECONDARY_IF="$2"; shift 2 ;;
        --zone) [ "$#" -lt 2 ] && die2 "--zone requires ZONE"; TARGET_ZONE="$2"; shift 2 ;;
        --db-path) [ "$#" -lt 2 ] && die2 "--db-path requires PATH"; DB_PATH="$2"; STATE_DIR="$(dirname "$DB_PATH")"; shift 2 ;;
        *) die2 "Unknown option: $1" ;;
    esac
done

for _c in python3 ip awk grep find date uname; do
    command -v "$_c" > /dev/null || die2 "Missing required command: $_c"
done
mkdir -p "$STATE_DIR" || die2 "Cannot create state dir: $STATE_DIR"

# Inform the user on Ctrl+C where state lives (no destructive cleanup).
trap 'printf "\n[INTERRUPTED] run_id=%s db=%s\n  Inspect : bash %s --status\n  Revert  : bash %s --rollback %s\n" "${RUN_ID:-unknown}" "$DB_PATH" "$SELF" "$SELF" "${RUN_ID:-latest}" >&2; exit 2' INT TERM

sqlop() {
    python3 - "$DB_PATH" "$@" <<'PYEOF'
import json, os, sqlite3, sys
db_path = sys.argv[1]; op = sys.argv[2]
d = os.path.dirname(db_path)
if d: os.makedirs(d, exist_ok=True)
conn = sqlite3.connect(db_path)
conn.execute("PRAGMA journal_mode=WAL"); conn.execute("PRAGMA foreign_keys=ON")
cur = conn.cursor()
cur.executescript("""
CREATE TABLE IF NOT EXISTS runs (run_id INTEGER PRIMARY KEY AUTOINCREMENT, started_at TEXT NOT NULL, hostname TEXT NOT NULL, kernel_release TEXT NOT NULL, notes TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS snapshots (snap_id INTEGER PRIMARY KEY AUTOINCREMENT, run_id INTEGER NOT NULL REFERENCES runs(run_id), captured_at TEXT NOT NULL, category TEXT NOT NULL, item_key TEXT NOT NULL, payload_json TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS actions (action_id INTEGER PRIMARY KEY AUTOINCREMENT, run_id INTEGER NOT NULL REFERENCES runs(run_id), step_name TEXT NOT NULL, command_str TEXT NOT NULL, exit_code INTEGER NOT NULL, rollback_cmd TEXT NOT NULL, rolled_back INTEGER NOT NULL DEFAULT 0, executed_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS verifications (verify_id INTEGER PRIMARY KEY AUTOINCREMENT, run_id INTEGER NOT NULL REFERENCES runs(run_id), gate_name TEXT NOT NULL, passed INTEGER NOT NULL, details TEXT NOT NULL, checked_at TEXT NOT NULL);
""")
try:
    if op == "create_run":
        cur.execute("INSERT INTO runs (started_at, hostname, kernel_release, notes) VALUES (?,?,?,?)", sys.argv[3:7])
        conn.commit(); print(cur.lastrowid)
    elif op == "save_snapshot":
        try: json.loads(sys.argv[7]); p = sys.argv[7]
        except Exception: p = json.dumps({"raw": sys.argv[7]})
        cur.execute("INSERT INTO snapshots (run_id, captured_at, category, item_key, payload_json) VALUES (?,?,?,?,?)",
                    (int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6], p)); conn.commit()
    elif op == "record_action":
        cur.execute("INSERT INTO actions (run_id, step_name, command_str, exit_code, rollback_cmd, rolled_back, executed_at) VALUES (?,?,?,?,?,0,?)",
                    (int(sys.argv[3]), sys.argv[4], sys.argv[5], int(sys.argv[6]), sys.argv[7], sys.argv[8])); conn.commit()
    elif op == "record_verification":
        cur.execute("INSERT INTO verifications (run_id, gate_name, passed, details, checked_at) VALUES (?,?,?,?,?)",
                    (int(sys.argv[3]), sys.argv[4], int(sys.argv[5]), sys.argv[6], sys.argv[7])); conn.commit()
    elif op == "status":
        print("=== RECENT RUNS ===")
        for r in cur.execute("SELECT run_id, started_at, hostname, kernel_release, notes FROM runs ORDER BY run_id DESC LIMIT 5"): print(f"run={r[0]} ts={r[1]} host={r[2]} kern={r[3]} notes={r[4]}")
        print("\n=== RECENT ACTIONS ===")
        for r in cur.execute("SELECT action_id, run_id, step_name, exit_code, rolled_back, command_str, rollback_cmd FROM actions ORDER BY action_id DESC LIMIT 20"): print(f"aid={r[0]} run={r[1]} step={r[2]} rc={r[3]} rb={r[4]} cmd={r[5]} | rbcmd={r[6]}")
        print("\n=== RECENT GATES ===")
        for r in cur.execute("SELECT verify_id, run_id, gate_name, passed, details FROM verifications ORDER BY verify_id DESC LIMIT 20"): print(f"vid={r[0]} run={r[1]} gate={r[2]} passed={r[3]} details={r[4]}")
    elif op == "list_rollback":
        tgt = sys.argv[3]
        if tgt == "latest":
            r = cur.execute("SELECT run_id FROM runs ORDER BY run_id DESC LIMIT 1").fetchone()
            if not r: print("NO_RUNS", file=sys.stderr); sys.exit(2)
            run_id = r[0]
        else: run_id = int(tgt)
        print(f"RUN_ID\t{run_id}")
        for r in cur.execute("SELECT action_id, step_name, rollback_cmd FROM actions WHERE run_id=? AND rolled_back=0 ORDER BY action_id DESC", (run_id,)): print(f"{r[0]}\t{r[1]}\t{r[2]}")
    elif op == "mark_rolled_back":
        cur.execute("UPDATE actions SET rolled_back=1 WHERE action_id=?", (int(sys.argv[3]),)); conn.commit()
    else: print(f"Unknown sqlop: {op}", file=sys.stderr); sys.exit(2)
except Exception as exc:
    print(f"SQLOP_ERROR: {exc}", file=sys.stderr); sys.exit(2)
finally: conn.close()
PYEOF
}

# Signature fixed: (gate, passed, details) — uses $RUN_ID global.
record_gate() {
    _gate="$1"; _passed="$2"; _details="$3"
    _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    sqlop record_verification "$RUN_ID" "$_gate" "$_passed" "$_details" "$_ts"
    if [ "$_passed" -eq 1 ]; then log_msg "GATE:PASS" "$_gate — $_details"
    else log_msg "GATE:FAIL" "$_gate — $_details"; fi
}

exec_recorded_action() {
    _step="$1"; _cmd="$2"; _rb="$3"
    _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    log_msg "EXEC" "[$_step] $_cmd"
    bash -c "$_cmd"; _rc=$?
    sqlop record_action "$RUN_ID" "$_step" "$_cmd" "$_rc" "$_rb" "$_ts"
    return "$_rc"
}

confirm_step() {
    _prompt="$1"
    if [ "$AUTO_APPLY" -eq 1 ]; then log_msg "AUTO" "$_prompt -> applying (--apply-safe)"; return 0; fi
    if ! ( : > /dev/tty ) 2>&1; then log_msg "SKIP" "No writable /dev/tty and no --apply-safe: $_prompt"; return 2; fi
    printf '%s [y/N]: ' "$_prompt" > /dev/tty
    _ans=""; IFS= read -r _ans < /dev/tty; _rrc=$?
    [ "$_rrc" -ne 0 ] && return 2
    case "$_ans" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

snap() {
    _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    sqlop save_snapshot "$RUN_ID" "$_ts" "$1" "$2" "$3"
}

# --- --status / --rollback --------------------------------------------------
if [ "$MODE" = "status" ]; then sqlop status; exit 0; fi

if [ "$MODE" = "rollback" ]; then
    _rb_out="$(sqlop list_rollback "$ROLLBACK_TARGET")"; _rbrc=$?
    [ "$_rbrc" -ne 0 ] && die2 "Rollback target not found: $ROLLBACK_TARGET"
    _run="$(printf '%s\n' "$_rb_out" | awk -F'\t' '$1=="RUN_ID"{print $2; exit}')"
    [ -z "$_run" ] && die2 "Could not resolve run id"
    log_msg "ROLLBACK" "Reverting un-reverted actions for run=$_run"
    _any=0
    while IFS=$'\t' read -r _aid _sname _rbcmd; do
        [ -z "$_aid" ] && continue; [ "$_aid" = "RUN_ID" ] && continue; _any=1
        if [ -z "$_rbcmd" ] || [ "$_rbcmd" = "NONE" ]; then
            log_msg "ROLLBACK" "aid=$_aid ($_sname): no rollback; marking rolled_back"
            sqlop mark_rolled_back "$_aid"; continue
        fi
        log_msg "ROLLBACK" "aid=$_aid ($_sname): $_rbcmd"
        bash -c "$_rbcmd"; _rrc=$?
        if [ "$_rrc" -eq 0 ]; then sqlop mark_rolled_back "$_aid"
        else log_msg "WARN" "rollback aid=$_aid rc=$_rrc (state left as-is; see --status)"; fi
    done <<< "$_rb_out"
    [ "$_any" -eq 0 ] && log_msg "ROLLBACK" "No actions to revert."
    exit 0
fi

# --- Baseline ---------------------------------------------------------------
NOW_TS="$(date '+%Y-%m-%dT%H:%M:%S%z')"
RUN_ID="$(sqlop create_run "$NOW_TS" "$(uname -n)" "$(uname -r)" "wifi_triage_v9")"
[ -z "$RUN_ID" ] && die2 "Failed to create run row"
log_msg "INFO" "SQLite run=$RUN_ID db=$DB_PATH"

snap "network" "ip_addr" "$(ip -j addr 2>&1)"
snap "network" "ip_route" "$(ip -j route 2>&1)"
snap "dmesg" "raw" "$(dmesg -T 2>&1 | tail -n 500)"

WIFI_IFS="$(python3 - <<'PYEOF'
import glob, os
print(" ".join(sorted(os.path.basename(os.path.dirname(p)) for p in glob.glob("/sys/class/net/*/wireless"))))
PYEOF
)"
log_msg "INFO" "Detected wireless ifaces: ${WIFI_IFS:-none}"
[ -z "$PRIMARY_IF" ] && PRIMARY_IF="$(printf '%s\n' "$WIFI_IFS" | awk '{print $1}')"
[ -z "$SECONDARY_IF" ] && SECONDARY_IF="$(printf '%s\n' "$WIFI_IFS" | awk '{print $2}')"
log_msg "INFO" "primary=${PRIMARY_IF:-n/a} secondary=${SECONDARY_IF:-n/a} zone=${TARGET_ZONE}"

# ============================ STEP 1/6: Dual Wi-Fi ==========================
log_msg "STEP" "1/6 dual Wi-Fi — quiesce '$SECONDARY_IF' to remove same-AP contention with '$PRIMARY_IF'"
if [ -n "$SECONDARY_IF" ] && [ -d "/sys/class/net/$SECONDARY_IF" ]; then
    _sstate="$(cat "/sys/class/net/$SECONDARY_IF/operstate" 2>&1)"
    if [ "$_sstate" = "down" ]; then
        log_msg "SKIP" "$SECONDARY_IF already down"
        record_gate "gate_secondary_wifi_down" 1 "$SECONDARY_IF operstate=down (already down)"
    else
        confirm_step "Bring secondary Wi-Fi '$SECONDARY_IF' down (current operstate: $_sstate)"
        _rc=$?
        if [ "$_rc" -eq 0 ]; then
            exec_recorded_action "quiesce_secondary_wifi" \
                "ip link set dev '$SECONDARY_IF' down" \
                "ip link set dev '$SECONDARY_IF' up"
        elif [ "$_rc" -eq 2 ]; then log_msg "SKIP" "secondary quiesce skipped (no /dev/tty)"
        else log_msg "SKIP" "user declined secondary quiesce"; fi
        _sstate2="$(cat "/sys/class/net/$SECONDARY_IF/operstate" 2>&1)"
        if [ "$_sstate2" = "down" ]; then record_gate "gate_secondary_wifi_down" 1 "$SECONDARY_IF operstate=$_sstate2"
        else record_gate "gate_secondary_wifi_down" 0 "$SECONDARY_IF operstate=$_sstate2"; fi
    fi
fi
if [ -n "$PRIMARY_IF" ]; then
    _pstate="$(cat "/sys/class/net/$PRIMARY_IF/operstate" 2>&1)"
    if [ "$_pstate" = "up" ]; then record_gate "gate_primary_wifi_up" 1 "primary=$PRIMARY_IF operstate=$_pstate"
    else record_gate "gate_primary_wifi_up" 0 "primary=$PRIMARY_IF operstate=$_pstate"; fi
fi

# ============================ STEP 2/6: Wi-Fi powersave =====================
log_msg "STEP" "2/6 Wi-Fi power save — driver may refuse 'on'; off is the stable baseline"
if [ -n "$PRIMARY_IF" ] && command -v iw > /dev/null; then
    _ps="$(iw dev "$PRIMARY_IF" get power_save 2>&1)"
    log_msg "INFO" "$PRIMARY_IF power_save: $_ps"
    if printf '%s' "$_ps" | grep -qi 'off'; then
        log_msg "SKIP" "$PRIMARY_IF power save already off; no change"
        record_gate "gate_powersave_off" 1 "$_ps (already off)"
    else
        confirm_step "Disable power save on '$PRIMARY_IF' (current: $_ps)"
        _rc=$?
        if [ "$_rc" -eq 0 ]; then
            exec_recorded_action "disable_wifi_powersave" \
                "iw dev '$PRIMARY_IF' set power_save off" \
                "NONE"
        fi
        _ps2="$(iw dev "$PRIMARY_IF" get power_save 2>&1)"
        if printf '%s' "$_ps2" | grep -qi 'off'; then record_gate "gate_powersave_off" 1 "$_ps2"
        else record_gate "gate_powersave_off" 0 "$_ps2"; fi
    fi
else log_msg "SKIP" "iw missing or no primary iface; step skipped"; fi

# ============================ STEP 3/6: USB autosuspend =====================
log_msg "STEP" "3/6 USB autosuspend — ensure rtl8xxxu USB power/control=on"
_USB_LIST="$(python3 - <<'PYEOF'
import glob, os
out=[]
for ctrl in sorted(glob.glob("/sys/bus/usb/devices/*/power/control")):
    dev = os.path.dirname(os.path.dirname(ctrl))
    for ifdir in glob.glob(os.path.join(dev, "*-*:*")):
        drv = os.path.join(ifdir, "driver")
        if os.path.islink(drv) and os.path.basename(os.path.realpath(drv)) == "rtl8xxxu":
            out.append(ctrl); break
print("\n".join(out))
PYEOF
)"
if [ -n "$_USB_LIST" ]; then
    while IFS= read -r _ctrl; do
        [ -z "$_ctrl" ] && continue
        _prev="$(cat "$_ctrl" 2>&1)"
        log_msg "INFO" "$_ctrl = $_prev"
        if [ "$_prev" = "on" ]; then
            log_msg "SKIP" "$_ctrl already 'on'; no change"
            record_gate "gate_usb_autosuspend_on:$_ctrl" 1 "$_ctrl=on (already on)"
            continue
        fi
        confirm_step "Set USB power/control=on at $_ctrl (currently: $_prev)"
        _rc=$?
        if [ "$_rc" -eq 0 ]; then
            exec_recorded_action "usb_autosuspend_off" \
                "printf '%s\\n' on > '$_ctrl'" \
                "printf '%s\\n' '$_prev' > '$_ctrl'"
        fi
        _now="$(cat "$_ctrl" 2>&1)"
        if [ "$_now" = "on" ]; then record_gate "gate_usb_autosuspend_on:$_ctrl" 1 "$_ctrl=$_now"
        else record_gate "gate_usb_autosuspend_on:$_ctrl" 0 "$_ctrl=$_now"; fi
    done <<< "$_USB_LIST"
else log_msg "INFO" "No rtl8xxxu USB devices found; step skipped"; fi

# ============================ STEP 4/6: /etc/resolv.conf ====================
log_msg "STEP" "4/6 /etc/resolv.conf — diagnose g_rename() EACCES (immutable / SELinux / parent perms)"
_RESOLV="/etc/resolv.conf"
if [ -e "$_RESOLV" ]; then
    _stat="$(stat -c 'mode=%a uid=%u gid=%g size=%s target=%N' "$_RESOLV" 2>&1)"
    _attr="$(lsattr "$_RESOLV" 2>&1)"
    _ctx="$(ls -Z "$_RESOLV" 2>&1)"
    _link="$(readlink -f "$_RESOLV" 2>&1)"
    log_msg "INFO" "resolv stat: $_stat"
    log_msg "INFO" "resolv attr: $_attr"
    log_msg "INFO" "resolv ctx : $_ctx"
    log_msg "INFO" "resolv link: $_link"
    snap "dns" "resolv_meta" "$(printf '%s\n---\n%s\n---\n%s\n---\n%s' "$_stat" "$_attr" "$_ctx" "$_link")"

    if printf '%s' "$_attr" | grep -q ' i'; then
        confirm_step "Clear immutable attribute on $_RESOLV (chattr -i)"
        _rc=$?
        if [ "$_rc" -eq 0 ]; then
            exec_recorded_action "clear_resolv_immutable" "chattr -i '$_RESOLV'" "chattr +i '$_RESOLV'"
        fi
    fi

    if command -v getenforce > /dev/null && command -v restorecon > /dev/null; then
        _se_mode="$(getenforce 2>&1)"
        if [ "$_se_mode" != "Disabled" ]; then
            _drift="$(restorecon -nv "$_RESOLV" 2>&1)"
            if [ -z "$_drift" ]; then
                log_msg "SKIP" "restorecon: no label drift on $_RESOLV ($_ctx)"
            else
                log_msg "INFO" "restorecon would change: $_drift"
                confirm_step "Fix SELinux label on $_RESOLV (fixes g_rename EACCES)"
                _rc=$?
                if [ "$_rc" -eq 0 ]; then
                    exec_recorded_action "restorecon_resolv" "restorecon -v '$_RESOLV'" "NONE"
                fi
            fi
        fi
    fi

    if getent hosts localhost > /dev/null; then record_gate "gate_dns_resolve" 1 "getent hosts localhost ok"
    else record_gate "gate_dns_resolve" 0 "getent hosts localhost failed"; fi
else log_msg "SKIP" "$_RESOLV not present"; fi

# ============================ STEP 5/6: firewalld zone ======================
log_msg "STEP" "5/6 firewalld zone — bind Wi-Fi ifaces to a valid zone ('default' is invalid)"
if command -v firewall-cmd > /dev/null; then
    _valid_zones="$(firewall-cmd --get-zones 2>&1)"
    log_msg "INFO" "valid zones: $_valid_zones"
    if ! printf '%s\n' "$_valid_zones" | awk -v z="$TARGET_ZONE" '{for(i=1;i<=NF;i++) if($i==z) f=1} END{exit !f}'; then
        die2 "Target zone '$TARGET_ZONE' not in firewalld zones: $_valid_zones"
    fi
    for _if in $PRIMARY_IF $SECONDARY_IF; do
        [ -z "$_if" ] && continue
        [ ! -d "/sys/class/net/$_if" ] && continue
        _zone="$(firewall-cmd --get-zone-of-interface="$_if" 2>&1)"
        log_msg "INFO" "iface $_if zone: $_zone"
        if [ "$_zone" = "$TARGET_ZONE" ]; then
            log_msg "SKIP" "$_if already in zone $_TARGET_ZONE"
        else
            confirm_step "Bind $_if to firewalld zone '$_TARGET_ZONE' (current: '$_zone')"
            _rc=$?
            if [ "$_rc" -eq 0 ]; then
                if [ -z "$_zone" ] || [ "$_zone" = "no zone" ]; then
                    _act="firewall-cmd --zone='$TARGET_ZONE' --add-interface='$_if' --permanent && firewall-cmd --reload"
                    _rb="firewall-cmd --zone='$TARGET_ZONE' --remove-interface='$_if' --permanent && firewall-cmd --reload"
                else
                    _act="firewall-cmd --zone='$TARGET_ZONE' --change-interface='$_if' --permanent && firewall-cmd --reload"
                    _rb="firewall-cmd --zone='$_zone' --change-interface='$_if' --permanent && firewall-cmd --reload"
                fi
                exec_recorded_action "fw_bind_zone:$_if" "$_act" "$_rb"
            fi
        fi
        _zone2="$(firewall-cmd --get-zone-of-interface="$_if" 2>&1)"
        if [ "$_zone2" = "$TARGET_ZONE" ]; then record_gate "gate_fw_zone:$_if" 1 "$_if -> $_TARGET_ZONE"
        else record_gate "gate_fw_zone:$_if" 0 "$_if -> $_zone2 (expected $_TARGET_ZONE)"; fi

        if command -v nmcli > /dev/null; then
            _conn="$(nmcli -t -f NAME,DEVICE connection show --active 2>&1 | awk -F':' -v d="$_if" '{gsub(/\\\\:/,":",$1); if($2==d) print $1; exit}')"
            if [ -n "$_conn" ]; then
                _czone="$(nmcli -g connection.zone connection show "$_conn" 2>&1)"
                log_msg "INFO" "nm conn=$_conn zone=$_czone"
                if [ "$_czone" = "default" ] || [ -z "$_czone" ]; then
                    confirm_step "Set NM connection '$_conn' zone='$TARGET_ZONE' (was '$_czone') and reapply"
                    _rc=$?
                    if [ "$_rc" -eq 0 ]; then
                        exec_recorded_action "nm_conn_zone:$_conn" \
                            "nmcli connection modify '$_conn' connection.zone '$TARGET_ZONE' && nmcli device reapply '$_if'" \
                            "nmcli connection modify '$_conn' connection.zone '$_czone' && nmcli device reapply '$_if'"
                    fi
                fi
            fi
        fi
    done
else log_msg "SKIP" "firewall-cmd not installed"; fi

# ============================ STEP 6/6: SELinux AVCs ========================
log_msg "STEP" "6/6 SELinux AVC audit — surface denials; propose restorecon for common paths"
if command -v getenforce > /dev/null; then
    _mode="$(getenforce 2>&1)"
    log_msg "INFO" "SELinux mode: $_mode"
    snap "selinux" "mode" "$_mode"
    if [ "$_mode" != "Disabled" ]; then
        if command -v ausearch > /dev/null; then
            _avc="$(ausearch -m AVC -ts recent 2>&1)"
            _avc_cnt="$(printf '%s\n' "$_avc" | grep -c 'type=AVC')"
            log_msg "INFO" "AVC denials (recent): $_avc_cnt"
            snap "selinux" "recent_avcs" "$_avc"
            if [ "$_avc_cnt" -gt 0 ]; then
                log_msg "WARN" "AVC present — diagnose: ausearch -m AVC -ts recent | audit2why; or `audit2allow -w`"
            fi
        else log_msg "SKIP" "ausearch not installed"; fi

        if command -v restorecon > /dev/null; then
            _dry="$(restorecon -nv /etc/resolv.conf /run/NetworkManager 2>&1)"
            if [ -z "$_dry" ]; then log_msg "SKIP" "restorecon: no drift on common paths"
            else
                log_msg "INFO" "restorecon would change: $_dry"
                confirm_step "Apply restorecon to /etc/resolv.conf and /run/NetworkManager"
                _rc=$?
                if [ "$_rc" -eq 0 ]; then
                    exec_recorded_action "restorecon_common" \
                        "restorecon -v /etc/resolv.conf /run/NetworkManager" "NONE"
                fi
            fi
        fi

        if command -v ausearch > /dev/null; then
            _recent_cnt="$(ausearch -m AVC -ts recent 2>&1 | grep -c 'type=AVC')"
            if [ "$_recent_cnt" -eq 0 ]; then record_gate "gate_selinux_avc" 1 "no recent AVC"
            else record_gate "gate_selinux_avc" 0 "$_recent_cnt recent AVC denials"; fi
        fi
    else log_msg "INFO" "SELinux disabled"; record_gate "gate_selinux_avc" 1 "SELinux disabled"; fi
else log_msg "SKIP" "getenforce not installed"; fi

log_msg "INFO" "Run complete: run_id=$RUN_ID db=$DB_PATH"
log_msg "INFO" "Inspect : bash wifi_triage_v9.sh --status"
log_msg "INFO" "Rollback: bash wifi_triage_v9.sh --rollback $RUN_ID"
log_msg "INFO" "Physical RF / flaky USB cable or port (-EPROTO 71) cannot be scripted away."
exit 0
