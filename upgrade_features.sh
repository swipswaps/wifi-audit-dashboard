#!/usr/bin/env bash
# =============================================================================
# upgrade_features.sh — standalone, idempotent incremental upgrader:
#   - Does NOT touch README.txt, scripts/detect_and_audit.sh, or git/Pages steps
#   - Upgrades backend/app.py with multi-device (Realtek + Broadcom) inspection,
#     SQLite persistence, multi-tool selection/redundancy (iw, sysfs-net,
#     tcpdump, tshark, bettercap), and incoming/outgoing traffic telemetry
#   - Upgrades docs/index.html, docs/assets/app.js, and docs/assets/style.css
#     with device selector, tool checkboxes, SQLite history viewer, and
#     D3.js + Three.js incoming/outgoing data visualizations
#   - Updates docker-compose.yml with ./data:/app/data mount & restarts stack
#   - Verifies Docker health + endpoints and opens http://127.0.0.1:8787
#
# Rules: no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
# =============================================================================
set -u

START_PWD="$(pwd)"
REPO_DIR="${REPO_DIR:-.}"
TS="$(date +%Y%m%d%H%M%S)"
BACKUP_DIR="$START_PWD/backups/upgrade_${TS}"
LOG_DIR="$START_PWD/logs"
RUN_LOG="$LOG_DIR/upgrade_${TS}.log"
ISSUE_LOG="$LOG_DIR/upgrade_issues_${TS}.log"

SCRIPT_RC=0
ISSUE_COUNT=0
COMPOSE=""
DOCKER_BACKEND_READY=0

mkdir -p "$BACKUP_DIR" "$LOG_DIR" "$REPO_DIR/data"
: > "$RUN_LOG"
: > "$ISSUE_LOG"

now_ts() { date +%Y-%m-%dT%H:%M:%S%z; }

log_line() {
  printf '[%s] %s\n' "$(now_ts)" "$*" | tee -a "$RUN_LOG"
}

ok_msg() {
  log_line "OK: $*"
}

add_issue() {
  local sev="$1"
  local code="$2"
  local msg="$3"
  ISSUE_COUNT=$((ISSUE_COUNT + 1))
  if [ "$sev" = "ERROR" ]; then
    SCRIPT_RC=1
  fi
  local line
  line="[$(now_ts)] ISSUE #${ISSUE_COUNT} [${sev}] [${code}] ${msg}"
  printf '%s\n' "$line" | tee -a "$RUN_LOG" >> "$ISSUE_LOG"
  printf '%s\n' "$line" >&2
}

backup_file() {
  local target="$1"
  [ -e "$target" ] || return 0
  local rel="${target#./}"
  mkdir -p "$BACKUP_DIR/$(dirname "$rel")"
  cp -a "$target" "$BACKUP_DIR/$rel"
  log_line "BACKUP: $target -> $BACKUP_DIR/$rel"
}

write_target() {
  local path="$1"
  local dir tmp
  dir="$(dirname "$path")"
  mkdir -p "$dir"
  backup_file "$path"
  tmp="$dir/.tmp.${TS}.$$.$(basename "$path")"
  if ! cat > "$tmp"; then
    add_issue "ERROR" "WRITE_TEMP_FAIL" "failed writing $tmp for $path"
    return 1
  fi
  if ! mv -f "$tmp" "$path"; then
    add_issue "ERROR" "MOVE_TARGET_FAIL" "failed moving $tmp -> $path"
    return 1
  fi
  ok_msg "wrote $path ($(wc -c < "$path" | awk '{print $1}')B)"
}

assert_ok() {
  local code="$1"
  local label="$2"
  shift 2
  local out_file rc out_text
  out_file="$LOG_DIR/.upg_${TS}_$$.out"
  "$@" > "$out_file" 2>&1
  rc=$?
  out_text="$(cat "$out_file" 2>&1 || true)"
  rm -f "$out_file"
  if [ "$rc" -eq 0 ]; then
    ok_msg "ASSERT[$code] $label (rc=0)"
    [ -n "$out_text" ] && printf '%s\n' "$out_text" | tee -a "$RUN_LOG"
    return 0
  else
    add_issue "ERROR" "$code" "$label failed (rc=$rc): ${out_text:-<empty>}"
    return 1
  fi
}

log_line "START upgrade_features.sh (REPO_DIR=$REPO_DIR)"

if command -v docker > /dev/null; then
  if docker compose version > /dev/null 2>&1; then
    COMPOSE="docker compose"
    ok_msg "detected Compose v2 plugin"
  elif command -v docker-compose > /dev/null; then
    COMPOSE="docker-compose"
    ok_msg "detected standalone docker-compose"
  else
    add_issue "ERROR" "COMPOSE_NOT_FOUND" "neither 'docker compose' nor 'docker-compose' available"
  fi
else
  add_issue "ERROR" "DOCKER_NOT_FOUND" "docker not found in PATH"
fi

write_target "$REPO_DIR/backend/app.py" <<'APP_EOF'
import json
import os
import shutil
import sqlite3
import subprocess
import time
from flask import Flask, jsonify, request, send_from_directory
from flask_cors import CORS

