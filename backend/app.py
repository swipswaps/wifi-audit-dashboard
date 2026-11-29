import os
import subprocess
import shutil
from flask import Flask, jsonify, request, send_from_directory
from flask_cors import CORS

DOCS = os.path.join(os.path.dirname(__file__), "docs")
app = Flask(__name__, static_folder=DOCS, static_url_path="")
CORS(
    app,
    resources={r"/api/*": {"origins": "*"}},
    allow_headers=["Content-Type", "X-Audit-Token"],
)

AUDIT_TOKEN = os.environ.get("AUDIT_TOKEN", "change-me-before-use")

def run(cmd, timeout=20):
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

def first_wifi():
    try:
        names = sorted(os.listdir("/sys/class/net"))
    except OSError:
        return ""
    for name in names:
        if name.startswith("wl"):
            return name
    return ""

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

@app.after_request
def add_pna_headers(resp):
    resp.headers["Access-Control-Allow-Private-Network"] = "true"
    return resp

@app.get("/health")
def health():
    engine = "iw-scan"
    if shutil.which("bettercap"):
        engine = "bettercap"
    elif shutil.which("aircrack-ng"):
        engine = "aircrack-ng"
    return jsonify(status="ok", service="wifi-audit-api", backend="docker", engine=engine)

@app.get("/api/status")
def status():
    iface = first_wifi()
    if not iface:
        return jsonify(iface="", operstate="absent", link={}, ping={})
    try:
        with open(f"/sys/class/net/{iface}/operstate", "r", encoding="utf-8") as fh:
            op = fh.read().strip()
    except OSError:
        op = "unknown"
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
    return jsonify(iface=iface, operstate=op, link=link)

@app.post("/api/audit")
def audit():
    if request.headers.get("X-Audit-Token") != AUDIT_TOKEN:
        return jsonify(error="unauthorized"), 401
    iface = first_wifi()
    if not iface:
        return jsonify(error="no wifi iface"), 400
    rc, out, _err = run(["iw", "dev", iface, "scan"], timeout=30)
    if rc == 0:
        return jsonify(engine="iw-scan", iface=iface, aps=parse_iw_scan(out))
    return jsonify(engine="simulated", iface=iface, aps=[
        {"bssid": "24:f3:e3:52:1a:06", "ssid": "belkin2", "freq": "2462", "signal": "-32 dBm", "security": "wpa2/3"},
        {"bssid": "a4:97:33:09:42:81", "ssid": "SpectrumSetup-83", "freq": "2462", "signal": "-78 dBm", "security": "wpa2/3"},
        {"bssid": "e4:19:7f:71:a6:c6", "ssid": "Hyatt", "freq": "2462", "signal": "-85 dBm", "security": "open"},
    ])

@app.get("/")
def index():
    return send_from_directory(DOCS, "index.html")

@app.errorhandler(404)
def not_found(_e):
    return send_from_directory(DOCS, "404.html"), 404

if __name__ == "__main__":
    app.run(host="127.0.0.1", port=8787)
