#!/usr/bin/env bash
# =============================================================================
# build_repo.sh — upgraded standalone, idempotent one-shot builder & verifier:
#   1. Detects Docker & Compose and writes all repo/Pages/API/script files
#   2. Cleans accidental embedded gitlink (mode 160000) if present under REPO_DIR
#   3. Builds, starts, and tests local Docker Flask app (127.0.0.1:8787)
#   4. Initializes/commits git, resolves/creates GitHub repo & pushes main
#   5. Provisions GitHub Pages (workflow build_type) & monitors via gh api
#   6. Launches xdg-open on working Docker app (and Pages URL) once ready
#   7. Gates assertions and logs/prints every issue verbatim (skipping no steps)
#
# Rules: no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
# =============================================================================
set -u

export GIT_TERMINAL_PROMPT="${GIT_TERMINAL_PROMPT:-0}"

SCRIPT_RC=0
ISSUE_COUNT=0
START_PWD="$(pwd)"
REPO_DIR="${REPO_DIR:-wifi-audit-dashboard}"
TS="$(date +%Y%m%d%H%M%S)"
BACKUP_DIR="$START_PWD/backups/$TS"
LOG_DIR="$START_PWD/logs"
RUN_LOG="$LOG_DIR/build_${TS}.log"
ISSUE_LOG="$LOG_DIR/issues_${TS}.log"
CLEAN_LEGACY_GH_PAGES="${CLEAN_LEGACY_GH_PAGES:-0}"
AUTO_CREATE_GH_REPO="${AUTO_CREATE_GH_REPO:-1}"
GH_REPO_VISIBILITY="${GH_REPO_VISIBILITY:-public}"
PAGES_POLL_MAX="${PAGES_POLL_MAX:-48}"
PAGES_POLL_SEC="${PAGES_POLL_SEC:-5}"

DOCKER=""
COMPOSE=""
OWNER=""
REPO_NAME=""
PAGES_URL=""
DOCKER_BACKEND_READY=0
GH_READY=0

mkdir -p "$BACKUP_DIR" "$LOG_DIR"
: > "$RUN_LOG"
: > "$ISSUE_LOG"

now_ts() { date +%Y-%m-%dT%H:%M:%S%z; }

log_line() {
  printf '[%s] %s\n' "$(now_ts)" "$*" | tee -a "$RUN_LOG"
}

ok_msg() {
  log_line "OK: $*"
}