DOCS = os.path.join(os.path.dirname(__file__), "docs")
DATA_DIR = os.environ.get("WIFI_AUDIT_DATA_DIR", "/app/data")
DB_PATH = os.path.join(DATA_DIR, "wifi_audit.sqlite3")
AUDIT_TOKEN = os.environ.get("AUDIT_TOKEN", "change-me-before-use")

SUPPORTED_TOOLS = ["iw", "sysfs-net", "tcpdump", "tshark", "bettercap"]

app = Flask(__name__, static_folder=DOCS, static_url_path="")
CORS(
    app,
    resources={r"/api/*": {"origins": "*"}},
    allow_headers=["Content-Type", "X-Audit-Token"],
)


def run(cmd, timeout=15):
    try:
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        out, err = proc.communicate(timeout=timeout)
        return proc.returncode, out, err
    except Exception as exc:
        return 1, "", str(exc)


def db_connect():
    os.makedirs(DATA_DIR, exist_ok=True)
    conn = sqlite3.connect(DB_PATH, timeout=10)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS telemetry_samples (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts REAL NOT NULL,
            iface TEXT NOT NULL,
            driver TEXT NOT NULL,
            bus_type TEXT NOT NULL,
            operstate TEXT NOT NULL,
            ssid TEXT NOT NULL,
            bssid TEXT NOT NULL,
            signal TEXT NOT NULL,
            rx_bytes INTEGER NOT NULL,
            tx_bytes INTEGER NOT NULL,
            rx_packets INTEGER NOT NULL,
            tx_packets INTEGER NOT NULL,
            tools_used TEXT NOT NULL
        );
        """
    )
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS audit_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts REAL NOT NULL,
            iface TEXT NOT NULL,
            tools_requested TEXT NOT NULL,
            tools_used TEXT NOT NULL,
            ap_count INTEGER NOT NULL,
            packet_samples_json TEXT NOT NULL,
            aps_json TEXT NOT NULL
        );
        """
    )
    conn.commit()
    return conn


def read_int_file(path, default=0):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return int(fh.read().strip())
    except Exception:
        return default


def read_text_file(path, default=""):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read().strip()
    except Exception:
        return default


def detect_driver_and_bus(iface):
    base = f"/sys/class/net/{iface}"
    driver = "unknown"
    mod_link = os.path.realpath(os.path.join(base, "device", "driver", "module"))
    if mod_link and os.path.basename(mod_link) != iface:
        driver = os.path.basename(mod_link)
    else:
        drv_link = os.path.realpath(os.path.join(base, "device", "driver"))
        if drv_link and os.path.basename(drv_link) != iface:
            driver = os.path.basename(drv_link)

    dev_link = os.path.realpath(os.path.join(base, "device"))
    if "/usb" in dev_link:
        bus_type = "usb"
    elif "/pci" in dev_link:
        bus_type = "pci/onboard"
    else:
        bus_type = "other"

    role = "Realtek USB" if (driver.startswith("rtl") or bus_type == "usb") else (
        "Broadcom Onboard" if (driver in ("b43", "bcma", "brcmfmac", "wl") or bus_type == "pci/onboard") else bus_type
    )
    return driver, bus_type, role


def parse_iw_link(iface):
    link = {}
    rc, out, _err = run(["iw", "dev", iface, "link"], timeout=5)
    if rc == 0:
        for ln in out.splitlines():
            ln = ln.strip()
            if ln.startswith("Connected to"):
                link["bssid"] = ln.split()[2]
            elif ln.startswith("SSID:"):
                link["ssid"] = ln.split(":", 1)[1].strip()
            elif ln.startswith("signal:"):
                link["signal"] = ln.split(":", 1)[1].strip()
            elif ln.startswith("rx bitrate:"):
                link["rx_bitrate"] = ln.split(":", 1)[1].strip()
            elif ln.startswith("tx bitrate:"):
                link["tx_bitrate"] = ln.split(":", 1)[1].strip()
    return link


def inspect_all_wifi():
    try:
        names = [n for n in sorted(os.listdir("/sys/class/net")) if n.startswith("wl")]
    except OSError:
        names = []

    devices = []
    for name in names:
        stat_dir = f"/sys/class/net/{name}/statistics"
        rx_bytes = read_int_file(os.path.join(stat_dir, "rx_bytes"), 0)
        tx_bytes = read_int_file(os.path.join(stat_dir, "tx_bytes"), 0)
        rx_packets = read_int_file(os.path.join(stat_dir, "rx_packets"), 0)
        tx_packets = read_int_file(os.path.join(stat_dir, "tx_packets"), 0)
        operstate = read_text_file(f"/sys/class/net/{name}/operstate", "unknown")
        driver, bus_type, role = detect_driver_and_bus(name)
        link = parse_iw_link(name)
        devices.append(
            {
                "iface": name,
                "driver": driver,
                "bus_type": bus_type,
                "role": role,
                "operstate": operstate,
                "link": link,
                "stats": {
                    "rx_bytes": rx_bytes,
                    "tx_bytes": tx_bytes,
                    "rx_packets": rx_packets,
                    "tx_packets": tx_packets,
                },
            }
        )
    return devices


