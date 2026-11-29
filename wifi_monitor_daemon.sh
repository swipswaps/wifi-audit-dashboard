#!/usr/bin/env bash
# =============================================================================
# wifi_monitor_daemon.sh
# Self-healing multi-NIC wireless monitor & supervisor wrapper around
# wifi_triage_v21.sh. Monitors primary/secondary wireless health (link,
# carrier, IPv4 addr, default route, gateway ping, DNS resolution), detects
# 4WAY_HANDSHAKE_TIMEOUT / supplicant-disconnect / no-secrets events, heals
# primary Wi-Fi via nmcli/triage, fails over to secondary after consecutive
# failures, fails back when primary stabilizes, and logs to stderr + SQLite.
#
# Guardrails:
#   - Uses SCRIPT_RC (0 = healthy/pass, 2 = error/unhealthy) and `return`
#     with natural fall-through to EOF; zero `exit` statements.
#   - Never uses `sed`, `set -e`, `2>/dev/null`, or `rm -rf`.
# =============================================================================

STATE_DIR="${WIFI_MON_STATE_DIR:-/var/lib/wifi_triage}"
DB_PATH="${WIFI_MON_DB_PATH:-$STATE_DIR/triage_v21.sqlite3}"
TRIAGE_SCRIPT="${WIFI_MON_TRIAGE_SCRIPT:-./wifi_triage_v21.sh}"
PRIMARY_IF="${WIFI_MON_PRIMARY_IF:-wlp0s20u2}"
SECONDARY_IF="${WIFI_MON_SECONDARY_IF:-wlp2s0b1}"
TARGET_ZONE="${WIFI_MON_ZONE:-home}"
POLL_INTERVAL="${WIFI_MON_INTERVAL:-10}"
MAX_CYCLES="${WIFI_MON_MAX_CYCLES:-0}"
FAIL_THRESHOLD="${WIFI_MON_FAIL_THRESHOLD:-2}"
KEEP_SECONDARY_STANDBY="${WIFI_MON_KEEP_SECONDARY_STANDBY:-1}"
PING_TARGET="${WIFI_MON_PING_TARGET:-}"
DNS_HOST="${WIFI_MON_DNS_HOST:-localhost}"
RUN_ID=""
SCRIPT_RC=0
CYCLE_COUNT=0
CONSEC_FAILS=0

log_mon() {
    _lvl="$1"
    shift
    _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    printf '[%s] [MON:%s] %s\n' "$_ts" "$_lvl" "$*" >&2
}

mark_mon_error() {
    log_mon "ERROR" "$*"
    SCRIPT_RC=2
    return 2
}

parse_mon_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --primary-if)
                [ "$#" -lt 2 ] && { mark_mon_error "--primary-if requires IFACE"; return 2; }
                PRIMARY_IF="$2"
                shift 2
                ;;
            --secondary-if)
                [ "$#" -lt 2 ] && { mark_mon_error "--secondary-if requires IFACE"; return 2; }
                SECONDARY_IF="$2"
                shift 2
                ;;
            --zone)
                [ "$#" -lt 2 ] && { mark_mon_error "--zone requires ZONE"; return 2; }
                TARGET_ZONE="$2"
                shift 2
                ;;
            --interval)
                [ "$#" -lt 2 ] && { mark_mon_error "--interval requires SECONDS"; return 2; }
                POLL_INTERVAL="$2"
                shift 2
                ;;
            --max-cycles)
                [ "$#" -lt 2 ] && { mark_mon_error "--max-cycles requires COUNT"; return 2; }
                MAX_CYCLES="$2"
                shift 2
                ;;
            --fail-threshold)
                [ "$#" -lt 2 ] && { mark_mon_error "--fail-threshold requires COUNT"; return 2; }
                FAIL_THRESHOLD="$2"
                shift 2
                ;;
            --ping-target)
                [ "$#" -lt 2 ] && { mark_mon_error "--ping-target requires IP"; return 2; }
                PING_TARGET="$2"
                shift 2
                ;;
            --dns-host)
                [ "$#" -lt 2 ] && { mark_mon_error "--dns-host requires HOST"; return 2; }
                DNS_HOST="$2"
                shift 2
                ;;
            --db-path)
                [ "$#" -lt 2 ] && { mark_mon_error "--db-path requires PATH"; return 2; }
                DB_PATH="$2"
                STATE_DIR="$(dirname "$DB_PATH")"
                shift 2
                ;;
            --triage-script)
                [ "$#" -lt 2 ] && { mark_mon_error "--triage-script requires PATH"; return 2; }
                TRIAGE_SCRIPT="$2"
                shift 2
                ;;
            *)
                mark_mon_error "Unknown argument: $1"
                return 2
                ;;
        esac
    done
    return 0
}

