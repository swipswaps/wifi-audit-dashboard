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