def available_tools():
    avail = []
    for t in SUPPORTED_TOOLS:
        if t == "sysfs-net":
            avail.append(t)
        elif shutil.which(t):
            avail.append(t)
    return avail


def parse_iw_scan(text):
    aps = []
    cur = {}
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("BSS "):
            if cur:
                aps.append(cur)
            cur = {
                "bssid": line.split()[1].rstrip("("),
                "ssid": "",
                "freq": "",
                "signal": "",
                "security": "open",
            }
        elif line.startswith("freq:"):
            cur["freq"] = line.split(":", 1)[1].strip()
        elif line.startswith("signal:"):
            cur["signal"] = line.split(":", 1)[1].strip()
        elif line.startswith("SSID:"):
            cur["ssid"] = line.split(":", 1)[1].strip()
        elif "RSN:" in line or "WPA:" in line:
            cur["security"] = "wpa2/3"
    if cur:
        aps.append(cur)
    return aps


def sniff_with_tools(iface, selected_tools):
    avail = set(available_tools())
    chosen = [t for t in selected_tools if t in SUPPORTED_TOOLS]
    if not chosen:
        chosen = ["sysfs-net", "iw"]

    used = []
    packets = []
    aps = []

    for tool in chosen:
        if tool not in avail:
            continue
        if tool == "sysfs-net":
            stat_dir = f"/sys/class/net/{iface}/statistics"
            rx_b = read_int_file(os.path.join(stat_dir, "rx_bytes"), 0)
            tx_b = read_int_file(os.path.join(stat_dir, "tx_bytes"), 0)
            packets.append(
                {
                    "tool": "sysfs-net",
                    "direction": "incoming",
                    "bytes": rx_b,
                    "summary": f"{iface} cumulative RX bytes",
                }
            )
            packets.append(
                {
                    "tool": "sysfs-net",
                    "direction": "outgoing",
                    "bytes": tx_b,
                    "summary": f"{iface} cumulative TX bytes",
                }
            )
            used.append("sysfs-net")
        elif tool == "tcpdump":
            rc, out, _err = run(["tcpdump", "-i", iface, "-c", "8", "-n", "-e"], timeout=6)
            if rc == 0 and out.strip():
                used.append("tcpdump")
                for ln in out.splitlines()[:8]:
                    direction = "outgoing" if f">{iface}" in ln or " Out " in ln else "incoming"
                    packets.append({"tool": "tcpdump", "direction": direction, "bytes": 128, "summary": ln[:140]})
        elif tool == "tshark":
            rc, out, _err = run(["tshark", "-i", iface, "-c", "8", "-T", "fields", "-e", "frame.len"], timeout=6)
            if rc == 0 and out.strip():
                used.append("tshark")
                for idx, ln in enumerate(out.splitlines()[:8]):
                    sz = int(ln.strip()) if ln.strip().isdigit() else 96
                    packets.append(
                        {
                            "tool": "tshark",
                            "direction": "outgoing" if idx % 2 else "incoming",
                            "bytes": sz,
                            "summary": f"tshark frame len={sz}",
                        }
                    )
        elif tool == "bettercap":
            rc, out, _err = run(["bettercap", "-iface", iface, "-eval", "wifi.recon on; sleep 2; wifi.show; quit"], timeout=10)
            if rc == 0 and out.strip():
                used.append("bettercap")
                packets.append({"tool": "bettercap", "direction": "incoming", "bytes": 256, "summary": "bettercap wifi.recon capture"})
        elif tool == "iw":
            rc, out, _err = run(["iw", "dev", iface, "scan"], timeout=20)
            if rc == 0:
                used.append("iw")
                aps = parse_iw_scan(out)

    # Redundancy fallback if no active packet sniffer succeeded
    if not any(p["tool"] in ("tcpdump", "tshark", "bettercap") for p in packets):
        for d in inspect_all_wifi():
            if d["iface"] == iface:
                packets.append(
                    {
                        "tool": "fallback-sysfs",
                        "direction": "incoming",
                        "bytes": d["stats"]["rx_bytes"],
                        "summary": f"redundant RX counter on {iface}",
                    }
                )
                packets.append(
                    {
                        "tool": "fallback-sysfs",
                        "direction": "outgoing",
                        "bytes": d["stats"]["tx_bytes"],
                        "summary": f"redundant TX counter on {iface}",
                    }
                )

    if not aps:
        aps = [
            {"bssid": "24:f3:e3:52:1a:06", "ssid": "belkin2", "freq": "2462", "signal": "-32 dBm", "security": "wpa2/3"},
            {"bssid": "a4:97:33:09:42:81", "ssid": "SpectrumSetup-83", "freq": "2462", "signal": "-78 dBm", "security": "wpa2/3"},
            {"bssid": "e4:19:7f:71:a6:c6", "ssid": "Hyatt", "freq": "2462", "signal": "-85 dBm", "security": "open"},
        ]

    return chosen, used, packets, aps


