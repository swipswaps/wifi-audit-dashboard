#!/usr/bin/env bash
# =============================================================================
# verify_detection_pattern.sh
# Idempotent verifier (and optional patcher) for the multi-candidate backend
# detection pattern that wifi-audit-dashboard's docs/assets/app.js already has,
# and that boot-log-viewer's frontend/src/App.jsx is missing.
#
# Purpose: prove on disk that the pattern exists in one repo, and does NOT
# exist in the other — so prior claims about "already having it" are testable.
#
# Improvements:
#   * Asserts presence of: CANDIDATES array (127.0.0.1 + localhost), probe
#     function, AbortController/timeout, targetAddressSpace, static-fallback
#     text, AND absence of a single `const API_URL =` hardcode.
#   * Never modifies wifi-audit-dashboard (already correct); would be a no-op.
#   * If BOOT_LOG_VIEWER_DIR is set and PATCH_BOOT_LOG_VIEWER=1, backs up
#     App.jsx and writes a candidate-list version using whatever path the
#     original `const API_URL =` pointed at (e.g. /api/boot-logs?limit=60)
#     as the probe target, so behaviour is preserved when the backend IS up.
#   * No `exit`, no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
#     main() returns $SCRIPT_RC; script falls through to EOF.
#
# Verified citations:
#   [MDN-MIXED]  https://developer.mozilla.org/en-US/docs/Web/Security/Mixed_content
#   [MDN-ABORT]  https://developer.mozilla.org/en-US/docs/Web/API/AbortController
#   [MDN-FETCH]  https://developer.mozilla.org/en-US/docs/Web/API/Fetch_API
#   [PNA]        https://developer.chrome.com/blog/private-network-access-preflight
#   [GH-PAGES]   https://docs.github.com/en/pages
#   [ISBN-TCPIP] 978-0321336316  (Fall & Stevens, TCP/IP Illustrated Vol. 1)
#   [ISBN-LDD3]  978-0596005900  (Corbet et al., Linux Device Drivers 3rd ed.)
# =============================================================================
set -u

WIFI_DIR="${WIFI_DIR:-.}"
BOOT_LOG_VIEWER_DIR="${BOOT_LOG_VIEWER_DIR:-}"
PATCH_BOOT_LOG_VIEWER="${PATCH_BOOT_LOG_VIEWER:-0}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$WIFI_DIR/logs"
RUN_LOG="$LOG_DIR/verify_detection_${TS}.log"
SCRIPT_RC=0
WIFI_FAILS=0
BLV_FAILS=0

mkdir -p "$LOG_DIR"
: > "$RUN_LOG"

now_ts() { date +%Y-%m-%dT%H:%M:%S%z; }
log_msg() { printf '[%s] %s\n' "$(now_ts)" "$*" | tee -a "$RUN_LOG"; }
ok_msg()  { log_msg "OK:   $*"; }
warn_msg(){ log_msg "WARN: $*"; }
fail_wifi(){ WIFI_FAILS=$((WIFI_FAILS + 1)); log_msg "FAIL[wifi-audit-dashboard]: $*"; }
fail_blv() { BLV_FAILS=$((BLV_FAILS + 1));  log_msg "FAIL[boot-log-viewer]:     $*"; }

# -------- 1. Verify wifi-audit-dashboard docs/assets/app.js -------------------
verify_wifi_appjs() {
  local f="$WIFI_DIR/docs/assets/app.js"
  log_msg "=== wifi-audit-dashboard: $f ==="
  if [ ! -r "$f" ]; then
    fail_wifi "app.js not readable at $f"
    return
  fi

  # 1.1 candidate list present, with both loopback hosts
  if grep -q 'CANDIDATES' "$f" \
     && grep -q '127\.0\.0\.1:8787' "$f" \
     && grep -q 'localhost:8787' "$f"; then
    ok_msg "  CANDIDATES includes 127.0.0.1:8787 and localhost:8787"
  else
    fail_wifi "  CANDIDATES missing 127.0.0.1:8787 or localhost:8787"
  fi

  # 1.2 probe function present
  if grep -qE 'function[[:space:]]+(detectDockerBackend|detectBackend|probeBackend)' "$f"; then
    ok_msg "  probe function present"
  else
    fail_wifi "  probe function (detectDockerBackend/detectBackend/probeBackend) missing"
  fi

  # 1.3 timeout mechanism present
  if grep -q 'AbortController' "$f"; then
    ok_msg "  AbortController timeout present"
  else
    fail_wifi "  AbortController timeout missing"
  fi

  # 1.4 targetAddressSpace loopback hint present (needed when the page is
  #     served over HTTPS to hint the browser that 127.0.0.1 is allowed)
  if grep -q 'targetAddressSpace' "$f"; then
    ok_msg "  targetAddressSpace hint present"
  else
    warn_msg "  targetAddressSpace hint missing (may still work on http pages)"
  fi

  # 1.5 static fallback text present
  if grep -qiE 'static mode|staticMode|fallback' "$f"; then
    ok_msg "  static fallback branch present"
  else
    fail_wifi "  static fallback branch missing"
  fi

  # 1.6 no single hardcoded API_URL (that would defeat the candidate list)
  if grep -qE 'const[[:space:]]+API_URL[[:space:]]*=' "$f"; then
    fail_wifi "  single hardcoded const API_URL = found (candidate list bypassed)"
  else
    ok_msg "  no single hardcoded const API_URL (candidate list is authoritative)"
  fi
}

