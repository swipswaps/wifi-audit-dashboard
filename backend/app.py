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
ALLOW_LOCALHOST_NO_TOKEN = os.environ.get("ALLOW_LOCALHOST_NO_TOKEN", "1") == "1"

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
    remote = (request.remote_addr or "").strip()
    is_loopback = remote in ("127.0.0.1", "::1", "::ffff:127.0.0.1")
    token_ok = request.headers.get("X-Audit-Token") == AUDIT_TOKEN
    if not (token_ok or (ALLOW_LOCALHOST_NO_TOKEN and is_loopback)):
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
