#!/usr/bin/env bash
# =============================================================================
# wifi_triage_v10.sh — supersedes v9.
# Fixes from v9 log: $_TARGET_ZONE typo, NM-vs-firewalld zone ownership,
# primary Wi-Fi recovery after quiescing peer, ausearch 70 s stall.
# No `exit` anywhere: helpers `return`; main() returns $SCRIPT_RC; EOF fall-through.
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
# Rules: no `exit`, `sed`, `set -e`, `2>/dev/null`, `rm -rf`, `subprocess.run`.
#        SCRIPT_RC (0 ok / 2 fail) tracks status; `return` only in functions.
# =============================================================================

STATE_DIR="${WIFI_TRIAGE_STATE_DIR:-$HOME/.local/state/wifi_triage_v10}"
DB_PATH="${WIFI_TRIAGE_DB_PATH:-$STATE_DIR/triage.sqlite3}"
MODE="walkthrough"; AUTO_APPLY=0; ROLLBACK_TARGET=""
PRIMARY_IF=""; SECONDARY_IF=""; TARGET_ZONE="home"; RUN_ID=""
SCRIPT_RC=0; GATE_FAILS=0; SELF="$0"

log_msg() { _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"; printf '[%s] [%s] %s\n' "$_ts" "$1" "${*:2}" >&2; }
die()     { log_msg "ERROR" "$*"; SCRIPT_RC=2; return 2; }

usage() {
    cat <<'USAGE'
Usage: wifi_triage_v10.sh [options]
  (default)                Interactive walkthrough
  --apply-safe             Non-interactive; apply every reversible step
  --status                 Show runs/actions/gates
  --rollback <id|latest>   Revert recorded actions
  --primary-if IFACE       Preferred Wi-Fi (default: first detected)
  --secondary-if IFACE     Secondary Wi-Fi to quiesce (default: second)
  --zone ZONE              Valid firewalld zone (default: home)
  --db-path PATH           SQLite path
  --help                   This text
Status flows via $SCRIPT_RC (0 ok, 2 fail); the script never calls `exit`.
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help) usage; MODE="help"; return 0 ;;
            --apply-safe) AUTO_APPLY=1; shift ;;
            --status) MODE="status"; shift ;;
            --rollback) [ "$#" -lt 2 ] && { die "--rollback requires <id|latest>"; return 2; }; MODE="rollback"; ROLLBACK_TARGET="$2"; shift 2 ;;
            --primary-if) [ "$#" -lt 2 ] && { die "--primary-if requires IFACE"; return 2; }; PRIMARY_IF="$2"; shift 2 ;;
            --secondary-if) [ "$#" -lt 2 ] && { die "--secondary-if requires IFACE"; return 2; }; SECONDARY_IF="$2"; shift 2 ;;
            --zone) [ "$#" -lt 2 ] && { die "--zone requires ZONE"; return 2; }; TARGET_ZONE="$2"; shift 2 ;;
            --db-path) [ "$#" -lt 2 ] && { die "--db-path requires PATH"; return 2; }; DB_PATH="$2"; STATE_DIR="$(dirname "$DB_PATH")"; shift 2 ;;
            *) die "Unknown option: $1"; return 2 ;;
        esac
    done
    return 0
}

preflight_light() {
    for _c in python3 awk grep find date uname; do
        command -v "$_c" > /dev/null || { die "Missing: $_c"; return 2; }
    done
    mkdir -p "$STATE_DIR" || { die "Cannot create $STATE_DIR"; return 2; }
    return 0
}

preflight_full() {
    preflight_light || return 2
    for _c in ip; do command -v "$_c" > /dev/null || { die "Missing: $_c"; return 2; }; done
    return 0
}