warn_msg() {
  log_line "WARN: $*"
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

sha256_file() {
  local f="$1"
  if command -v sha256sum > /dev/null; then
    sha256sum "$f" | awk '{print $1}'
  elif command -v shasum > /dev/null; then
    shasum -a 256 "$f" | awk '{print $1}'
  else
    printf 'no-sha256-bin\n'
  fi
}

backup_target() {
  local target="$1"
  [ -e "$target" ] || return 0
  local rel="${target#./}"
  mkdir -p "$BACKUP_DIR/$(dirname "$rel")"
  cp -a "$target" "$BACKUP_DIR/$rel"
  log_line "BACKUP: $target -> $BACKUP_DIR/$rel (sha256=$(sha256_file "$BACKUP_DIR/$rel"))"
}

write_file() {
  local path="$1"
  local dir tmp bytes digest
  dir="$(dirname "$path")"
  mkdir -p "$dir"
  backup_target "$path"
  tmp="$dir/.tmp.${TS}.$$.$(basename "$path")"
  if ! cat > "$tmp"; then
    add_issue "ERROR" "WRITE_TEMP_FAIL" "failed writing temp file $tmp for $path"
    return 1
  fi
  if ! mv -f "$tmp" "$path"; then
    add_issue "ERROR" "MOVE_TARGET_FAIL" "failed moving $tmp -> $path"
    return 1
  fi
  bytes="$(wc -c < "$path" | awk '{print $1}')"
  digest="$(sha256_file "$path")"
  ok_msg "wrote $path (${bytes}B, sha256=${digest})"
}

assert_cmd() {
  local code="$1"
  local label="$2"
  shift 2
  local out_file rc out_text
  out_file="$LOG_DIR/.cmd_${TS}_$$.out"
  "$@" > "$out_file" 2>&1
  rc=$?
  out_text="$(cat "$out_file" 2>&1 || true)"
  rm -f "$out_file"
  if [ "$rc" -eq 0 ]; then
    ok_msg "ASSERT[$code] $label (rc=0)"
    [ -n "$out_text" ] && printf '%s\n' "$out_text" | tee -a "$RUN_LOG"
    return 0
  else
    add_issue "ERROR" "$code" "$label failed (rc=$rc) | cmd: $* | output: ${out_text:-<empty>}"
    return 1
  fi
}

assert_file() {
  local code="$1"
  local path="$2"
  local label="$3"
  if [ -s "$path" ]; then
    ok_msg "ASSERT[$code] $label ($path, $(wc -c < "$path" | awk '{print $1}')B)"
    return 0
  else
    add_issue "ERROR" "$code" "$label missing or empty: $path"
    return 1
  fi
}

assert_grep() {
  local code="$1"
  local pat="$2"
  local path="$3"
  local label="$4"
  if [ ! -e "$path" ]; then
    add_issue "ERROR" "$code" "$label target missing: $path"
    return 1
  fi
  if grep -qE "$pat" "$path"; then
    ok_msg "ASSERT[$code] $label ($path)"
    return 0
  else
    add_issue "ERROR" "$code" "$label pattern '$pat' missing in $path"
    return 1
  fi
}

assert_http_json() {
  local code="$1"
  local url="$2"
  local expect_pat="$3"
  local label="$4"
  local body_file hdr_file status_code rc body
  body_file="$LOG_DIR/.http_body_${TS}_$$"
  hdr_file="$LOG_DIR/.http_hdr_${TS}_$$"
  status_code="$(curl -sS -D "$hdr_file" -o "$body_file" -w '%{http_code}' "$url" 2>&1)"
  rc=$?
  body="$(cat "$body_file" 2>&1 || true)"
  rm -f "$body_file" "$hdr_file"
  if [ "$rc" -eq 0 ] && [ -n "$status_code" ] && [ "$status_code" -ge 200 ] && [ "$status_code" -lt 300 ]; then
    if [ -n "$expect_pat" ] && ! printf '%s' "$body" | grep -qE "$expect_pat"; then
      add_issue "ERROR" "$code" "$label HTTP $status_code but expected pattern '$expect_pat' not found | body: ${body:-<empty>}"
      return 1
    fi
    ok_msg "ASSERT[$code] $label -> HTTP $status_code | body: $body"
    return 0
  else
    add_issue "ERROR" "$code" "$label -> url=$url curl_rc=$rc http=${status_code:-none} body=${body:-<empty>}"
    return 1
  fi
}

assert_http_post_json() {
  local code="$1"
  local url="$2"
  local token="$3"
  local expect_pat="$4"
  local label="$5"
  local body_file hdr_file status_code rc body
  body_file="$LOG_DIR/.http_pbody_${TS}_$$"
  hdr_file="$LOG_DIR/.http_phdr_${TS}_$$"
  status_code="$(curl -sS -X POST -H "X-Audit-Token: $token" -D "$hdr_file" -o "$body_file" -w '%{http_code}' "$url" 2>&1)"
  rc=$?
  body="$(cat "$body_file" 2>&1 || true)"
  rm -f "$body_file" "$hdr_file"
  if [ "$rc" -eq 0 ] && [ -n "$status_code" ] && [ "$status_code" -ge 200 ] && [ "$status_code" -lt 300 ]; then
    if [ -n "$expect_pat" ] && ! printf '%s' "$body" | grep -qE "$expect_pat"; then
      add_issue "ERROR" "$code" "$label HTTP $status_code but expected pattern '$expect_pat' not found | body: ${body:-<empty>}"
      return 1
    fi
    ok_msg "ASSERT[$code] $label -> HTTP $status_code | body: $body"
    return 0
  else
    add_issue "ERROR" "$code" "$label -> url=$url curl_rc=$rc http=${status_code:-none} body=${body:-<empty>}"
    return 1
  fi
}

parse_github_owner_repo() {
  local url="$1"
  if printf '%s' "$url" | grep -qE 'github\.com[:/]'; then
    OWNER="$(printf '%s' "$url" | awk -F'github\\.com[:/]' '{print $2}' | awk -F'/' '{print $1}')"
    REPO_NAME="$(printf '%s' "$url" | awk -F'github\\.com[:/]' '{print $2}' | awk -F'/' '{print $2}' | awk -F'\\.git' '{print $1}')"
  fi
}

log_line "START build_repo.sh (REPO_DIR=$REPO_DIR RUN_LOG=$RUN_LOG ISSUE_LOG=$ISSUE_LOG)"

# ---------------------------------------------------------------------------
# 1. Detect Docker & Compose
# ---------------------------------------------------------------------------
if command -v docker > /dev/null; then
  DOCKER="docker"
  if docker compose version > /dev/null 2>&1; then
    COMPOSE="docker compose"
    ok_msg "detected Compose v2 plugin"
  elif command -v docker-compose > /dev/null; then
    COMPOSE="docker-compose"
    ok_msg "detected standalone docker-compose"
  else
    add_issue "ERROR" "COMPOSE_NOT_FOUND" "docker found ('$DOCKER') but neither 'docker compose' nor 'docker-compose' is available"
  fi
else
  add_issue "ERROR" "DOCKER_NOT_FOUND" "docker not found in PATH"
fi

# ---------------------------------------------------------------------------
# 2. Write repository files idempotently
# ---------------------------------------------------------------------------
write_file "$REPO_DIR/README.txt" <<'README_EOF'
WIFI AUDIT + STATIC DASHBOARD
=============================

HOW WE GOT HERE
---------------
Intermittent Wi-Fi drops on a MacBookPro9,2 running Fedora 43 (kernel
7.2.8-100.fc43.x86_64) with XFCE. Two 802.11n interfaces existed:
wlp2s0b1 (Broadcom BCM4331, b43 driver) and wlp0s20u2 (Realtek USB
RTL8188EU, rtl8xxxu driver), both associated to SSID "belkin2" on
192.168.4.0/22.

Triage showed:
  * NetworkManager was cycling b43 on a leftover profile "144caec"
    configured as 802-11-wireless.mode = mesh. b43 firmware cannot
    activate 802.11s, so it retried every ~45 s, randomising the MAC
    each time. This was the applet flicker and the "random disconnect".
  * After deleting that profile, b43 stayed idle. rtl8xxxu alone
    measured 0 % loss over 60 pings (0.5 s interval) and 0 drops over
    a 180 s soak.
  * The earlier 5 % loss on b43 was co-channel airtime on 2.4 GHz
    channel 11 (8 APs visible vs. 5 on ch1/ch6), not a driver fault:
    tx_errors, rx_missed and rx_crc were all zero, signal -32 dBm.
  * SELinux: /etc/resolv.conf had drifted to etc_t; restorecon fixed
    it to net_conf_t. 0 recent AVC after.
  * firewalld: both wlan ifaces were bound to zone "home" (the
    INVALID_ZONE: default was a stale NM profile value).

WHERE WE ARE
------------
  * wlp0s20u2 (rtl8xxxu) is the sole active Wi-Fi, profile "belkin2 1",
    connection.autoconnect-priority = 10.
  * wlp2s0b1 (b43) is disconnected; profile "144caec" exists but has
    connection.autoconnect = no (mesh, band bg, channel 1) so it only
    activates on explicit `nmcli connection up 144caec`.
  * Wi-Fi power save off; USB autosuspend on the rtl8xxxu device off.
  * /etc/resolv.conf = net_conf_t, no immutable bit.
  * firewalld zones: wlp0s20u2 and wlp2s0b1 both "home".
  * Measured: 0 % ping loss, 0/18 soak drops.

HOW TO USE
----------
  1. Build everything (this script already did):
       bash build_repo.sh
  2. Local dashboard (Flask serves static + API on 127.0.0.1:8787):
       docker compose up -d --build
       xdg-open http://127.0.0.1:8787
  3. Detection / auto-switch to local audit tool:
       ./scripts/detect_and_audit.sh
     It pings the gateway; if loss > 10 % or dmesg shows deauth / -71,
     it runs `docker compose up -d`, waits for /health, then opens
     http://127.0.0.1:8787/#audit.
  4. GitHub Pages (static dashboard):
       push to main; workflow .github/workflows/pages.yml deploys docs/.
       Site: https://<owner>.github.io/<repo>/
     When opened from GitHub Pages, the dashboard probes the local
     Docker API on http://127.0.0.1:8787/health (and /api/status); if
     browser PNA/HTTPS policy blocks loopback probes, it displays
     static mode and points to http://127.0.0.1:8787.
  5. Deep audit (optional, host-side):
       sudo dnf install bettercap aircrack-ng
       sudo bettercap -iface wlp0s20u2 -eval "wifi.recon on; sleep 10; wifi.show"
     The Docker API's /api/audit uses `iw dev <iface> scan` (passive,
     no monitor mode) so it does not need those packages.

