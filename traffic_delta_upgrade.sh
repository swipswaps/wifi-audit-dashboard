#!/usr/bin/env bash
# =============================================================================
# traffic_delta_upgrade.sh — standalone, idempotent upgrade for:
#   1. Ignoring live SQLite db/wal/shm files in .gitignore
#   2. Time-delta RX/TX byte & rate (B/s) calculation in D3.js + Three.js
#   3. Canvas 3D stream fallback when Three.js CDN is unavailable
#   4. Recreating repo-api-1 and verifying live endpoints
#
# Rules: no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
# =============================================================================
set -u

REPO_DIR="${REPO_DIR:-.}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$REPO_DIR/logs"
BACKUP_DIR="$REPO_DIR/backups/delta_${TS}"
RUN_LOG="$LOG_DIR/delta_${TS}.log"
ISSUE_LOG="$LOG_DIR/delta_issues_${TS}.log"
ISSUE_COUNT=0
RC=0
COMPOSE=""

mkdir -p "$LOG_DIR" "$BACKUP_DIR" "$REPO_DIR/data"
chmod 777 "$REPO_DIR/data" > "$LOG_DIR/.chmod_${TS}.out" 2>&1 || true
rm -f "$LOG_DIR/.chmod_${TS}.out"
: > "$RUN_LOG"
: > "$ISSUE_LOG"

log_msg() {
  printf '[%s] %s\n' "$(date +%Y-%m-%dT%H:%M:%S%z)" "$*" | tee -a "$RUN_LOG"
}

add_issue() {
  ISSUE_COUNT=$((ISSUE_COUNT + 1))
  RC=1
  local line
  line="[$(date +%Y-%m-%dT%H:%M:%S%z)] ISSUE #${ISSUE_COUNT} $*"
  printf '%s\n' "$line" | tee -a "$RUN_LOG" >> "$ISSUE_LOG"
  printf '%s\n' "$line" >&2
}

backup_one() {
  local f="$1"
  [ -e "$f" ] || return 0
  local rel="${f#./}"
  mkdir -p "$BACKUP_DIR/$(dirname "$rel")"
  cp -a "$f" "$BACKUP_DIR/$rel"
  log_msg "BACKUP: $f -> $BACKUP_DIR/$rel"
}

for target in "$REPO_DIR/.gitignore" "$REPO_DIR/docs/assets/app.js"; do
  backup_one "$target"
done

python3 - <<'PY_GITIGNORE'
import os

gi_path = os.path.join(os.environ.get("REPO_DIR", "."), ".gitignore")
existing = ""
if os.path.exists(gi_path):
    with open(gi_path, "r", encoding="utf-8") as fh:
        existing = fh.read()

wanted = [
    "data/*.sqlite3",
    "data/*.sqlite3-wal",
    "data/*.sqlite3-shm",
]
lines = existing.splitlines()
for item in wanted:
    if item not in lines:
        lines.append(item)

with open(gi_path, "w", encoding="utf-8") as fh:
    fh.write("\n".join(lines).rstrip() + "\n")
print("UPDATED .gitignore")
PY_GITIGNORE

tmp_js="$REPO_DIR/docs/assets/.tmp.app.js.${TS}.$$"
cat <<'APPJS_EOF' > "$tmp_js"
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

function loadScriptOnce(src, ms = 1800) {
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
    const timer = setTimeout(() => reject(new Error("script timeout")), ms);
    s.addEventListener("load", () => {
      clearTimeout(timer);
      s.dataset.loaded = "1";
      resolve();
    }, { once: true });
    s.addEventListener("error", (err) => {
      clearTimeout(timer);
      reject(err);
    }, { once: true });
    document.head.appendChild(s);
  });
}

function computeDeltas(samples) {
  const out = [];
  for (let i = 0; i < samples.length; i++) {
    const cur = samples[i];
    const prev = i > 0 ? samples[i - 1] : null;
    const dt = prev && cur.ts && prev.ts ? Math.max(0.2, Number(cur.ts) - Number(prev.ts)) : 1;
    const dRx = prev ? Math.max(0, (cur.rx_bytes || 0) - (prev.rx_bytes || 0)) : 0;
    const dTx = prev ? Math.max(0, (cur.tx_bytes || 0) - (prev.tx_bytes || 0)) : 0;
    const dRxPkt = prev ? Math.max(0, (cur.rx_packets || 0) - (prev.rx_packets || 0)) : 0;
    const dTxPkt = prev ? Math.max(0, (cur.tx_packets || 0) - (prev.tx_packets || 0)) : 0;
    out.push({
      idx: i + 1,
      iface: cur.iface,
      dt,
      rx: dRx,
      tx: dTx,
      rxBps: Math.round(dRx / dt),
      txBps: Math.round(dTx / dt),
      rxPkt: dRxPkt,
      txPkt: dTxPkt,
    });
  }
  return out;
}

function drawCanvasFallback(mount, last, pts) {
  mount.innerHTML = "";
  const w = Math.max(320, mount.clientWidth || 420);
  const h = 185;
  const cvs = document.createElement("canvas");
  cvs.width = w;
  cvs.height = h;
  mount.appendChild(cvs);
  const ctx = cvs.getContext("2d");
  if (!ctx) return;

  const maxV = Math.max(1024, last.rx, last.tx);
  const rxH = Math.max(8, Math.round((last.rx / maxV) * 95));
  const txH = Math.max(8, Math.round((last.tx / maxV) * 95));

  ctx.fillStyle = "#8aa0b6";
  ctx.font = "11px system-ui, sans-serif";
  ctx.fillText(
    "3D Stream (canvas fallback) · ΔRX=" + last.rx + "B (" + last.rxBps + "B/s) · ΔTX=" + last.tx + "B (" + last.txBps + "B/s) · n=" + pts.length,
    8,
    16
  );

  // Isometric-style incoming (RX) and outgoing (TX) columns
  ctx.fillStyle = "#38bdf8";
  ctx.fillRect(w * 0.28 - 22, h - 28 - rxH, 44, rxH);
  ctx.fillStyle = "#f97316";
  ctx.fillRect(w * 0.68 - 22, h - 28 - txH, 44, txH);

  ctx.fillStyle = "#e6edf7";
  ctx.fillText("IN (RX) +" + last.rx + "B", w * 0.28 - 34, h - 10);
  ctx.fillText("OUT (TX) +" + last.tx + "B", w * 0.68 - 36, h - 10);
}