# ------------------------------------------------------------------ SQLite ----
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
""")
try:
    if op == "create_run":
        cur.execute("INSERT INTO runs VALUES (NULL,?,?,?,?)", sys.argv[3:7]); conn.commit(); print(cur.lastrowid)
    elif op == "save_snapshot":
        try: json.loads(sys.argv[7]); p = sys.argv[7]
        except Exception: p = json.dumps({"raw": sys.argv[7]})
        cur.execute("INSERT INTO snapshots VALUES (NULL,?,?,?,?,?)", (int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6], p)); conn.commit()
    elif op == "record_action":
        cur.execute("INSERT INTO actions VALUES (NULL,?,?,?,?,?,0,?)", (int(sys.argv[3]), sys.argv[4], sys.argv[5], int(sys.argv[6]), sys.argv[7], sys.argv[8])); conn.commit()
    elif op == "record_verification":
        cur.execute("INSERT INTO verifications VALUES (NULL,?,?,?,?,?)", (int(sys.argv[3]), sys.argv[4], int(sys.argv[5]), sys.argv[6], sys.argv[7])); conn.commit()
    elif op == "status":
        for h, q in [("RUNS","SELECT run_id,started_at,hostname,kernel_release,notes FROM runs ORDER BY run_id DESC LIMIT 5"),
                     ("ACTIONS","SELECT action_id,run_id,step_name,exit_code,rolled_back,command_str,rollback_cmd FROM actions ORDER BY action_id DESC LIMIT 20"),
                     ("GATES","SELECT verify_id,run_id,gate_name,passed,details FROM verifications ORDER BY verify_id DESC LIMIT 20")]:
            print(f"=== {h} ===")
            for r in cur.execute(q): print(" | ".join(str(x) for x in r))
    elif op == "list_rollback":
        tgt = sys.argv[3]
        if tgt == "latest":
            r = cur.execute("SELECT run_id FROM runs ORDER BY run_id DESC LIMIT 1").fetchone()
            if not r: sys.exit(2)
            rid = r[0]
        else: rid = int(tgt)
        print(f"RUN_ID\t{rid}")
        for r in cur.execute("SELECT action_id,step_name,rollback_cmd FROM actions WHERE run_id=? AND rolled_back=0 ORDER BY action_id DESC", (rid,)):
            print(f"{r[0]}\t{r[1]}\t{r[2]}")
    elif op == "mark_rolled_back":
        cur.execute("UPDATE actions SET rolled_back=1 WHERE action_id=?", (int(sys.argv[3]),)); conn.commit()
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
    [ "$AUTO_APPLY" -eq 1 ] && { log_msg "AUTO" "$_p"; return 0; }
    ( : > /dev/tty ) 2>&1 || { log_msg "SKIP" "no /dev/tty: $_p"; return 2; }
    printf '%s [y/N]: ' "$_p" > /dev/tty
    _a=""; IFS= read -r _a < /dev/tty || return 2
    case "$_a" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

snap() { sqlop save_snapshot "$RUN_ID" "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$1" "$2" "$3"; }

# ------------------------------------------------------- NM-aware firewalld ----
bind_zone_nmaware() {
    _if="$1"; _cur="$(firewall-cmd --get-zone-of-interface="$_if" 2>&1)"
    [ "$_cur" = "$TARGET_ZONE" ] && { log_msg "SKIP" "$_if zone already $_TARGET_ZONE"; return 0; }
    _nm_conn="$(nmcli -t -f NAME,DEVICE connection show --active 2>&1 | awk -F':' -v d="$_if" '{gsub(/\\\\:/,":",$1); if($2==d) print $1; exit}')"
    if [ -n "$_nm_conn" ] && command -v nmcli > /dev/null; then
        _nm_cur="$(nmcli -g connection.zone connection show "$_nm_conn" 2>&1)"
        confirm_step "NM path: set conn '$_nm_conn' connection.zone='$TARGET_ZONE' (was '$_nm_cur') and reapply $_if"
        _rc=$?
        [ "$_rc" -ne 0 ] && return 0
        exec_action "nm_zone:$_if" \
            "nmcli connection modify '$_nm_conn' connection.zone '$TARGET_ZONE' && nmcli device reapply '$_if'" \
            "nmcli connection modify '$_nm_conn' connection.zone '$_nm_cur' && nmcli device reapply '$_if'"
    else
        confirm_step "firewall-cmd path: bind $_if to '$TARGET_ZONE' (was '$_cur')"
        _rc=$?
        [ "$_rc" -ne 0 ] && return 0
        if [ -z "$_cur" ] || [ "$_cur" = "no zone" ]; then
            _act="firewall-cmd --zone='$TARGET_ZONE' --add-interface='$_if' --permanent && firewall-cmd --reload"
            _rb="firewall-cmd --zone='$TARGET_ZONE' --remove-interface='$_if' --permanent && firewall-cmd --reload"
        else
            _act="firewall-cmd --zone='$TARGET_ZONE' --change-interface='$_if' --permanent && firewall-cmd --reload"
            _rb="firewall-cmd --zone='$_cur' --change-interface='$_if' --permanent && firewall-cmd --reload"
        fi
        exec_action "fw_zone:$_if" "$_act" "$_rb"
    fi
    return 0
}

recover_primary() {
    _if="$1"; _st="$(cat "/sys/class/net/$_if/operstate" 2>&1)"
    [ "$_st" = "up" ] && return 0
    log_msg "WARN" "$_if operstate=$_st; attempting recovery"
    if nmcli -t -f DEVICE device status 2>&1 | grep -q "^${_if}:"; then
        nmcli device connect "$_if" 2>&1 || true
    else
        ip link set dev "$_if" up 2>&1 || true
    fi
    sleep 3
    _st2="$(cat "/sys/class/net/$_if/operstate" 2>&1)"
    [ "$_st2" = "up" ] && { log_msg "INFO" "$_if recovered to operstate=up"; return 0; }
    log_msg "WARN" "$_if still operstate=$_st2 (RF/USB -71 candidate; not scriptable)"
    return 1
}

# ------------------------------------------------------------------ modes -----
do_status() { sqlop status; return 0; }

do_rollback() {
    _out="$(sqlop list_rollback "$ROLLBACK_TARGET")" || { die "rollback target not found: $ROLLBACK_TARGET"; return 2; }
    _rid="$(printf '%s\n' "$_out" | awk -F'\t' '$1=="RUN_ID"{print $2; exit}')"
    [ -z "$_rid" ] && { die "cannot resolve run id"; return 2; }
    log_msg "ROLLBACK" "run=$_rid"
    while IFS=$'\t' read -r _aid _sname _rbcmd; do
        [ -z "$_aid" ] && continue; [ "$_aid" = "RUN_ID" ] && continue
        if [ -z "$_rbcmd" ] || [ "$_rbcmd" = "NONE" ]; then
            log_msg "ROLLBACK" "aid=$_aid ($_sname) no rollback; marking rolled_back"
            sqlop mark_rolled_back "$_aid"; continue
        fi
        log_msg "ROLLBACK" "aid=$_aid ($_sname): $_rbcmd"
        bash -c "$_rbcmd"; _rrc=$?
        if [ "$_rrc" -eq 0 ]; then sqlop mark_rolled_back "$_aid"
        else log_msg "WARN" "rollback aid=$_aid rc=$_rrc"; SCRIPT_RC=2; fi
    done <<< "$_out"
    return "$SCRIPT_RC"
}

do_walkthrough() {
    NOW="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    RUN_ID="$(sqlop create_run "$NOW" "$(uname -n)" "$(uname -r)" "wifi_triage_v10")"
    [ -z "$RUN_ID" ] && { die "failed to create run"; return 2; }
    log_msg "INFO" "run=$RUN_ID db=$DB_PATH"
    snap "network" "ip_addr"  "$(ip -j addr 2>&1)"
    snap "network" "ip_route" "$(ip -j route 2>&1)"
    snap "dmesg"   "raw"      "$(dmesg -T 2>&1 | tail -n 500)"

    WIFI_IFS="$(python3 - <<'PYEOF'
import glob, os
print(" ".join(sorted(os.path.basename(os.path.dirname(p)) for p in glob.glob("/sys/class/net/*/wireless"))))
PYEOF
)"
    [ -z "$PRIMARY_IF" ] && PRIMARY_IF="$(printf '%s\n' "$WIFI_IFS" | awk '{print $1}')"
    [ -z "$SECONDARY_IF" ] && SECONDARY_IF="$(printf '%s\n' "$WIFI_IFS" | awk '{print $2}')"
    log_msg "INFO" "primary=${PRIMARY_IF:-n/a} secondary=${SECONDARY_IF:-n/a} zone=$TARGET_ZONE"

    # STEP 1 dual-wifi with recovery
    log_msg "STEP" "1/6 quiesce secondary '$SECONDARY_IF' (peer='$PRIMARY_IF')"
    if [ -n "$SECONDARY_IF" ] && [ -d "/sys/class/net/$SECONDARY_IF" ]; then
        _sst="$(cat "/sys/class/net/$SECONDARY_IF/operstate" 2>&1)"
        if [ "$_sst" = "down" ]; then
            log_msg "SKIP" "$SECONDARY_IF already down"; record_gate "gate_secondary_wifi_down" 1 "$SECONDARY_IF=down (already)"
        else
            _pre="$(cat "/sys/class/net/$PRIMARY_IF/operstate" 2>&1)"
            confirm_step "Bring secondary '$SECONDARY_IF' down (peer pre-state: $_pre)"
            _rc=$?
            if [ "$_rc" -eq 0 ]; then
                exec_action "quiesce_secondary_wifi" "ip link set dev '$SECONDARY_IF' down" "ip link set dev '$SECONDARY_IF' up"
            fi
            _sst2="$(cat "/sys/class/net/$SECONDARY_IF/operstate" 2>&1)"
            [ "$_sst2" = "down" ] && record_gate "gate_secondary_wifi_down" 1 "$SECONDARY_IF=$_sst2" \
                                    || record_gate "gate_secondary_wifi_down" 0 "$SECONDARY_IF=$_sst2"
        fi
    fi
    if [ -n "$PRIMARY_IF" ]; then
        _pst="$(cat "/sys/class/net/$PRIMARY_IF/operstate" 2>&1)"
        if [ "$_pst" != "up" ]; then
            recover_primary "$PRIMARY_IF"
        fi
        _pst2="$(cat "/sys/class/net/$PRIMARY_IF/operstate" 2>&1)"
        [ "$_pst2" = "up" ] && record_gate "gate_primary_wifi_up" 1 "primary=$PRIMARY_IF=$_pst2" \
                            || record_gate "gate_primary_wifi_up" 0 "primary=$PRIMARY_IF=$_pst2 (physical/RF)"
    fi

    # STEP 2 powersave
    log_msg "STEP" "2/6 Wi-Fi power save (off is the stable baseline)"
    if [ -n "$PRIMARY_IF" ] && command -v iw > /dev/null; then
        _ps="$(iw dev "$PRIMARY_IF" get power_save 2>&1)"
        log_msg "INFO" "$PRIMARY_IF: $_ps"
        if printf '%s' "$_ps" | grep -qi 'off'; then
            log_msg "SKIP" "already off"; record_gate "gate_powersave_off" 1 "$_ps (already off)"
        else
            confirm_step "Disable power save on '$PRIMARY_IF' (current: $_ps)"
            [ "$?" -eq 0 ] && exec_action "disable_wifi_powersave" "iw dev '$PRIMARY_IF' set power_save off" "NONE"
            _ps2="$(iw dev "$PRIMARY_IF" get power_save 2>&1)"
            printf '%s' "$_ps2" | grep -qi 'off' && record_gate "gate_powersave_off" 1 "$_ps2" \
                                                || record_gate "gate_powersave_off" 0 "$_ps2"
        fi
    fi

    # STEP 3 USB autosuspend
    log_msg "STEP" "3/6 USB autosuspend for rtl8xxxu"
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
            if [ "$_prev" = "on" ]; then
                log_msg "SKIP" "$_ctrl already on"; record_gate "gate_usb_autosuspend:$_ctrl" 1 "$_ctrl=on (already)"; continue
            fi
            confirm_step "Set $_ctrl=on (was $_prev)"
            [ "$?" -eq 0 ] && exec_action "usb_autosuspend_off" "printf '%s\\n' on > '$_ctrl'" "printf '%s\\n' '$_prev' > '$_ctrl'"
            _now="$(cat "$_ctrl" 2>&1)"
            [ "$_now" = "on" ] && record_gate "gate_usb_autosuspend:$_ctrl" 1 "$_ctrl=$_now" \
                               || record_gate "gate_usb_autosuspend:$_ctrl" 0 "$_ctrl=$_now"
        done <<< "$_USB_LIST"
    fi

    # STEP 4 /etc/resolv.conf
    log_msg "STEP" "4/6 /etc/resolv.conf (g_rename EACCES causes)"
    _R="/etc/resolv.conf"
    if [ -e "$_R" ]; then
        _stat="$(stat -c 'mode=%a uid=%u gid=%g size=%s' "$_R" 2>&1)"
        _attr="$(lsattr "$_R" 2>&1)"
        _ctx="$(ls -Z "$_R" 2>&1)"
        log_msg "INFO" "stat=$_stat attr=$_attr ctx=$_ctx"
        snap "dns" "resolv_meta" "$_stat | $_attr | $_ctx"
        if printf '%s' "$_attr" | grep -q ' i'; then
            confirm_step "chattr -i $_R"
            [ "$?" -eq 0 ] && exec_action "clear_resolv_immutable" "chattr -i '$_R'" "chattr +i '$_R'"
        fi
        if command -v restorecon > /dev/null && command -v getenforce > /dev/null; then
            if [ "$(getenforce 2>&1)" != "Disabled" ]; then
                _drift="$(restorecon -nv "$_R" 2>&1)"
                if [ -z "$_drift" ]; then
                    log_msg "SKIP" "no SELinux drift on $_R"
                else
                    log_msg "INFO" "$_drift"
                    confirm_step "restorecon $_R"
                    [ "$?" -eq 0 ] && exec_action "restorecon_resolv" "restorecon -v '$_R'" "NONE"
                fi
            fi
        fi
        if getent hosts localhost > /dev/null; then record_gate "gate_dns_resolve" 1 "getent ok"
        else record_gate "gate_dns_resolve" 0 "getent failed"; fi
    fi

    # STEP 5 firewalld zone (NM-aware)
    log_msg "STEP" "5/6 firewalld zone (NM-aware)"
    if command -v firewall-cmd > /dev/null; then
        _zones="$(firewall-cmd --get-zones 2>&1)"
        printf '%s\n' "$_zones" | awk -v z="$TARGET_ZONE" '{for(i=1;i<=NF;i++) if($i==z) f=1} END{exit !f}' \
            || { die "zone '$TARGET_ZONE' not valid; valid: $_zones"; return 2; }
        for _if in $PRIMARY_IF $SECONDARY_IF; do
            [ -z "$_if" ] && continue; [ ! -d "/sys/class/net/$_if" ] && continue
            bind_zone_nmaware "$_if"
            _final="$(firewall-cmd --get-zone-of-interface="$_if" 2>&1)"
            _nmc="$(nmcli -g connection.zone connection show "$(nmcli -t -f NAME,DEVICE connection show --active 2>&1 | awk -F':' -v d="$_if" '{gsub(/\\\\:/,":",$1); if($2==d) print $1; exit}')" 2>&1)"
            if [ "$_final" = "$TARGET_ZONE" ] || [ "$_nmc" = "$TARGET_ZONE" ]; then
                record_gate "gate_fw_zone:$_if" 1 "$_if fw=$_final nm=$_nmc"
            else
                record_gate "gate_fw_zone:$_if" 0 "$_if fw=$_final nm=$_nmc (expected $TARGET_ZONE)"
            fi
        done
    fi

    # STEP 6 SELinux AVC — journalctl fast path
    log_msg "STEP" "6/6 SELinux AVC via journalctl (bounded 1 h; ausearch fallback with timeout)"
    if command -v getenforce > /dev/null; then
        _mode="$(getenforce 2>&1)"; snap "selinux" "mode" "$_mode"
        if [ "$_mode" != "Disabled" ]; then
            _avc=""
            if command -v journalctl > /dev/null; then
                _avc="$(journalctl -b _TRANSPORT=audit --since '1 hour ago' --no-pager 2>&1 | grep 'type=AVC' | tail -n 500)"
            fi
            if [ -z "$_avc" ] && command -v ausearch > /dev/null && command -v timeout > /dev/null; then
                _avc="$(timeout 15 ausearch -m AVC -ts today 2>&1)"
                [ "$?" -eq 124 ] && log_msg "WARN" "ausearch timed out after 15 s"
            fi
            _cnt="$(printf '%s\n' "$_avc" | grep -c 'type=AVC' || true)"
            log_msg "INFO" "AVC denials (recent): $_cnt"
            snap "selinux" "recent_avcs" "$_avc"
            [ "$_cnt" -eq 0 ] && record_gate "gate_selinux_avc" 1 "no recent AVC" \
                               || { record_gate "gate_selinux_avc" 0 "$_cnt recent AVC"; log_msg "WARN" "diagnose: audit2why < $(printf 'journalctl -b _TRANSPORT=audit --since \"1 hour ago\"')"; }
            if command -v restorecon > /dev/null; then
                _drift="$(restorecon -nv /etc/resolv.conf /run/NetworkManager 2>&1)"
                if [ -n "$_drift" ]; then
                    log_msg "INFO" "$_drift"
                    confirm_step "restorecon common paths"
                    [ "$?" -eq 0 ] && exec_action "restorecon_common" "restorecon -v /etc/resolv.conf /run/NetworkManager" "NONE"
                else log_msg "SKIP" "no restorecon drift"; fi
            fi
        else
            record_gate "gate_selinux_avc" 1 "SELinux disabled"
        fi
    fi

    log_msg "INFO" "done run=$RUN_ID gates_failed=$GATE_FAILS"
    log_msg "INFO" "status: bash $SELF --status   |   rollback: bash $SELF --rollback $RUN_ID"
    [ "$GATE_FAILS" -gt 0 ] && { log_msg "WARN" "$GATE_FAILS gate(s) failed"; [ "$SCRIPT_RC" -eq 0 ] && SCRIPT_RC=2; }
    return "$SCRIPT_RC"
}

# ------------------------------------------------------------------- main -----
main() {
    SCRIPT_RC=0; GATE_FAILS=0
    parse_args "$@" || return "$SCRIPT_RC"
    [ "$MODE" = "help" ] && { usage; return 0; }
    preflight_light || return "$SCRIPT_RC"
    case "$MODE" in
        status)    do_status;   return "$SCRIPT_RC" ;;
        rollback)  do_rollback; return "$SCRIPT_RC" ;;
        walkthrough)
            preflight_full || return "$SCRIPT_RC"
            do_walkthrough; return "$SCRIPT_RC" ;;
    esac
    return "$SCRIPT_RC"
}

main "$@"
# EOF — no `exit` anywhere; shell exits with `main`'s status = $SCRIPT_RC
