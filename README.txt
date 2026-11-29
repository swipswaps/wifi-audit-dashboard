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
    activate 802.11s, so NM retried every ~45 s, randomising the MAC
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