mon_db_op() {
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
finally:
    conn.close()
PYEOF
}

record_mon_event() {
    _kind="$1"
    _detail="$2"
    _ok="$3"
    _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    [ -n "$RUN_ID" ] && mon_db_op record_verification "$RUN_ID" "$_kind" "$_ok" "$_detail" "$_ts"
    return 0
}

resolve_ping_target() {
    if [ -n "$PING_TARGET" ]; then
        printf '%s\n' "$PING_TARGET"
        return 0
    fi
    _gw="$(ip route show default dev "$PRIMARY_IF" | awk '/default via/{print $3; exit}')"
    [ -n "$_gw" ] && printf '%s\n' "$_gw" || printf '%s\n' ""
    return 0
}

check_ping_and_dns() {
    _gw_ip="$(resolve_ping_target)"
    if [ -n "$_gw_ip" ] && command -v ping > /dev/null; then
        if ! ping -I "$PRIMARY_IF" -c 1 -W 2 "$_gw_ip" > /dev/null; then
            log_mon "WARN" "Gateway ping failed on $PRIMARY_IF to $_gw_ip"
            return 1
        fi
    fi
    if [ -n "$DNS_HOST" ] && command -v getent > /dev/null; then
        if ! getent hosts "$DNS_HOST" > /dev/null; then
            log_mon "WARN" "DNS lookup failed for host '$DNS_HOST'"
            return 1
        fi
    fi
    return 0
}

check_primary_health() {
    [ -z "$PRIMARY_IF" ] || [ ! -d "/sys/class/net/$PRIMARY_IF" ] && return 1
    _op="$(cat "/sys/class/net/$PRIMARY_IF/operstate")"
    [ "$_op" != "up" ] && return 1
    _car="$(cat "/sys/class/net/$PRIMARY_IF/carrier" || true)"
    _addr="$(ip -o -4 addr show dev "$PRIMARY_IF" | awk 'END{print NR+0}')"
    _rt="$(ip route show default dev "$PRIMARY_IF" | head -n 1)"
    if [ "$_car" != "1" ] || [ "$_addr" -le 0 ] || [ -z "$_rt" ]; then
        return 1
    fi
    check_ping_and_dns
    return $?
}

check_recent_auth_issues() {
    _hits=0
    if command -v journalctl > /dev/null; then
        _nm_hits="$(journalctl -u NetworkManager --since '2 minutes ago' --no-pager | grep -E "4WAY_HANDSHAKE_TIMEOUT|no secrets: No agents were available|supplicant-disconnect" | grep -c "$PRIMARY_IF" || true)"
        _hits=$((_hits + _nm_hits))
    fi
    printf '%s\n' "$_hits"
    return 0
}

heal_primary_wifi() {
    _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    log_mon "HEAL" "Attempting primary Wi-Fi recovery on $PRIMARY_IF"
    _cmd="ip link set dev '$PRIMARY_IF' up"
    if command -v nmcli > /dev/null && nmcli -t -f DEVICE device status | grep -q "^${PRIMARY_IF}:"; then
        _cmd="ip link set dev '$PRIMARY_IF' up && nmcli device connect '$PRIMARY_IF'"
    fi
    bash -c "$_cmd"
    _rc=$?
    [ -n "$RUN_ID" ] && mon_db_op record_action "$RUN_ID" "mon_heal_primary" "$_cmd" "$_rc" "nmcli device disconnect '$PRIMARY_IF'" "$_ts"
    sleep 3
    check_primary_health
    return $?
}