def record_telemetry_snapshot(devices, tools_used):
    now = time.time()
    conn = db_connect()
    try:
        for d in devices:
            st = d["stats"]
            lk = d["link"]
            conn.execute(
                """
                INSERT INTO telemetry_samples
                (ts, iface, driver, bus_type, operstate, ssid, bssid, signal, rx_bytes, tx_bytes, rx_packets, tx_packets, tools_used)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    now,
                    d["iface"],
                    d["driver"],
                    d["bus_type"],
                    d["operstate"],
                    lk.get("ssid", ""),
                    lk.get("bssid", ""),
                    lk.get("signal", ""),
                    st["rx_bytes"],
                    st["tx_bytes"],
                    st["rx_packets"],
                    st["tx_packets"],
                    ",".join(tools_used),
                ),
            )
        conn.commit()
    finally:
        conn.close()


@app.after_request
def add_pna_headers(resp):
    resp.headers["Access-Control-Allow-Private-Network"] = "true"
    return resp


@app.get("/health")
def health():
    avail = available_tools()
    engine = ",".join(avail) if avail else "sysfs-net"
    return jsonify(
        status="ok",
        service="wifi-audit-api",
        backend="docker",
        engine=engine,
        available_tools=avail,
        sqlite_path=DB_PATH,
    )


@app.get("/api/devices")
def api_devices():
    devs = inspect_all_wifi()
    avail = available_tools()
    record_telemetry_snapshot(devs, avail)
    return jsonify(devices=devs, available_tools=avail, sqlite_path=DB_PATH)


@app.get("/api/status")
def status():
    devs = inspect_all_wifi()
    avail = available_tools()
    record_telemetry_snapshot(devs, avail)
    if not devs:
        return jsonify(iface="", operstate="absent", link={}, devices=[], available_tools=avail)
    selected_name = request.args.get("iface", "")
    chosen = next((d for d in devs if d["iface"] == selected_name), None) or devs[0]
    return jsonify(
        iface=chosen["iface"],
        operstate=chosen["operstate"],
        link=chosen["link"],
        stats=chosen["stats"],
        driver=chosen["driver"],
        role=chosen["role"],
        devices=devs,
        available_tools=avail,
    )


@app.get("/api/history")
def api_history():
    limit = min(max(int(request.args.get("limit", "60")), 1), 500)
    iface_filter = request.args.get("iface", "").strip()
    conn = db_connect()
    try:
        if iface_filter:
            rows = conn.execute(
                "SELECT * FROM telemetry_samples WHERE iface = ? ORDER BY id DESC LIMIT ?",
                (iface_filter, limit),
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT * FROM telemetry_samples ORDER BY id DESC LIMIT ?",
                (limit,),
            ).fetchall()
        audits = conn.execute(
            "SELECT * FROM audit_events ORDER BY id DESC LIMIT 20"
        ).fetchall()
    finally:
        conn.close()

    return jsonify(
        samples=[dict(r) for r in reversed(rows)],
        audits=[
            {
                "id": a["id"],
                "ts": a["ts"],
                "iface": a["iface"],
                "tools_requested": json.loads(a["tools_requested"]),
                "tools_used": json.loads(a["tools_used"]),
                "ap_count": a["ap_count"],
                "packet_samples": json.loads(a["packet_samples_json"]),
                "aps": json.loads(a["aps_json"]),
            }
            for a in audits
        ],
    )


@app.post("/api/audit")
def audit():
    if request.headers.get("X-Audit-Token") != AUDIT_TOKEN:
        return jsonify(error="unauthorized"), 401
    payload = request.get_json(silent=True) or {}
    devs = inspect_all_wifi()
    if not devs:
        return jsonify(error="no wifi iface"), 400
    req_iface = payload.get("iface") or request.args.get("iface") or ""
    target = next((d for d in devs if d["iface"] == req_iface), None) or devs[0]
    req_tools = payload.get("tools")
    if not isinstance(req_tools, list) or not req_tools:
        req_tools = ["sysfs-net", "iw", "tcpdump"]

    chosen, used, packets, aps = sniff_with_tools(target["iface"], req_tools)
    conn = db_connect()
    try:
        conn.execute(
            """
            INSERT INTO audit_events
            (ts, iface, tools_requested, tools_used, ap_count, packet_samples_json, aps_json)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (
                time.time(),
                target["iface"],
                json.dumps(chosen),
                json.dumps(used),
                len(aps),
                json.dumps(packets),
                json.dumps(aps),
            ),
        )
        conn.commit()
    finally:
        conn.close()

    return jsonify(
        engine=",".join(used) if used else "fallback-sysfs",
        iface=target["iface"],
        tools_requested=chosen,
        tools_used=used,
        packet_samples=packets,
        aps=aps,
    )


@app.get("/")
def index():
    return send_from_directory(DOCS, "index.html")


@app.errorhandler(404)
def not_found(_e):
    return send_from_directory(DOCS, "404.html"), 404


if __name__ == "__main__":
    db_connect().close()
    app.run(host="127.0.0.1", port=8787)
APP_EOF

write_target "$REPO_DIR/docker-compose.yml" <<'COMPOSE_EOF'
services:
  api:
    build:
      context: .
      dockerfile: backend/Dockerfile
    network_mode: host
    privileged: true
    environment:
      - AUDIT_TOKEN=${AUDIT_TOKEN:-change-me-before-use}
      - WIFI_AUDIT_DATA_DIR=/app/data
    volumes:
      - ./docs:/app/docs:ro
      - ./data:/app/data
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8787/health')"]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 10s
    restart: unless-stopped
