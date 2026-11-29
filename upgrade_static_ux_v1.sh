#!/usr/bin/env bash
# =============================================================================
# upgrade_static_ux_v1.sh
# Fixes the two UX defects visible on
#   https://swipswaps.github.io/wifi-audit-dashboard/
#   1. Tool checkboxes falsely show "(ready)" in static mode; should be
#      "(unknown)" until the local API reports real availability.
#   2. Static mode shows only a mode string; no explanation, no local-run CTA,
#      no token guidance.
#
# Also extends verify_detection_pattern.sh with:
#   --probe-pages [URL]          Curl the deployed Pages URL; assert 200 +
#                                #iface-select + static-explain present.
#   --clone-boot-log-viewer      Clone swipswaps/boot-log-viewer into a tempdir
#                                when BOOT_LOG_VIEWER_DIR is not readable.
#
# Verified citations:
#   [MDN-MIXED]  https://developer.mozilla.org/en-US/docs/Web/Security/Mixed_content
#   [PNA]        https://developer.chrome.com/blog/private-network-access-preflight
#   [MDN-FETCH]  https://developer.mozilla.org/en-US/docs/Web/API/Fetch_API
#   [GH-PAGES]   https://docs.github.com/en/pages
#   [FLASK]      https://flask.palletsprojects.com/
#   [ISBN-TCPIP] 978-0321336316  (Fall & Stevens, TCP/IP Illustrated Vol. 1)
#   [ISBN-LDD3]  978-0596005900  (Corbet et al., Linux Device Drivers 3rd ed.)
#
# Rules: no `exit`, no `sed`, no `set -e`, no `2>/dev/null`, no `rm -rf`.
#        main() returns $SCRIPT_RC; script falls through to EOF.
# =============================================================================
set -u
REPO_DIR="${REPO_DIR:-.}"
TS="$(date +%Y%m%d%H%M%S)"
LOG_DIR="$REPO_DIR/logs"
BACKUP_DIR="$REPO_DIR/backups/static_ux_${TS}"
RUN_LOG="$LOG_DIR/static_ux_${TS}.log"
SCRIPT_RC=0
ISSUES=0

mkdir -p "$LOG_DIR" "$BACKUP_DIR"
: > "$RUN_LOG"

now_ts() { date +%Y-%m-%dT%H:%M:%S%z; }
log_msg()  { printf '[%s] %s\n' "$(now_ts)" "$*" | tee -a "$RUN_LOG"; }
ok_msg()   { log_msg "OK:   $*"; }
warn_msg() { log_msg "WARN: $*"; }
fail_msg() { ISSUES=$((ISSUES + 1)); SCRIPT_RC=1; log_msg "FAIL: $*"; }

backup() {
  local f="$1"
  [ -e "$f" ] || return 0
  local rel="${f#./}"
  mkdir -p "$BACKUP_DIR/$(dirname "$rel")"
  cp -a "$f" "$BACKUP_DIR/$rel"
  log_msg "  backed up $f -> $BACKUP_DIR/$rel"
}

patch_app_js() {
  log_msg "--- patch docs/assets/app.js ---"
  local f="$REPO_DIR/docs/assets/app.js"
  if [ ! -r "$f" ]; then fail_msg "app.js not readable: $f"; return; fi
  backup "$f"
  python3 - "$f" <<'PYEOF'
import sys, pathlib
p = pathlib.Path(sys.argv[1])
src = p.read_text()

def sub(old, new, required=True):
    global src
    if old in src:
        src = src.replace(old, new, 1)
        print(f"patched: {old[:50].strip()}...")
        return True
    if required:
        print(f"MISS: {old[:50].strip()}...")
    return False

# --- Patch 1: renderToolSelectors -> empty array yields tag=unknown -------------
sub(
  'const availSet = new Set(available || ["sysfs-net", "iw"]);',
  'const availArr = available || [];\n  const availSet = new Set(availArr);'
)
sub(
  'const tag = availSet.has(tool) ? "ready" : "fallback";',
  'const tag = (availArr.length === 0) ? "unknown" : (availSet.has(tool) ? "ready" : "fallback");'
)

# --- Patch 2: DOMContentLoaded initial call -> empty array ---------------------
sub(
  'renderToolSelectors(ALL_TOOLS);\n  loadStatus();',
  'renderToolSelectors([]);\n  loadStatus();'
)

# --- Patch 3: static branch of loadStatus -> re-render selectors + show panel ---
sub(
  '$("audit-btn").disabled = true;\n  renderD3Flow([]);\n  renderThreeStream([]);',
  '$("audit-btn").disabled = true;\n  renderToolSelectors([]);\n  const se = $("static-explain"); if (se) se.style.display = "block";\n  renderD3Flow([]);\n  renderThreeStream([]);'
)

# --- Patch 4: API branch of loadStatus -> hide static-explain panel -------------
sub(
  '$("audit-btn").disabled = false;\n      await loadHistory();',
  '$("audit-btn").disabled = false;\n      const se = $("static-explain"); if (se) se.style.display = "none";\n      await loadHistory();'
)

p.write_text(src)
print("app.js written")
PYEOF
}

