#!/bin/sh
# WiFi Access Point — Install
# Enables WiFi AP on the CMU with iptables flush.
# Patches start_wifi.sh (runs AFTER wl12xx WiFi module is loaded).
# Boot order per sm.conf: stage_wifi → start_wifi (loads module) → our block.

TWEAK_DIR="${TWEAK_DIR:-$(dirname "$0")}"
LIB="${TWEAKS_LIB:-/data_persist/tweaks/lib/patch.sh}"
[ -f "$LIB" ] || LIB="$TWEAK_DIR/../../lib/patch.sh"
. "$LIB"

START_WIFI="/jci/scripts/start_wifi.sh"

if [ ! -f "$START_WIFI" ]; then
    echo "E1: start_wifi.sh not found"
    exit 1
fi

if grep -q '# tweaks:wifi-ap:begin' "$START_WIFI" 2>/dev/null; then
    echo "Already installed"
    echo "OK"
    exit 0
fi

patch_begin "$START_WIFI" "wifi-ap"

patch_append_block "tweaks:wifi-ap" \
'/jci/scripts/jci-fw.sh stop 2>/dev/null
/jci/scripts/jci-wifiap.sh start 2>/dev/null' \
"WiFi AP: disable firewall + start AP after module loaded"

patch_verify 'tweaks:wifi-ap:begin' "marker exists"

RES=$(patch_commit)
RET=$?

if [ $RET -ne 0 ]; then
    echo "$RES"
    exit 1
fi
echo "$RES"

# Apply immediately (load module → drop firewall → start AP)
/jci/scripts/start_wifi.sh 2>/dev/null || true
/jci/scripts/jci-fw.sh stop 2>/dev/null || true
/jci/scripts/jci-wifiap.sh start 2>/dev/null || true
echo "WiFi AP enabled (192.168.53.1)"