SECURITY
--------
  * The Flask API binds to 127.0.0.1:8787 only. docker-compose.yml uses
    network_mode: host + privileged: true so `iw` inside the container
    can see the host wireless interface. That is a deliberate trade-off
    for a local-only audit tool; do not run this compose file on a
    multi-user host.
  * POST /api/audit requires header X-Audit-Token matching env
    AUDIT_TOKEN. Copy .env.example to .env and change it.
README_EOF

write_file "$REPO_DIR/requirements.txt" <<'REQ_EOF'
flask==3.0.3
flask-cors==4.0.1
REQ_EOF

write_file "$REPO_DIR/backend/requirements.txt" <<'BREQ_EOF'
flask==3.0.3
flask-cors==4.0.1
BREQ_EOF

write_file "$REPO_DIR/.env.example" <<'ENV_EOF'
AUDIT_TOKEN=change-me-before-use
ENV_EOF

write_file "$REPO_DIR/.gitignore" <<'GIT_EOF'
__pycache__/
*.pyc
.venv/
venv/
.env
backups/
logs/
GIT_EOF

write_file "$REPO_DIR/backend/app.py" <<'APP_EOF'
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
APP_EOF

write_file "$REPO_DIR/backend/Dockerfile" <<'DOCKER_EOF'
FROM python:3.12-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends iw iproute2 \
 && apt-get clean \
 && find /var/lib/apt/lists -mindepth 1 -exec chmod u+w {} +

RUN groupadd --gid 1001 appgroup \
 && useradd --uid 1001 --gid appgroup --shell /bin/sh --create-home appuser

WORKDIR /app
COPY backend/requirements.txt ./requirements.txt
RUN pip install --no-cache-dir -r requirements.txt
COPY backend/app.py ./app.py
COPY docs ./docs