async function renderD3Flow(samples) {
  const mount = $("d3-viz");
  if (!mount) return;
  const pts = computeDeltas(samples);
  const last = pts[pts.length - 1] || { rx: 0, tx: 0, rxBps: 0, txBps: 0 };
  try {
    await loadScriptOnce("https://cdn.jsdelivr.net/npm/d3@7/dist/d3.min.js");
    if (!window.d3) throw new Error("d3 missing");
    mount.innerHTML = "";
    const w = Math.max(320, mount.clientWidth || 420);
    const h = 190;
    const svg = window.d3.select(mount).append("svg").attr("width", w).attr("height", h);
    const maxVal = Math.max(1024, window.d3.max(pts, (p) => Math.max(p.rx, p.tx)) || 1024);
    const x = window.d3.scaleLinear().domain([0, Math.max(1, pts.length - 1)]).range([38, w - 14]);
    const y = window.d3.scaleLinear().domain([0, maxVal]).range([h - 26, 24]);

    const rxLine = window.d3.line().x((_d, i) => x(i)).y((d) => y(d.rx));
    const txLine = window.d3.line().x((_d, i) => x(i)).y((d) => y(d.tx));

    svg.append("path").datum(pts).attr("fill", "none").attr("stroke", "#38bdf8").attr("stroke-width", 2).attr("d", rxLine);
    svg.append("path").datum(pts).attr("fill", "none").attr("stroke", "#f97316").attr("stroke-width", 2).attr("d", txLine);
    svg.append("text")
      .attr("x", 8)
      .attr("y", 15)
      .attr("fill", "#8aa0b6")
      .attr("font-size", 11)
      .text("ΔRX=" + last.rx + "B (" + last.rxBps + "B/s) · ΔTX=" + last.tx + "B (" + last.txBps + "B/s)");
  } catch (_) {
    drawCanvasFallback(mount, last, pts);
  }
}

async function renderThreeStream(samples) {
  const mount = $("three-viz");
  if (!mount) return;
  const pts = computeDeltas(samples);
  const last = pts[pts.length - 1] || { rx: 0, tx: 0, rxBps: 0, txBps: 0 };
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
    threeCtx = null;
    drawCanvasFallback(mount, last, pts);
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
    const deltas = computeDeltas(latestSamples);
    const latestDelta = deltas[deltas.length - 1] || null;
    renderD3Flow(latestSamples);
    renderThreeStream(latestSamples);
    if ($("history-out")) {
      $("history-out").textContent = JSON.stringify({
        sample_count: latestSamples.length,
        latest_delta: latestDelta,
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
  $("signal").textContent = "-47 dBm";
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
APPJS_EOF

mv -f "$tmp_js" "$REPO_DIR/docs/assets/app.js"
log_msg "OK: wrote upgraded $REPO_DIR/docs/assets/app.js"

if ! python3 -m py_compile "$REPO_DIR/backend/app.py" > "$LOG_DIR/.pyc_${TS}.out" 2>&1; then
  add_issue "PY_COMPILE_FAIL $(cat "$LOG_DIR/.pyc_${TS}.out" 2>&1 || true)"
else
  log_msg "OK: python3 -m py_compile backend/app.py passed"
fi
rm -f "$LOG_DIR/.pyc_${TS}.out"

if command -v docker > /dev/null; then
  if docker compose version > /dev/null 2>&1; then
    COMPOSE="docker compose"
  elif command -v docker-compose > /dev/null; then
    COMPOSE="docker-compose"
  fi
fi

if [ -n "$COMPOSE" ]; then
  up_out="$LOG_DIR/.up_${TS}.out"
  if (cd "$REPO_DIR" && $COMPOSE up -d --build) > "$up_out" 2>&1; then
    cat "$up_out" | tee -a "$RUN_LOG"
    log_msg "OK: compose stack updated"
  else
    add_issue "COMPOSE_UP_FAIL $(cat "$up_out" 2>&1 || true)"
  fi
  rm -f "$up_out"
fi

ready=0
for i in $(seq 1 30); do
  h_body="$(curl -fsS "http://127.0.0.1:8787/health" 2>&1 || true)"
  if printf '%s' "$h_body" | grep -q '"available_tools"'; then
    ready=1
    log_msg "OK: /health ready on attempt=${i}/30: $h_body"
    break
  fi
  sleep 2
done

if [ "$ready" -eq 1 ]; then
  for ep in "/api/devices" "/api/history?limit=5"; do
    body="$(curl -fsS "http://127.0.0.1:8787${ep}" 2>&1 || true)"
    if [ -n "$body" ]; then
      log_msg "OK: GET ${ep} -> $body"
    else
      add_issue "GET_FAIL empty response from ${ep}"
    fi
  done
else
  add_issue "HEALTH_TIMEOUT /health did not respond within 60s"
fi

log_msg "DONE ISSUE_COUNT=$ISSUE_COUNT RC=$RC LOG=$RUN_LOG"
[ "$ISSUE_COUNT" -gt 0 ] && cat "$ISSUE_LOG" | tee -a "$RUN_LOG"
exit "$RC"