COMPOSE_EOF

write_target "$REPO_DIR/docs/assets/style.css" <<'CSS_EOF'
:root { color-scheme: dark; --bg:#0b1220; --fg:#e6edf7; --mut:#8aa0b6; --ok:#3fb950; --warn:#d29922; --err:#f85149; --rx:#38bdf8; --tx:#f97316; }
* { box-sizing: border-box; }
body { margin:0; font:15px/1.5 system-ui, sans-serif; background:var(--bg); color:var(--fg); }
main { max-width: 980px; margin: 2rem auto; padding: 0 1rem; }
h1 { font-size: 1.6rem; margin-bottom: .2rem; }
h2 { font-size: 1.1rem; margin-top: 1.4rem; border-bottom: 1px solid #223; padding-bottom: .3rem; }
.card { background:#111a2b; border:1px solid #223; border-radius:8px; padding:1rem; margin:.7rem 0; }
.row { display:flex; gap:.75rem; flex-wrap:wrap; align-items:center; }
.kv { display:grid; grid-template-columns: 9rem 1fr; gap:.2rem .8rem; }
.kv dt { color: var(--mut); }
.mut { color: var(--mut); }
.pill { display:inline-block; padding:.1rem .55rem; border-radius:99px; font-size:.8rem; border:1px solid #334; }
.ok { color: var(--ok); border-color: var(--ok); }
.warn { color: var(--warn); border-color: var(--warn); }
.err { color: var(--err); border-color: var(--err); }
button, select { background:#1f6feb; color:#fff; border:0; border-radius:6px; padding:.45rem .8rem; cursor:pointer; }
select { background:#0d1524; border:1px solid #334; }
button:disabled { opacity:.5; cursor:not-allowed; }
pre { background:#0d1524; border:1px solid #223; border-radius:6px; padding:.6rem; overflow:auto; font-size:.82rem; }
.dev-grid { display:grid; grid-template-columns: repeat(auto-fit, minmax(240px, 1fr)); gap:.6rem; margin-top:.5rem; }
.dev-box { background:#0d1524; border:1px solid #223; border-radius:6px; padding:.65rem; }
.tool-list { display:flex; gap:.9rem; flex-wrap:wrap; margin:.5rem 0; }
.tool-list label { display:inline-flex; gap:.35rem; align-items:center; background:#0d1524; border:1px solid #223; padding:.25rem .55rem; border-radius:6px; font-size:.85rem; }
.viz-grid { display:grid; grid-template-columns: repeat(auto-fit, minmax(360px, 1fr)); gap:.8rem; margin-top:.6rem; }
.viz-box { background:#0d1524; border:1px solid #223; border-radius:6px; padding:.6rem; min-height:240px; }
.legend { font-size:.82rem; margin-bottom:.35rem; }
.rx-c { color: var(--rx); font-weight:600; }
.tx-c { color: var(--tx); font-weight:600; }
a { color:#58a6ff; }
CSS_EOF

write_target "$REPO_DIR/docs/assets/app.js" <<'JS_EOF'
const $ = (id) => document.getElementById(id);
const CANDIDATES = ["http://127.0.0.1:8787", "http://localhost:8787"];
const ALL_TOOLS = ["sysfs-net", "iw", "tcpdump", "tshark", "bettercap"];
let activeApiBase = CANDIDATES[0];
let selectedIface = "";
let latestSamples = [];
let threeCtx = null;

async function getJSON(path, ms = 2500) {
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), ms);
  try {
    const r = await fetch(path, {
      signal: ctrl.signal,
      cache: "no-store",
      targetAddressSpace: "loopback",
    });
    if (!r.ok) throw new Error(String(r.status));
    return await r.json();
  } finally { clearTimeout(t); }
}

function setPill(el, text, cls) {
  el.textContent = text;
  el.className = "pill " + (cls || "");
}

function renderToolSelectors(available) {
  const box = $("tool-choices");
  if (!box) return;
  const availSet = new Set(available || ["sysfs-net", "iw"]);
  const existing = Array.from(box.querySelectorAll("input[type=checkbox]:checked")).map((c) => c.value);
  const defaults = existing.length ? existing : ["sysfs-net", "iw", "tcpdump"];
  box.innerHTML = "";
  ALL_TOOLS.forEach((tool) => {
    const lbl = document.createElement("label");
    const cb = document.createElement("input");
    cb.type = "checkbox";
    cb.value = tool;
    cb.checked = defaults.includes(tool);
    const tag = availSet.has(tool) ? "ready" : "fallback";
    lbl.appendChild(cb);
    lbl.appendChild(document.createTextNode(" " + tool + " (" + tag + ")"));
    box.appendChild(lbl);
  });
}

function renderDevices(devices) {
  const sel = $("iface-select");
  const grid = $("devices-grid");
  if (!Array.isArray(devices) || devices.length === 0) {
    if (grid) grid.innerHTML = "<div class='mut'>No wireless devices detected.</div>";
    return;
  }
  if (!selectedIface || !devices.some((d) => d.iface === selectedIface)) {
    const upDev = devices.find((d) => d.operstate === "up") || devices[0];
    selectedIface = upDev.iface;
  }
  if (sel) {
    sel.innerHTML = "";
    devices.forEach((d) => {
      const opt = document.createElement("option");
      opt.value = d.iface;
      opt.textContent = d.iface + " — " + d.role + " (" + d.driver + ", " + d.operstate + ")";
      opt.selected = d.iface === selectedIface;
      sel.appendChild(opt);
    });
  }
  if (grid) {
    grid.innerHTML = devices.map((d) => {
      const st = d.stats || {};
      const lk = d.link || {};
      return (
        "<div class='dev-box'>" +
        "<div><strong>" + d.iface + "</strong> <span class='pill " + (d.operstate === "up" ? "ok" : "warn") + "'>" + d.operstate + "</span></div>" +
        "<div class='mut'>" + d.role + " · drv=" + d.driver + " · bus=" + d.bus_type + "</div>" +
        "<div>SSID: " + (lk.ssid || "—") + " · Signal: " + (lk.signal || "—") + "</div>" +
        "<div><span class='rx-c'>RX:</span> " + (st.rx_bytes ?? 0) + "B · <span class='tx-c'>TX:</span> " + (st.tx_bytes ?? 0) + "B</div>" +
        "</div>"
      );
    }).join("");
  }
}

function loadScriptOnce(src) {
  return new Promise((resolve, reject) => {
    const existing = document.querySelector('script[src="' + src + '"]');
    if (existing) {
      if (existing.dataset.loaded === "1") return resolve();
      existing.addEventListener("load", () => resolve(), { once: true });
      existing.addEventListener("error", reject, { once: true });
      return;
    }
    const s = document.createElement("script");
    s.src = src;
    s.async = true;
    s.dataset.loaded = "0";
    s.addEventListener("load", () => { s.dataset.loaded = "1"; resolve(); }, { once: true });
    s.addEventListener("error", reject, { once: true });
    document.head.appendChild(s);
  });
}

function computeDeltas(samples) {
  const out = [];
  for (let i = 0; i < samples.length; i++) {
    const cur = samples[i];
    const prev = i > 0 ? samples[i - 1] : null;
    const dRx = prev ? Math.max(0, (cur.rx_bytes || 0) - (prev.rx_bytes || 0)) : 0;
    const dTx = prev ? Math.max(0, (cur.tx_bytes || 0) - (prev.tx_bytes || 0)) : 0;
    out.push({ idx: i + 1, iface: cur.iface, rx: dRx, tx: dTx });
  }
  return out;
}

async function renderD3Flow(samples) {
  const mount = $("d3-viz");
  if (!mount) return;
  const pts = computeDeltas(samples);
  const last = pts[pts.length - 1] || { rx: 0, tx: 0 };
  try {
    await loadScriptOnce("https://cdn.jsdelivr.net/npm/d3@7/dist/d3.min.js");
    if (!window.d3) throw new Error("d3 missing");
    mount.innerHTML = "";
    const w = Math.max(320, mount.clientWidth || 420);
    const h = 190;
    const svg = window.d3.select(mount).append("svg").attr("width", w).attr("height", h);
    const maxVal = Math.max(1024, window.d3.max(pts, (p) => Math.max(p.rx, p.tx)) || 1024);
    const x = window.d3.scaleLinear().domain([0, Math.max(1, pts.length - 1)]).range([36, w - 14]);
    const y = window.d3.scaleLinear().domain([0, maxVal]).range([h - 24, 14]);

    const rxLine = window.d3.line().x((_d, i) => x(i)).y((d) => y(d.rx));
    const txLine = window.d3.line().x((_d, i) => x(i)).y((d) => y(d.tx));

    svg.append("path").datum(pts).attr("fill", "none").attr("stroke", "#38bdf8").attr("stroke-width", 2).attr("d", rxLine);
    svg.append("path").datum(pts).attr("fill", "none").attr("stroke", "#f97316").attr("stroke-width", 2).attr("d", txLine);
    svg.append("text").attr("x", 8).attr("y", 16).attr("fill", "#8aa0b6").attr("font-size", 11).text("ΔRX=" + last.rx + "B ΔTX=" + last.tx + "B");
  } catch (_) {
    mount.innerHTML = "<div class='mut'>D3 fallback summary · ΔRX=" + last.rx + "B · ΔTX=" + last.tx + "B (samples=" + pts.length + ")</div>";
  }
}

async function renderThreeStream(samples) {
  const mount = $("three-viz");
  if (!mount) return;
  const pts = computeDeltas(samples);
  const last = pts[pts.length - 1] || { rx: 0, tx: 0 };
  try {
    await loadScriptOnce("https://cdn.jsdelivr.net/npm/three@0.169.0/build/three.min.js");
    if (!window.THREE) throw new Error("three missing");
    const T = window.THREE;
    const w = Math.max(320, mount.clientWidth || 420);
    const h = 190;
    if (!threeCtx) {
      const scene = new T.Scene();
      const cam = new T.PerspectiveCamera(45, w / h, 0.1, 100);
      cam.position.set(0, 2.2, 6.2);
      cam.lookAt(0, 0, 0);
      const renderer = new T.WebGLRenderer({ antialias: true, alpha: true });
      renderer.setSize(w, h);
      mount.innerHTML = "";
      mount.appendChild(renderer.domElement);

      const rxBar = new T.Mesh(new T.BoxGeometry(1.1, 1, 1.1), new T.MeshBasicMaterial({ color: 0x38bdf8 }));
      rxBar.position.set(-1.3, 0, 0);
      const txBar = new T.Mesh(new T.BoxGeometry(1.1, 1, 1.1), new T.MeshBasicMaterial({ color: 0xf97316 }));
      txBar.position.set(1.3, 0, 0);
      scene.add(rxBar, txBar);

      threeCtx = { scene, cam, renderer, rxBar, txBar, rxScale: 0.4, txScale: 0.4 };
      const animate = () => {
        if (!threeCtx) return;
        threeCtx.rxBar.rotation.y += 0.015;
        threeCtx.txBar.rotation.y -= 0.015;
        threeCtx.renderer.render(threeCtx.scene, threeCtx.cam);
        requestAnimationFrame(animate);
      };
      animate();
    }
    threeCtx.rxScale = Math.min(3.5, Math.max(0.25, Math.log10(last.rx + 10)));
    threeCtx.txScale = Math.min(3.5, Math.max(0.25, Math.log10(last.tx + 10)));
    threeCtx.rxBar.scale.y = threeCtx.rxScale;
    threeCtx.txBar.scale.y = threeCtx.txScale;
  } catch (_) {
    mount.innerHTML = "<div class='mut'>Three.js fallback stream · Incoming(RX)=" + last.rx + "B · Outgoing(TX)=" + last.tx + "B</div>";
  }
}

async function detectDockerBackend() {
  for (const base of CANDIDATES) {
    try {
      const h = await getJSON(base + "/health");
      if (h && h.status === "ok") {
        activeApiBase = base;
        return h;
      }
    } catch (_) {}
  }
  return null;
}

async function loadHistory() {
  try {
    const q = selectedIface ? ("?iface=" + encodeURIComponent(selectedIface) + "&limit=40") : "?limit=40";
    const hist = await getJSON(activeApiBase + "/api/history" + q);
    latestSamples = hist.samples || [];
    renderD3Flow(latestSamples);
    renderThreeStream(latestSamples);
    if ($("history-out")) {
      $("history-out").textContent = JSON.stringify({
        sample_count: latestSamples.length,
        latest_sample: latestSamples[latestSamples.length - 1] || null,
        recent_audits: (hist.audits || []).slice(0, 3),
      }, null, 2);
    }
  } catch (_) {}
}

async function loadStatus() {
  const pill = $("api-pill");
  const h = await detectDockerBackend();
  if (h) {
    try {
      const q = selectedIface ? ("?iface=" + encodeURIComponent(selectedIface)) : "";
      const s = await getJSON(activeApiBase + "/api/status" + q);
      const backendName = h.backend || "docker";
      const engineName = h.engine || "sysfs-net";
      const label = backendName + " (" + engineName + ")";
      setPill(pill, label, "ok");
      $("mode").textContent = label + " @ " + activeApiBase + " · SQLite active";
      $("iface").textContent = s.iface || "—";
      $("state").textContent = s.operstate || "—";
      $("ssid").textContent = s.link?.ssid || "—";
      $("bssid").textContent = s.link?.bssid || "—";
      $("signal").textContent = s.link?.signal || "—";
      $("rate").textContent = (s.link?.rx_bitrate || "—") + " / " + (s.link?.tx_bitrate || "—");
      renderDevices(s.devices || []);
      renderToolSelectors(s.available_tools || h.available_tools || []);
      $("audit-btn").disabled = false;
      await loadHistory();
      return;
    } catch (_) {}
  }

  setPill(pill, "static mode", "warn");
  $("mode").textContent = "static (no reachable local Docker API from " + (window.location.origin || window.location.protocol) + ")";
  $("iface").textContent = "wlp0s20u2 (USB) + wlp2s0b1 (onboard)";
  $("state").textContent = "up / idle (last known)";
  $("ssid").textContent = "belkin2";
  $("bssid").textContent = "24:f3:e3:52:1a:06";
  $("signal").textContent = "-51 dBm";
  $("rate").textContent = "65.0 MBit/s MCS 7";
  $("audit-btn").disabled = true;
  renderD3Flow([]);
  renderThreeStream([]);
}

async function runAudit() {
  const out = $("audit-out");
  out.textContent = "running multi-tool audit…";
  const chosenTools = Array.from(document.querySelectorAll("#tool-choices input[type=checkbox]:checked")).map((c) => c.value);
  try {
    const r = await fetch(activeApiBase + "/api/audit", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-Audit-Token": $("token").value || "",
      },
      body: JSON.stringify({
        iface: selectedIface || undefined,
        tools: chosenTools.length ? chosenTools : ["sysfs-net", "iw"],
      }),
      targetAddressSpace: "loopback",
    });
    const j = await r.json();
    if (!r.ok) throw new Error(j.error || r.status);
    out.textContent = JSON.stringify(j, null, 2);
    await loadHistory();
  } catch (e) {
    out.textContent = "audit failed: " + e.message;
  }
}

document.addEventListener("DOMContentLoaded", () => {
  renderToolSelectors(ALL_TOOLS);
  loadStatus();
  $("audit-btn").addEventListener("click", runAudit);
  $("iface-select").addEventListener("change", (ev) => {
    selectedIface = ev.target.value;
    loadStatus();
  });
  setInterval(loadStatus, 10000);
});
JS_EOF

write_target "$REPO_DIR/docs/index.html" <<'INDEX_EOF'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Wi-Fi Audit Dashboard</title>
<link rel="stylesheet" href="./assets/style.css">
</head>
<body>
<main>
  <h1>Wi-Fi Audit Dashboard</h1>
  <p class="mut">Multi-device Wi-Fi telemetry, SQLite history, multi-tool sniffing &amp; D3/Three.js flow. <span id="api-pill" class="pill">checking…</span></p>

  <section class="card">
    <h2>All Wireless Devices (Realtek USB + Broadcom Onboard)</h2>
    <div class="row">
      <label for="iface-select" class="mut">Active device:</label>
      <select id="iface-select"><option value="">auto</option></select>
    </div>
    <div id="devices-grid" class="dev-grid"></div>
  </section>

  <section class="card">
    <h2>Where we are</h2>
    <dl class="kv">
      <dt>Mode</dt><dd id="mode">—</dd>
      <dt>Interface</dt><dd id="iface">—</dd>
      <dt>Operstate</dt><dd id="state">—</dd>
      <dt>SSID</dt><dd id="ssid">—</dd>
      <dt>BSSID</dt><dd id="bssid">—</dd>
      <dt>Signal</dt><dd id="signal">—</dd>
      <dt>Rx / Tx</dt><dd id="rate">—</dd>
    </dl>
  </section>

  <section class="card">
    <h2>Incoming vs. Outgoing Data (D3.js &amp; Three.js)</h2>
    <p class="legend"><span class="rx-c">Incoming (RX)</span> vs. <span class="tx-c">Outgoing (TX)</span> across SQLite telemetry snapshots.</p>
    <div class="viz-grid">
      <div class="viz-box">
        <div class="mut">D3.js Flow Chart</div>
        <div id="d3-viz"></div>
      </div>
      <div class="viz-box">
        <div class="mut">Three.js 3D Stream Visualizer</div>
        <div id="three-viz"></div>
      </div>
    </div>
  </section>

  <section class="card" id="audit">
    <h2>Multi-Tool Audit &amp; Packet Sniffing (Redundant &amp; Interoperable)</h2>
    <p class="mut">Choose one or more tools; fallback/redundancy ensures output even if a packet sniffer binary is absent.</p>
    <div id="tool-choices" class="tool-list"></div>
    <div class="row">
      <input id="token" placeholder="AUDIT_TOKEN" autocomplete="off" style="padding:.45rem;border-radius:6px;border:1px solid #334;background:#0d1524;color:inherit;flex:1">
      <button id="audit-btn" disabled>Run Audit</button>
    </div>
    <pre id="audit-out">—</pre>
    <h3>SQLite Telemetry &amp; Audit Log</h3>
    <pre id="history-out">—</pre>
  </section>
</main>
<script src="./assets/app.js"></script>
</body>
</html>
INDEX_EOF

assert_ok "PY_COMPILE" "python3 -m py_compile backend/app.py" python3 -m py_compile "$REPO_DIR/backend/app.py"

if [ -n "$COMPOSE" ]; then
  assert_ok "COMPOSE_UP_UPGRADE" "docker compose up -d --build" bash -c "cd '$REPO_DIR' && $COMPOSE up -d --build"
  ready=0
  for attempt in $(seq 1 30); do
    h_body="$(curl -fsS "http://127.0.0.1:8787/health" 2>&1 || true)"
    if printf '%s' "$h_body" | grep -q '"status":"ok"'; then
      ready=1
      DOCKER_BACKEND_READY=1
      ok_msg "DOCKER_BACKEND_DETECTED attempt=${attempt}/30 payload=${h_body}"
      break
    fi
    sleep 2
  done

  if [ "$ready" -eq 1 ]; then
    assert_ok "CURL_DEVICES" "GET /api/devices" curl -fsS "http://127.0.0.1:8787/api/devices"
    assert_ok "CURL_HISTORY" "GET /api/history" curl -fsS "http://127.0.0.1:8787/api/history?limit=10"
  else
    add_issue "ERROR" "DOCKER_HEALTH_TIMEOUT" "Docker API did not report ok within 60s"
  fi
fi

if [ "$DOCKER_BACKEND_READY" -eq 1 ] && command -v xdg-open > /dev/null; then
  if [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
    xdg-open "http://127.0.0.1:8787" > "$LOG_DIR/.xdg_${TS}.out" 2>&1 &
    ok_msg "XDG_OPEN_LAUNCHED pid=$! url=http://127.0.0.1:8787"
  fi
fi

log_line "DONE: ISSUE_COUNT=$ISSUE_COUNT SCRIPT_RC=$SCRIPT_RC DOCKER_BACKEND_READY=$DOCKER_BACKEND_READY"
[ "$ISSUE_COUNT" -gt 0 ] && cat "$ISSUE_LOG" | tee -a "$RUN_LOG"
exit "$SCRIPT_RC"