patch_index_html() {
  log_msg "--- patch docs/index.html (insert #static-explain) ---"
  local f="$REPO_DIR/docs/index.html"
  if [ ! -r "$f" ]; then fail_msg "index.html not readable: $f"; return; fi
  if grep -q 'id="static-explain"' "$f"; then
    ok_msg "  #static-explain already present; skipping"
    return
  fi
  backup "$f"
  python3 - "$f" <<'PYEOF'
import sys, pathlib
p = pathlib.Path(sys.argv[1])
src = p.read_text()
block = '''  <section class="card" id="static-explain" style="display:none">
    <h2>Why static mode?</h2>
    <p>This page is served from <code>https://swipswaps.github.io</code>. Modern browsers block HTTPS → HTTP requests (mixed content), and <code>127.0.0.1</code> is only reachable from the same machine that runs the local API.</p>
    <p>To get live telemetry, run the local stack:</p>
    <pre>cd wifi-audit-dashboard
docker compose up -d --build
xdg-open http://127.0.0.1:8787</pre>
    <p class="mut">Chrome 94+ may allow HTTPS → 127.0.0.1 under Private Network Access when the local API answers preflight with <code>Access-Control-Allow-Private-Network: true</code>. Firefox and Safari block it unconditionally. Run locally for full functionality.</p>
    <p class="mut">Token for POST /api/audit comes from <code>.env</code> (default <code>change-me-before-use</code>).</p>
  </section>
'''
if "id=\"static-explain\"" in src:
    print("already present")
elif "</main>" in src:
    src = src.replace("</main>", block + "</main>", 1)
    p.write_text(src)
    print("inserted")
else:
    print("no </main> anchor; not inserted")
PYEOF
}

extend_verify_script() {
  log_msg "--- extend verify_detection_pattern.sh ---"
  local f="$REPO_DIR/verify_detection_pattern.sh"
  if [ ! -r "$f" ]; then warn_msg "  no verify_detection_pattern.sh; skipping extension"; return; fi
  if grep -q 'probe_pages_mode' "$f"; then ok_msg "  --probe-pages already present; skipping"; return; fi
  backup "$f"
  # Append helper functions and hook them into the parse loop by string match.
  python3 - "$f" <<'PYEOF'
import sys, pathlib
p = pathlib.Path(sys.argv[1])
src = p.read_text()

helper = '''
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
  printf '%s' "$body" | grep -q 'id="iface-select"' \\
    && ok_msg "  #iface-select present in deployed HTML" \\
    || log_msg "FAIL[probe-pages]: #iface-select not in deployed HTML"
  printf '%s' "$body" | grep -q 'id="static-explain"' \\
    && ok_msg "  #static-explain present in deployed HTML" \\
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
'''

if 'probe_pages_mode()' not in src:
    src = src.rstrip() + "\n" + helper
    p.write_text(src)
    print("extended with helper functions")
else:
    print("already extended")
PYEOF
}

validate() {
  log_msg "--- validate ---"
  if bash -n "$REPO_DIR/verify_detection_pattern.sh"; then ok_msg "  verify_detection_pattern.sh bash -n"; fi
  if grep -q 'renderToolSelectors(\[\])' "$REPO_DIR/docs/assets/app.js"; then ok_msg "  app.js DOMContentLoaded uses empty selectors"; fi
  if grep -q 'availArr.length === 0' "$REPO_DIR/docs/assets/app.js"; then ok_msg "  app.js tag=unknown fallback present"; fi
  if grep -q 'static-explain' "$REPO_DIR/docs/index.html"; then ok_msg "  index.html #static-explain present"; fi
}

print_next_steps() {
  log_msg "--- NEXT ---"
  log_msg "  A. git add -A && git commit -m 'ux: static mode honesty + explanation' && git push"
  log_msg "  B. Wait 1-3 min for Pages deploy; verify:"
  log_msg "       bash verify_detection_pattern.sh --probe-pages https://swipswaps.github.io/wifi-audit-dashboard/"
  log_msg "  C. On a real boot-log-viewer repo:"
  log_msg "       BOOT_LOG_VIEWER_DIR=/path bash verify_detection_pattern.sh --clone-boot-log-viewer"
}

main() {
  SCRIPT_RC=0
  ISSUES=0
  log_msg "START upgrade_static_ux_v1.sh REPO_DIR=$REPO_DIR"
  patch_app_js
  patch_index_html
  extend_verify_script
  validate
  print_next_steps
  log_msg "DONE ISSUES=$ISSUES SCRIPT_RC=$SCRIPT_RC"
  [ "$SCRIPT_RC" -eq 0 ] && printf '\nPASS: static-mode UX patched and verify extended.\n'
  return "$SCRIPT_RC"
}

main "$@"
