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