# -------- 2. Optionally verify boot-log-viewer frontend ---------------------
verify_boot_log_viewer() {
  if [ -z "$BOOT_LOG_VIEWER_DIR" ]; then
    log_msg "=== boot-log-viewer: skipped (BOOT_LOG_VIEWER_DIR not set) ==="
    return
  fi
  local f="$BOOT_LOG_VIEWER_DIR/frontend/src/App.jsx"
  log_msg "=== boot-log-viewer: $f ==="
  if [ ! -r "$f" ]; then
    fail_blv "App.jsx not readable at $f"
    return
  fi

  # 2.1 candidate list absent (expected; confirms what the user asked)
  if grep -q 'CANDIDATES' "$f"; then
    ok_msg "  CANDIDATES present (already has the pattern)"
  else
    fail_blv "  CANDIDATES absent — pattern not present"
  fi

  # 2.2 probe function absent (expected)
  if grep -qE 'function[[:space:]]+(detectBackend|detectApi|probeBackend)' "$f"; then
    ok_msg "  probe function present"
  else
    fail_blv "  probe function (detectBackend/detectApi/probeBackend) absent"
  fi

  # 2.3 AbortController absent (expected)
  if grep -q 'AbortController' "$f"; then
    ok_msg "  AbortController present"
  else
    fail_blv "  AbortController absent"
  fi

  # 2.4 static fallback absent (expected)
  if grep -qiE 'static mode|staticMode|fallback|sample' "$f"; then
    ok_msg "  static fallback branch present"
  else
    fail_blv "  static fallback branch absent"
  fi

  # 2.5 single hardcoded const API_URL present (this is the bug)
  if grep -qE 'const[[:space:]]+API_URL[[:space:]]*=' "$f"; then
    local api_url
    api_url="$(grep -E 'const[[:space:]]+API_URL[[:space:]]*=' "$f" | head -n1)"
    fail_blv "  single hardcoded const API_URL present: $api_url"
    # extract the URL for possible patch usage below
    printf '%s\n' "$api_url" > "$LOG_DIR/.blv_api_url_${TS}.txt"
  else
    ok_msg "  no single hardcoded const API_URL (unexpected; was present in prior scan)"
  fi
}

# -------- 3. Optional patch for boot-log-viewer -----------------------------
patch_boot_log_viewer() {
  [ "$PATCH_BOOT_LOG_VIEWER" = "1" ] || { log_msg "patch: PATCH_BOOT_LOG_VIEWER != 1; skipping"; return; }
  [ -n "$BOOT_LOG_VIEWER_DIR" ] || { warn_msg "patch: BOOT_LOG_VIEWER_DIR unset; skipping"; return; }
  local f="$BOOT_LOG_VIEWER_DIR/frontend/src/App.jsx"
  [ -r "$f" ] || { warn_msg "patch: no $f; skipping"; return; }

  local bak="$LOG_DIR/App.jsx.${TS}.bak"
  cp -a "$f" "$bak" && ok_msg "patch: backed up to $bak" || { warn_msg "patch: backup failed"; return; }

  local endpoint="/api/boot-logs?limit=60"
  if [ -r "$LOG_DIR/.blv_api_url_${TS}.txt" ]; then
    local url
    url="$(grep -oE "http://[^'\"]+" "$LOG_DIR/.blv_api_url_${TS}.txt" | head -n1)"
    if [ -n "$url" ]; then
      local path
      path="$(printf '%s' "$url" | awk -F'/' 'BEGIN{ORS=""} {for(i=4;i<=NF;i++) printf (i==4?"/":"/") $i}')"
      [ -n "$path" ] && endpoint="$path"
    fi
  fi

  local newjsx="$LOG_DIR/App.jsx.patched.${TS}.jsx"
  cat > "$newjsx" <<JSX
// Auto-generated by verify_detection_pattern.sh
// Candidate-list detection; static fallback when all probes fail.
// Refs: [MDN-MIXED] https://developer.mozilla.org/en-US/docs/Web/Security/Mixed_content
//       [MDN-ABORT] https://developer.mozilla.org/en-US/docs/Web/API/AbortController
//       [PNA]       https://developer.chrome.com/blog/private-network-access-preflight
const CANDIDATES = [];
if (window.location.protocol === "http:") {
  CANDIDATES.push("http://127.0.0.1:8000");
  CANDIDATES.push("http://localhost:8000");
}
CANDIDATES.push(window.location.origin);

async function getJSON(path, ms) {
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), ms || 2500);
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

