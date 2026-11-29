#!/usr/bin/env bash
# wifi_triage_v5.sh
# Purpose: Diagnostic and remediation helper for intermittent Wi-Fi drops on
# Fedora Linux with XFCE (e.g., MacBookPro9,2 running b43 and rtl8xxxu).
#
# Verified Citations:
# - NetworkManager Wireless Settings (wifi.powersave):
#     https://networkmanager.dev/docs/api/latest/settings-wireless.html
# - Linux Kernel USB Autosuspend Documentation:
#     https://www.kernel.org/doc/html/latest/admin-guide/pm/usb-autosuspend.html
# - Linux Wireless Documentation (mac80211 / b43 / cfg80211):
#     https://wireless.docs.kernel.org/
# - Corbet, Rubini, Kroah-Hartman, "Linux Device Drivers", 3rd ed.,
#     ISBN 978-0596005900 (sysfs, driver binding, and device power states).
# - Fall & Stevens, "TCP/IP Illustrated, Vol. 1: The Protocols", 2nd ed.,
#     ISBN 978-0321336316 (multi-homed interfaces, ARP, and routing tables).
#
# Scripting & Safety Rules:
# - Uses python3, awk, grep, find, and curl where text/file/network tasks apply.
# - Never uses sed, set -e, 2>/dev/null, rm -rf, subprocess.run, or exit 1.
# - Exits strictly with 0 (success) or 2 (usage, missing tool, or gate failure).

APPLY_CHANGES=0
DISABLE_IFACE=""
OUT_DIR="./wifi_triage_report_v5"

print_usage() {
    # Print usage details and return control to caller so exit code 0 or 2 is explicit.
    printf '%s\n' "Usage: bash wifi_triage_v5.sh [--apply] [--disable-iface <ifname>] [--out-dir <dir>]"
    printf '%s\n' "  --apply                Write wifi.powersave=2 and set USB power/control=on for detected USB Wi-Fi."
    printf '%s\n' "  --disable-iface NAME   Disconnect secondary interface NAME when --apply is set."
    printf '%s\n' "  --out-dir DIR          Output directory for reports (default: ./wifi_triage_report_v5)."
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --apply)
            APPLY_CHANGES=1
            shift
            ;;
        --disable-iface)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                printf '%s\n' "ERROR: --disable-iface requires an interface name."
                print_usage
                exit 2
            fi
            DISABLE_IFACE="$2"
            shift 2
            ;;
        --out-dir)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                printf '%s\n' "ERROR: --out-dir requires a directory path."
                print_usage
                exit 2
            fi
            OUT_DIR="$2"
            shift 2
            ;;
        -h|--help)
            print_usage
            exit 0
            ;;
        *)
            printf '%s\n' "ERROR: Unrecognized argument: $1"
            print_usage
            exit 2
            ;;
    esac
done

# Verification gate 1: ensure required CLI tools exist before collecting data.
for req_cmd in python3 awk grep find nmcli ip journalctl dmesg; do
    if ! command -v "$req_cmd" > /dev/null; then
        printf '%s\n' "ERROR: Missing required command: $req_cmd"
        exit 2
    fi
done

# Verification gate 2: ensure output directory exists and is writable.
mkdir -p "$OUT_DIR"
if [ ! -d "$OUT_DIR" ] || [ ! -w "$OUT_DIR" ]; then
    printf '%s\n' "ERROR: Output directory is not a writable directory: $OUT_DIR"
    exit 2
fi

# Collect read-only network, journal, and kernel ring-buffer diagnostics
# (ref: TCP/IP Illustrated Vol. 1, ISBN 978-0321336316;
#  https://wireless.docs.kernel.org/).
nmcli device status > "$OUT_DIR/nmcli_device_status.txt"
ip -br addr > "$OUT_DIR/ip_addr.txt"
ip route show > "$OUT_DIR/ip_route.txt"
journalctl -b -u NetworkManager --no-pager -n 80 > "$OUT_DIR/nm_journal_tail.txt"
dmesg -T | grep -iE 'b43|rtl8xxxu|wlp|wl|wifi|firmware|usb|deauth|disassoc' | awk 'BEGIN{n=0} {print; n++} END{if(n==0) print "NO_MATCHING_DMESG_ENTRIES"}' > "$OUT_DIR/dmesg_wifi_usb.txt"

# Discover wireless interfaces and walk sysfs dynamically to find USB power/control
# (ref: Linux Device Drivers 3rd ed., ISBN 978-0596005900;
#  https://www.kernel.org/doc/html/latest/admin-guide/pm/usb-autosuspend.html).
python3 - "$OUT_DIR" <<'PYEOF'
import os
import sys

out_dir = sys.argv[1]
net_dir = "/sys/class/net"
rows = []