enforce_secondary_standby() {
    [ -z "$SECONDARY_IF" ] || [ ! -d "/sys/class/net/$SECONDARY_IF" ] && return 0
    [ "$KEEP_SECONDARY_STANDBY" -ne 1 ] && return 0
    _sec_op="$(cat "/sys/class/net/$SECONDARY_IF/operstate")"
    if [ "$_sec_op" = "up" ]; then
        _ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
        _cmd="ip link set dev '$SECONDARY_IF' down"
        log_mon "STANDBY" "Quiescing secondary $SECONDARY_IF while primary $PRIMARY_IF is healthy"
        bash -c "$_cmd"
        _rc=$?
        [ -n "$RUN_ID" ] && mon_db_op record_action "$RUN_ID" "mon_quiesce_secondary" "$_cmd" "$_rc" "ip link set dev '$SECONDARY_IF' up" "$_ts"
    fi
    return 0
}

run_monitor_loop() {
    _now="$(date '+%Y-%m-%dT%H:%M:%S%z')"
    RUN_ID="$(mon_db_op create_run "$_now" "$(uname -n)" "$(uname -r)" "wifi_monitor_daemon")"
    log_mon "INFO" "Started daemon run_id=$RUN_ID primary=$PRIMARY_IF secondary=$SECONDARY_IF interval=${POLL_INTERVAL}s fail_threshold=$FAIL_THRESHOLD"

    while true; do
        CYCLE_COUNT=$((CYCLE_COUNT + 1))
        _auth_hits="$(check_recent_auth_issues)"
        if check_primary_health && [ "$_auth_hits" -eq 0 ]; then
            CONSEC_FAILS=0
            enforce_secondary_standby
            record_mon_event "mon_primary_healthy" "cycle=$CYCLE_COUNT primary=$PRIMARY_IF healthy auth_hits=0" 1
            log_mon "OK" "cycle=$CYCLE_COUNT primary=$PRIMARY_IF healthy"
        else
            CONSEC_FAILS=$((CONSEC_FAILS + 1))
            log_mon "WARN" "cycle=$CYCLE_COUNT consec_fails=$CONSEC_FAILS/$FAIL_THRESHOLD primary=$PRIMARY_IF auth_hits=$_auth_hits"
            record_mon_event "mon_primary_degraded" "cycle=$CYCLE_COUNT consec_fails=$CONSEC_FAILS auth_hits=$_auth_hits" 0
            if heal_primary_wifi; then
                CONSEC_FAILS=0
                enforce_secondary_standby
                record_mon_event "mon_healed_primary" "cycle=$CYCLE_COUNT primary=$PRIMARY_IF restored" 1
                log_mon "HEAL" "cycle=$CYCLE_COUNT primary=$PRIMARY_IF healed"
            elif [ "$CONSEC_FAILS" -ge "$FAIL_THRESHOLD" ]; then
                if [ -r "$TRIAGE_SCRIPT" ]; then
                    log_mon "FAILOVER" "Threshold reached ($CONSEC_FAILS/$FAIL_THRESHOLD); invoking $TRIAGE_SCRIPT --failover"
                    bash "$TRIAGE_SCRIPT" --failover --primary-if "$PRIMARY_IF" --secondary-if "$SECONDARY_IF" --zone "$TARGET_ZONE" --db-path "$DB_PATH" || true
                fi
                record_mon_event "mon_failover_triggered" "cycle=$CYCLE_COUNT consec_fails=$CONSEC_FAILS primary=$PRIMARY_IF secondary=$SECONDARY_IF" 0
            else
                log_mon "INFO" "cycle=$CYCLE_COUNT below fail_threshold ($CONSEC_FAILS/$FAIL_THRESHOLD); deferring failover"
            fi
        fi

        if [ "$MAX_CYCLES" -gt 0 ] && [ "$CYCLE_COUNT" -ge "$MAX_CYCLES" ]; then
            log_mon "INFO" "Reached max_cycles=$MAX_CYCLES; finishing cleanly"
            break
        fi
        sleep "$POLL_INTERVAL"
    done

    return "$SCRIPT_RC"
}

main() {
    SCRIPT_RC=0
    parse_mon_args "$@"
    if [ "$SCRIPT_RC" -ne 0 ]; then
        return "$SCRIPT_RC"
    fi
    run_monitor_loop
    return "$SCRIPT_RC"
}

main "$@"
# Natural fall-through to EOF; zero `exit` statements anywhere in this file.