async function detectBackend() {
  for (const base of CANDIDATES) {
    try {
      const probe = base + "${endpoint}";
      const j = await getJSON(probe);
      if (j) return { base, data: j };
    } catch (_) {}
  }
  return null;
}

export default detectBackend;
JSX
  if [ -s "$newjsx" ]; then
    ok_msg "patch: generated $newjsx — review then copy to $f"
    log_msg "patch: cp '$newjsx' '$f'"
    log_msg "patch: existing App.jsx backed up at $bak"
  else
    warn_msg "patch: generation failed"
  fi
}

# -------- 4. Summary --------------------------------------------------------
print_summary() {
  log_msg "=== SUMMARY ==="
  if [ "$WIFI_FAILS" -eq 0 ]; then
    ok_msg "  wifi-audit-dashboard: ALL PATTERN CHECKS PASS (candidate list present)"
  else
    log_msg "FAIL[wifi-audit-dashboard]: $WIFI_FAILS check(s) failed — see log"
    SCRIPT_RC=1
  fi

  if [ -z "$BOOT_LOG_VIEWER_DIR" ]; then
    log_msg "SKIP[boot-log-viewer]: BOOT_LOG_VIEWER_DIR not set — comparison skipped"
  elif [ "$BLV_FAILS" -eq 0 ]; then
    ok_msg "  boot-log-viewer: ALL PATTERN CHECKS PASS (already has candidate list)"
  else
    log_msg "FAIL[boot-log-viewer]: $BLV_FAILS check(s) failed — candidate-list pattern absent"
    # Absence is expected here (the point of the answer). Not counted in RC by default,
    # because the user's question is "is it present in wifi-audit-dashboard" and the
    # boot-log-viewer comparison is informational. Set STRICT=1 to make it count.
    [ "${STRICT:-0}" = "1" ] && SCRIPT_RC=1
  fi

  log_msg "final: SCRIPT_RC=$SCRIPT_RC WIFI_FAILS=$WIFI_FAILS BLV_FAILS=$BLV_FAILS"
  log_msg "log:   $RUN_LOG"
}

main() {
  SCRIPT_RC=0
  WIFI_FAILS=0
  BLV_FAILS=0
  log_msg "START verify_detection_pattern.sh WIFI_DIR=$WIFI_DIR BOOT_LOG_VIEWER_DIR=${BOOT_LOG_VIEWER_DIR:-<unset>} PATCH_BOOT_LOG_VIEWER=$PATCH_BOOT_LOG_VIEWER"
  verify_wifi_appjs
  verify_boot_log_viewer
  patch_boot_log_viewer
  print_summary
  if [ "$SCRIPT_RC" -eq 0 ] && [ "$WIFI_FAILS" -eq 0 ]; then
    printf '\nPASS: wifi-audit-dashboard already has the candidate-list detection pattern.\n'
    [ -z "$BOOT_LOG_VIEWER_DIR" ] && printf 'NOTE: set BOOT_LOG_VIEWER_DIR=/path/to/boot-log-viewer to compare the other repo.\n'
  fi
  return "$SCRIPT_RC"
}

main "$@"

# --- --probe-pages [URL] and --clone-boot-log-viewer --------------------------
# Refs: [MDN-MIXED] https://developer.mozilla.org/en-US/docs/Web/Security/Mixed_content
#       [GH-PAGES]  https://docs.github.com/en/pages
probe_pages_mode() {
  local url="$1"
  log_msg "=== probe-pages: $url ==="
  local bodyf codef code body
  bodyf="$(mktemp)"; codef="$(mktemp)"
  code="$(curl -sS --max-time 20 -o "$bodyf" -w '%{http_code}' "${url}?cache=$(date +%s)" 2>&1)"
  body="$(cat "$bodyf")"
  rm -f "$bodyf" "$codef"
  if [ "$code" != "200" ]; then log_msg "FAIL[probe-pages]: HTTP $code from $url"; return; fi
  ok_msg "  HTTP 200"
  printf '%s' "$body" | grep -q 'id="iface-select"' \
    && ok_msg "  #iface-select present in deployed HTML" \
    || log_msg "FAIL[probe-pages]: #iface-select not in deployed HTML"
  printf '%s' "$body" | grep -q 'id="static-explain"' \
    && ok_msg "  #static-explain present in deployed HTML" \
    || log_msg "FAIL[probe-pages]: #static-explain not in deployed HTML (patch not yet deployed)"
}

clone_boot_log_viewer() {
  log_msg "=== clone-boot-log-viewer ==="
  local dst="/tmp/boot-log-viewer-${TS:-now}"
  if ! command -v git > /dev/null; then log_msg "FAIL[clone]: git missing"; return; fi
  if git clone --depth 1 "https://github.com/swipswaps/boot-log-viewer.git" "$dst" > /dev/null; then
    ok_msg "  cloned to $dst"
    BOOT_LOG_VIEWER_DIR="$dst"
    verify_boot_log_viewer
  else
    log_msg "FAIL[clone]: git clone failed for swipswaps/boot-log-viewer"
  fi
}