if os.path.isdir(net_dir):
    for iface in sorted(os.listdir(net_dir)):
        w_dir = os.path.join(net_dir, iface, "wireless")
        dev_link = os.path.join(net_dir, iface, "device")
        if os.path.isdir(w_dir) or iface.startswith("wl"):
            real_dev = os.path.realpath(dev_link) if os.path.exists(dev_link) else "none"
            drv_link = os.path.join(dev_link, "driver")
            drv_name = os.path.basename(os.path.realpath(drv_link)) if os.path.exists(drv_link) else "unknown"

            usb_ctrl = "n/a"
            usb_val = "n/a"
            cur = real_dev if real_dev != "none" else ""
            while cur and cur != "/":
                ctrl_candidate = os.path.join(cur, "power", "control")
                if os.path.isfile(os.path.join(cur, "idVendor")) and os.path.isfile(ctrl_candidate):
                    usb_ctrl = ctrl_candidate
                    try:
                        with open(ctrl_candidate, "r", encoding="utf-8") as fh:
                            usb_val = fh.read().strip()
                    except OSError as err:
                        usb_val = f"unreadable:{err}"
                    break
                cur = os.path.dirname(cur)

            rows.append(
                f"iface={iface} driver={drv_name} sysfs_dev={real_dev} usb_power_control={usb_ctrl} usb_power_val={usb_val}"
            )

inv_path = os.path.join(out_dir, "wireless_sysfs_inventory.txt")
with open(inv_path, "w", encoding="utf-8") as out_fh:
    if rows:
        for r in rows:
            print(r)
            out_fh.write(r + "\n")
    else:
        line = "No wireless interfaces found in /sys/class/net."
        print(line)
        out_fh.write(line + "\n")
PYEOF

# Verification gate 3: confirm all primary diagnostic artifacts exist and are non-empty.
for art in nmcli_device_status.txt ip_addr.txt ip_route.txt nm_journal_tail.txt dmesg_wifi_usb.txt wireless_sysfs_inventory.txt; do
    if [ ! -s "$OUT_DIR/$art" ]; then
        printf '%s\n' "ERROR: Missing or empty diagnostic artifact: $OUT_DIR/$art"
        exit 2
    fi
done

if [ "$APPLY_CHANGES" -eq 1 ]; then
    # Verification gate 4: ensure /etc/NetworkManager/conf.d is writable before mutating.
    nm_dropin_dir="/etc/NetworkManager/conf.d"
    nm_dropin_file="$nm_dropin_dir/99-disable-wifi-powersave.conf"
    mkdir -p "$nm_dropin_dir"
    if [ ! -d "$nm_dropin_dir" ] || [ ! -w "$nm_dropin_dir" ]; then
        printf '%s\n' "ERROR: Insufficient permissions to write $nm_dropin_file (run with root/sudo)."
        exit 2
    fi

    # Set wifi.powersave = 2 (disable Wi-Fi power saving) per NetworkManager docs:
    # https://networkmanager.dev/docs/api/latest/settings-wireless.html
    printf '[connection]\nwifi.powersave = 2\n' > "$nm_dropin_file"
    if [ ! -s "$nm_dropin_file" ]; then
        printf '%s\n' "ERROR: Failed to write non-empty config: $nm_dropin_file"
        exit 2
    fi

    # Disable USB autosuspend ('on') on any USB Wi-Fi device discovered in sysfs:
    # https://www.kernel.org/doc/html/latest/admin-guide/pm/usb-autosuspend.html
    while IFS= read -r inv_line; do
        ctrl_path=$(printf '%s\n' "$inv_line" | awk '{for(i=1;i<=NF;i++) if($i ~ /^usb_power_control=/){sub(/^usb_power_control=/,"",$i); print $i}}')
        if [ -n "$ctrl_path" ] && [ "$ctrl_path" != "n/a" ]; then
            if [ ! -w "$ctrl_path" ]; then
                printf '%s\n' "ERROR: Cannot write to USB power control node: $ctrl_path"
                exit 2
            fi
            printf '%s\n' "on" > "$ctrl_path"
            printf '%s\n' "Updated $ctrl_path -> on"
        fi
    done < "$OUT_DIR/wireless_sysfs_inventory.txt"

    if [ -n "$DISABLE_IFACE" ]; then
        nmcli device disconnect "$DISABLE_IFACE"
        printf '%s\n' "Disconnected interface: $DISABLE_IFACE"
    fi

    nmcli general reload
    nmcli device status > "$OUT_DIR/nmcli_device_status_post_apply.txt"
    if [ ! -s "$OUT_DIR/nmcli_device_status_post_apply.txt" ]; then
        printf '%s\n' "ERROR: Post-apply nmcli status artifact is empty."
        exit 2
    fi
fi

printf '%s\n' "SUCCESS: wifi_triage_v5.sh finished cleanly; report dir: $OUT_DIR"
exit 0