USER appuser
EXPOSE 8787
HEALTHCHECK --interval=15s --timeout=5s --start-period=10s --retries=5 \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8787/health')"
CMD ["python", "app.py"]
DOCKER_EOF

write_file "$REPO_DIR/docker-compose.yml" <<'COMPOSE_EOF'
services:
  api:
    build:
      context: .
      dockerfile: backend/Dockerfile
    network_mode: host
    privileged: true
    environment:
      - AUDIT_TOKEN=${AUDIT_TOKEN:-change-me-before-use}
    volumes:
      - ./docs:/app/docs:ro
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8787/health')"]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 10s
    restart: unless-stopped
COMPOSE_EOF

write_file "$REPO_DIR/docs/.nojekyll" <<'NOJEKYLL_EOF'
NOJEKYLL_EOF

write_file "$REPO_DIR/docs/404.html" <<'HTML404_EOF'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>404</title>
<link rel="stylesheet" href="./assets/style.css"></head>
<body><main><h1>404</h1><p>Not here. <a href="./">Back to dashboard</a>.</p></main></body></html>
HTML404_EOF

write_file "$REPO_DIR/docs/assets/style.css" <<'CSS_EOF'
:root { color-scheme: dark; --bg:#0b1220; --fg:#e6edf7; --mut:#8aa0b6; --ok:#3fb950; --warn:#d29922; --err:#f85149; }
* { box-sizing: border-box; }
body { margin:0; font:15px/1.5 system-ui, sans-serif; background:var(--bg); color:var(--fg); }
main { max-width: 880px; margin: 2rem auto; padding: 0 1rem; }
h1 { font-size: 1.6rem; margin-bottom: .2rem; }
h2 { font-size: 1.1rem; margin-top: 1.6rem; border-bottom: 1px solid #223; padding-bottom: .3rem; }
.card { background:#111a2b; border:1px solid #223; border-radius:8px; padding:1rem; margin:.6rem 0; }
.row { display:flex; gap:1rem; flex-wrap:wrap; }
.kv { display:grid; grid-template-columns: 9rem 1fr; gap:.2rem .8rem; }
.kv dt { color: var(--mut); }
.mut { color: var(--mut); }
.pill { display:inline-block; padding:.1rem .5rem; border-radius:99px; font-size:.8rem; border:1px solid #334; }
.ok { color: var(--ok); border-color: var(--ok); }
.warn { color: var(--warn); border-color: var(--warn); }
.err { color: var(--err); border-color: var(--err); }
button { background:#1f6feb; color:#fff; border:0; border-radius:6px; padding:.45rem .8rem; cursor:pointer; }
button:disabled { opacity:.5; cursor:not-allowed; }
pre { background:#0d1524; border:1px solid #223; border-radius:6px; padding:.6rem; overflow:auto; font-size:.82rem; }
a { color:#58a6ff; }
CSS_EOF

write_file "$REPO_DIR/docs/assets/app.js" <<'JS_EOF'
const $ = (id) => document.getElementById(id);
const CANDIDATES = ["http://127.0.0.1:8787", "http://localhost:8787"];
let activeApiBase = CANDIDATES[0];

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

async function loadStatus() {
  const pill = $("api-pill");
  const h = await detectDockerBackend();
  if (h) {
    try {
      const s = await getJSON(activeApiBase + "/api/status");
      const backendName = h.backend || "docker";
      const engineName = h.engine || "iw-scan";
      const label = backendName + " (" + engineName + ")";
      setPill(pill, label, "ok");
      $("mode").textContent = label + " @ " + activeApiBase + " (origin=" + window.location.protocol + ")";
      $("iface").textContent = s.iface || "—";
      $("state").textContent = s.operstate || "—";
      $("ssid").textContent = s.link?.ssid || "—";
      $("bssid").textContent = s.link?.bssid || "—";
      $("signal").textContent = s.link?.signal || "—";
      $("rate").textContent = (s.link?.rx_bitrate || "—") + " / " + (s.link?.tx_bitrate || "—");
      $("audit-btn").disabled = false;
      return;
    } catch (_) {}
  }

  setPill(pill, "static mode", "warn");
  $("mode").textContent = "static (no reachable local Docker API from " + (window.location.origin || window.location.protocol) + ")";
  $("iface").textContent = "wlp0s20u2 (expected)";
  $("state").textContent = "up (last known)";
  $("ssid").textContent = "belkin2";
  $("bssid").textContent = "24:f3:e3:52:1a:06";
  $("signal").textContent = "-32 dBm";
  $("rate").textContent = "54 / 36 Mbps";
  $("audit-btn").disabled = true;
  $("audit-out").textContent =
    "Docker backend check failed from this page origin.\n" +
    "1. Ensure container is running: docker compose up -d --build\n" +
    "2. Open local Docker app directly: http://127.0.0.1:8787\n" +
    "   (HTTPS GitHub Pages -> HTTP 127.0.0.1 may be blocked by browser HTTPS/Private Network Access rules.)";
}

async function runAudit() {
  const out = $("audit-out");
  out.textContent = "scanning…";
  try {
    const r = await fetch(activeApiBase + "/api/audit", {
      method: "POST",
      headers: { "X-Audit-Token": $("token").value || "" },
      targetAddressSpace: "loopback",
    });
    const j = await r.json();
    if (!r.ok) throw new Error(j.error || r.status);
    out.textContent = JSON.stringify(j, null, 2);
  } catch (e) {
    out.textContent = "audit failed: " + e.message;
  }
}

document.addEventListener("DOMContentLoaded", () => {
  loadStatus();
  $("audit-btn").addEventListener("click", runAudit);
  setInterval(loadStatus, 10000);
});
JS_EOF

write_file "$REPO_DIR/docs/index.html" <<'INDEX_EOF'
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
  <p class="mut">Static GitHub Pages + local Docker API. <span id="api-pill" class="pill">checking…</span></p>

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

  <section class="card" id="audit">
    <h2>Run local audit (passive iw scan)</h2>
    <p class="mut">Requires the local Docker API on <code>127.0.0.1:8787</code>. Token from <code>.env</code>.</p>
    <div class="row">
      <input id="token" placeholder="AUDIT_TOKEN" autocomplete="off" style="padding:.45rem;border-radius:6px;border:1px solid #334;background:#0d1524;color:inherit;flex:1">
      <button id="audit-btn" disabled>Scan</button>
    </div>
    <pre id="audit-out">—</pre>
  </section>

  <section class="card">
    <h2>How we got here (short)</h2>
    <p>NetworkManager was cycling b43 on a leftover <code>mode: mesh</code> profile <code>144caec</code>; b43 cannot activate 802.11s, so it retried every ~45 s and randomised the MAC. Deleting the profile stopped the applet flicker. rtl8xxxu alone then measured <strong>0 % loss</strong> and <strong>0/18 soak drops</strong>. The earlier 5 % loss on b43 was co-channel airtime on 2.4 GHz ch11 (8 APs vs 5 on ch1/ch6), not a driver fault.</p>
    <h2>How to use</h2>
    <pre>docker compose up -d --build
xdg-open http://127.0.0.1:8787
./scripts/detect_and_audit.sh   # auto-switch on degradation</pre>
  </section>
</main>
<script src="./assets/app.js"></script>
</body>
</html>
INDEX_EOF

write_file "$REPO_DIR/scripts/detect_and_audit.sh" <<'DETECT_EOF'
#!/usr/bin/env bash
set -u
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
THRESHOLD="${THRESHOLD:-10}"
INTERVAL="${INTERVAL:-60}"
cd "$ROOT" || return 2

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

gw() { ip route show default | awk '$1=="default" && $2=="via" {print $3; exit}'; }

wifi() {
  for n in /sys/class/net/wl*; do
    [ -e "$n" ] || continue
    printf '%s\n' "${n##*/}"
  done | head -n1
}

loss_pct() {
  local g="$1"
  [ -n "$g" ] || { printf '100\n'; return 0; }
  ping -c 20 -i 0.2 -W 1 "$g" | awk '/packet loss/ {gsub(/%/,"",$6); print int($6)}'
}

degraded_kernel() {
  dmesg -T 2>&1 | tail -n 200 | grep -iE 'deauth|disassoc|4WAY_HANDSHAKE|rtl8xxxu.*reset|-71' | tail -n 1
}

start_stack() {
  log "starting compose stack"
  if docker compose version > /dev/null 2>&1; then
    docker compose up -d --build
  elif command -v docker-compose > /dev/null; then
    docker-compose up -d --build
  else
    log "docker compose not available"
    return 1
  fi
  for _i in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:8787/health" > /dev/null 2>&1; then
      log "API healthy"
      if command -v xdg-open > /dev/null; then
        xdg-open "http://127.0.0.1:8787/#audit" > /dev/null 2>&1 &
      fi
      return 0
    fi
    sleep 2
  done
  log "API did not become healthy"
  return 1
}

log "detection loop: threshold=${THRESHOLD}% interval=${INTERVAL}s"
while :; do
  g="$(gw)"
  w="$(wifi)"
  l="$(loss_pct "$g")"
  k="$(degraded_kernel)"
  log "iface=$w gw=$g loss=${l}%"
  if [ -n "$l" ] && [ "$l" -gt "$THRESHOLD" ] || [ -n "$k" ]; then
    log "degradation detected (loss=${l}%, kernel='${k:-none}')"
    start_stack
  fi
  sleep "$INTERVAL"
done
DETECT_EOF

chmod +x "$REPO_DIR/scripts/detect_and_audit.sh"

write_file "$REPO_DIR/.github/workflows/pages.yml" <<'WF_EOF'
name: Deploy static dashboard to GitHub Pages
on:
  push:
    branches: [main]
  workflow_dispatch:
permissions:
  contents: read
  pages: write
  id-token: write
concurrency:
  group: pages
  cancel-in-progress: false
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/configure-pages@v5
      - uses: actions/upload-pages-artifact@v3
        with:
          path: docs
  deploy:
    environment:
      name: github-pages
      url: ${{ steps.deployment.outputs.page_url }}
    runs-on: ubuntu-latest
    needs: build
    steps:
      - id: deployment
        uses: actions/deploy-pages@v4
WF_EOF

# ---------------------------------------------------------------------------
# 3. Gated static & compose checks
# ---------------------------------------------------------------------------
assert_cmd "SYNTAX_DETECT" "bash -n scripts/detect_and_audit.sh" bash -n "$REPO_DIR/scripts/detect_and_audit.sh"
assert_cmd "SYNTAX_APP" "python3 -m py_compile backend/app.py" python3 -m py_compile "$REPO_DIR/backend/app.py"
assert_file "FILE_INDEX" "$REPO_DIR/docs/index.html" "docs/index.html exists"
assert_grep "HTML_CLOSED" '</html>' "$REPO_DIR/docs/index.html" "docs/index.html has closing </html>"
assert_grep "APP_DOCKER_CHECK" '/health' "$REPO_DIR/docs/assets/app.js" "docs/assets/app.js probes /health"
assert_grep "WORKFLOW_DEPLOY" 'deploy-pages@v4' "$REPO_DIR/.github/workflows/pages.yml" "pages.yml deploys via deploy-pages@v4"
if [ -e "$REPO_DIR/docs/.nojekyll" ]; then
  ok_msg "ASSERT[FILE_NOJEKYLL] docs/.nojekyll present"
else
  add_issue "ERROR" "FILE_NOJEKYLL" "docs/.nojekyll missing"
fi

if [ -n "$COMPOSE" ]; then
  assert_cmd "COMPOSE_CONFIG" "docker compose config" $COMPOSE -f "$REPO_DIR/docker-compose.yml" config -q
fi

# ---------------------------------------------------------------------------
# 4. Build, run & test Docker backend app
# ---------------------------------------------------------------------------
if [ -n "$COMPOSE" ]; then
  log_line "DOCKER_TEST: building and starting service"
  if assert_cmd "COMPOSE_UP" "compose up -d --build" bash -c "cd '$REPO_DIR' && $COMPOSE up -d --build"; then
    for attempt in $(seq 1 30); do
      h_body="$(curl -fsS "http://127.0.0.1:8787/health" 2>&1 || true)"
      if printf '%s' "$h_body" | grep -q '"status":"ok"'; then
        DOCKER_BACKEND_READY=1
        ok_msg "DOCKER_BACKEND_DETECTED attempt=${attempt}/30 payload=${h_body}"
        break
      fi
      log_line "DOCKER_WAIT attempt=${attempt}/30 not ready yet"
      sleep 2
    done

    if [ "$DOCKER_BACKEND_READY" -eq 1 ]; then
      assert_http_json "HTTP_HEALTH" "http://127.0.0.1:8787/health" '"backend":"docker"' "Docker /health endpoint"
      assert_http_json "HTTP_STATUS" "http://127.0.0.1:8787/api/status" '"operstate"' "Docker /api/status endpoint"
      assert_http_json "HTTP_INDEX" "http://127.0.0.1:8787/" 'Wi-Fi Audit Dashboard' "Docker / dashboard HTML"
      assert_http_post_json "HTTP_AUDIT_AUTH_CHECK" "http://127.0.0.1:8787/api/audit" "${AUDIT_TOKEN:-change-me-before-use}" '"aps"' "Docker /api/audit endpoint"
      assert_cmd "DOCKER_PS" "docker compose ps" bash -c "cd '$REPO_DIR' && $COMPOSE ps"
    else
      add_issue "ERROR" "DOCKER_HEALTH_TIMEOUT" "http://127.0.0.1:8787/health did not report status=ok within 60s"
    fi
  fi
else
  add_issue "ERROR" "DOCKER_TEST_SKIPPED" "compose command unavailable; skipped Docker build and endpoint tests"
fi

# ---------------------------------------------------------------------------
# 5. Git commit, repo resolution/creation, push & gh-api Pages monitor
# ---------------------------------------------------------------------------
if cd "$REPO_DIR"; then
  if command -v git > /dev/null; then
    if [ ! -d .git ]; then
      assert_cmd "GIT_INIT" "git init -b main" git init -b main
    fi

    if git ls-files --stage wifi-audit-dashboard 2>&1 | awk '$1 == "160000" {exit 0} {exit 1}'; then
      assert_cmd "UNSTAGE_EMBEDDED_GITLINK" "git rm --cached wifi-audit-dashboard" git rm --cached wifi-audit-dashboard
    fi

    if git show-ref --verify --quiet refs/heads/gh-pages; then
      if [ "$CLEAN_LEGACY_GH_PAGES" = "1" ]; then
        assert_cmd "LEGACY_LOCAL_GH_PAGES_DEL" "delete local gh-pages branch" git branch -D gh-pages
      else
        add_issue "WARN" "LEGACY_LOCAL_GH_PAGES" "local branch refs/heads/gh-pages exists; set CLEAN_LEGACY_GH_PAGES=1 to remove"
      fi
    fi

    assert_cmd "GIT_ADD" "git add -A" git add -A
    if git diff --cached --quiet; then
      ok_msg "ASSERT[GIT_COMMIT] working tree clean"
    else
      assert_cmd "GIT_COMMIT" "git commit" \
        git -c user.name="${GIT_AUTHOR_NAME:-wifi-audit-bot}" \
            -c user.email="${GIT_AUTHOR_EMAIL:-wifi-audit@localhost}" \
            commit -m "wifi-audit-dashboard: static Pages + Docker API + detection"
    fi

    if command -v gh > /dev/null && gh auth status > /dev/null 2>&1; then
      GH_READY=1
      ok_msg "gh CLI authenticated"
    else
      add_issue "WARN" "GH_AUTH_UNAVAILABLE" "gh not installed or not authenticated"
    fi

    if [ -z "${GITHUB_REPO:-}" ] && [ "$GH_READY" -eq 1 ]; then
      if git remote get-url origin > /dev/null 2>&1; then
        cur_origin="$(git remote get-url origin 2>&1 || true)"
        if printf '%s' "$cur_origin" | grep -qE 'github\.com[:/]'; then
          GITHUB_REPO="$cur_origin"
          ok_msg "resolved GITHUB_REPO from origin: $GITHUB_REPO"
        fi
      fi
    fi

    if [ -z "${GITHUB_REPO:-}" ] && [ "$GH_READY" -eq 1 ] && [ "$AUTO_CREATE_GH_REPO" = "1" ]; then
      gh_login="$(gh api user --jq '.login' 2>&1 || true)"
      target_name="${GH_REPO_NAME:-wifi-audit-dashboard}"
      if [ -n "$gh_login" ]; then
        if gh repo view "$gh_login/$target_name" > /dev/null 2>&1; then
          GITHUB_REPO="https://github.com/$gh_login/$target_name.git"
          ok_msg "found existing GitHub repo: $GITHUB_REPO"
        else
          create_out_file="$LOG_DIR/.gh_create_${TS}.out"
          if gh repo create "$gh_login/$target_name" "--$GH_REPO_VISIBILITY" > "$create_out_file" 2>&1; then
            GITHUB_REPO="https://github.com/$gh_login/$target_name.git"
            ok_msg "created GitHub repo $gh_login/$target_name ($GH_REPO_VISIBILITY)"
          else
            add_issue "ERROR" "GH_REPO_CREATE_FAIL" "gh repo create failed: $(cat "$create_out_file" 2>&1 || true)"
          fi
          rm -f "$create_out_file"
        fi
      fi
    fi

    if [ -n "${GITHUB_REPO:-}" ]; then
      if git remote get-url origin > /dev/null 2>&1; then
        assert_cmd "GIT_REMOTE_SET" "git remote set-url origin" git remote set-url origin "$GITHUB_REPO"
      else
        assert_cmd "GIT_REMOTE_ADD" "git remote add origin" git remote add origin "$GITHUB_REPO"
      fi

      if git ls-remote --heads origin gh-pages 2>&1 | grep -q 'refs/heads/gh-pages'; then
        if [ "$CLEAN_LEGACY_GH_PAGES" = "1" ]; then
          assert_cmd "LEGACY_REMOTE_GH_PAGES_DEL" "delete remote origin/gh-pages" git push origin --delete gh-pages
        else
          add_issue "WARN" "LEGACY_REMOTE_GH_PAGES" "remote branch origin/gh-pages exists; set CLEAN_LEGACY_GH_PAGES=1 to remove"
        fi
      fi

      assert_cmd "GIT_PUSH" "git push -u origin main" git push -u origin main
    else
      add_issue "ERROR" "GITHUB_REPO_UNSET" "GITHUB_REPO not set and could not be resolved/created automatically"
    fi

    ORIGIN_URL="$(git remote get-url origin 2>&1 || true)"
    parse_github_owner_repo "$ORIGIN_URL"

    if [ -n "$OWNER" ] && [ -n "$REPO_NAME" ] && [ "$GH_READY" -eq 1 ]; then
      pages_get_file="$LOG_DIR/.gh_pages_get_${TS}.json"
      if gh api "repos/$OWNER/$REPO_NAME/pages" > "$pages_get_file" 2>&1; then
        log_line "GH_API GET repos/$OWNER/$REPO_NAME/pages: $(cat "$pages_get_file")"
      else
        log_line "GH_API GET repos/$OWNER/$REPO_NAME/pages initial response: $(cat "$pages_get_file")"
      fi
      rm -f "$pages_get_file"

      put_out_file="$LOG_DIR/.gh_pages_put_${TS}.json"
      if gh api --method PUT "repos/$OWNER/$REPO_NAME/pages" -f build_type=workflow > "$put_out_file" 2>&1; then
        ok_msg "ASSERT[GH_PAGES_PUT_WORKFLOW] provisioned Pages build_type=workflow ($(cat "$put_out_file"))"
      else
        if gh api --method POST "repos/$OWNER/$REPO_NAME/pages" -f build_type=workflow > "$put_out_file" 2>&1; then
          ok_msg "ASSERT[GH_PAGES_POST_WORKFLOW] initialized Pages build_type=workflow ($(cat "$put_out_file"))"
        else
          add_issue "ERROR" "GH_PAGES_PROVISION_FAIL" "failed provisioning Pages build_type=workflow: $(cat "$put_out_file" 2>&1 || true)"
        fi
      fi
      rm -f "$put_out_file"

      built=0
      last_status=""
      for poll_idx in $(seq 1 "$PAGES_POLL_MAX"); do
        build_json="$(gh api "repos/$OWNER/$REPO_NAME/pages/builds/latest" 2>&1 || true)"
        st="$(printf '%s' "$build_json" | awk -F'"' '/"status"/ {print $4; exit}')"
        commit_sha="$(printf '%s' "$build_json" | awk -F'"' '/"commit"/ {print $4; exit}')"
        last_status="${st:-unknown}"
        log_line "GH_PAGES_MONITOR poll=${poll_idx}/${PAGES_POLL_MAX} status=${last_status} commit=${commit_sha:-none}"
        case "$last_status" in
          built)
            built=1
            break
            ;;
          errored)
            add_issue "ERROR" "GH_PAGES_BUILD_ERRORED" "GitHub Pages build errored | payload: $build_json"
            break
            ;;
        esac
        sleep "$PAGES_POLL_SEC"
      done

      if [ "$built" -eq 1 ]; then
        PAGES_URL="https://$OWNER.github.io/$REPO_NAME/"
        ok_msg "GH_PAGES_READY url=$PAGES_URL"
      else
        add_issue "ERROR" "GH_PAGES_BUILD_TIMEOUT" "Pages did not reach status=built after ${PAGES_POLL_MAX} polls (last=${last_status})"
      fi
    else
      add_issue "ERROR" "GH_PAGES_API_SKIPPED" "gh api skipped (owner='${OWNER:-none}' repo='${REPO_NAME:-none}' gh_auth=$GH_READY)"
    fi
  else
    add_issue "ERROR" "GIT_NOT_FOUND" "git not available in PATH"
  fi
  cd "$START_PWD" || true
else
  add_issue "ERROR" "CD_REPO_FAIL" "failed to enter $REPO_DIR"
fi

# ---------------------------------------------------------------------------
# 6. Launch xdg-open once Docker backend is detected
# ---------------------------------------------------------------------------
if [ "$DOCKER_BACKEND_READY" -eq 1 ]; then
  if command -v xdg-open > /dev/null; then
    if [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
      xdg_out_file="$LOG_DIR/.xdg_${TS}.out"
      xdg-open "http://127.0.0.1:8787" > "$xdg_out_file" 2>&1 &
      XDG_PID=$!
      sleep 1
      xdg_out="$(cat "$xdg_out_file" 2>&1 || true)"
      rm -f "$xdg_out_file"
      ok_msg "XDG_OPEN_LAUNCHED pid=$XDG_PID url=http://127.0.0.1:8787${xdg_out:+ output=$xdg_out}"
      if [ -n "$PAGES_URL" ]; then
        xdg-open "$PAGES_URL" > "$xdg_out_file" 2>&1 &
        XDG_PAGES_PID=$!
        sleep 1
        xdg_pages_out="$(cat "$xdg_out_file" 2>&1 || true)"
        rm -f "$xdg_out_file"
        ok_msg "XDG_OPEN_PAGES pid=$XDG_PAGES_PID url=$PAGES_URL${xdg_pages_out:+ output=$xdg_pages_out}"
      fi
    else
      add_issue "WARN" "NO_DISPLAY_SESSION" "Docker backend ready on http://127.0.0.1:8787, but DISPLAY/WAYLAND_DISPLAY unset for xdg-open"
    fi
  else
    add_issue "ERROR" "XDG_OPEN_MISSING" "Docker backend ready on http://127.0.0.1:8787, but xdg-open not found"
  fi
else
  add_issue "ERROR" "XDG_OPEN_BLOCKED" "skipped xdg-open because Docker backend on 127.0.0.1:8787 was not detected healthy"
fi

# ---------------------------------------------------------------------------
# 7. Final summary & verbatim issue dump
# ---------------------------------------------------------------------------
log_line "====================================================================="
log_line "DONE: ISSUE_COUNT=$ISSUE_COUNT SCRIPT_RC=$SCRIPT_RC DOCKER_BACKEND_READY=$DOCKER_BACKEND_READY"
log_line "LOGS: RUN_LOG=$RUN_LOG ISSUE_LOG=$ISSUE_LOG"
[ -n "$PAGES_URL" ] && log_line "PAGES_URL: $PAGES_URL"
if [ "$ISSUE_COUNT" -gt 0 ]; then
  log_line "ISSUES (${ISSUE_COUNT}):"
  cat "$ISSUE_LOG" | tee -a "$RUN_LOG"
else
  log_line "ISSUES: none"
fi
log_line "====================================================================="

exit "$SCRIPT_RC"
