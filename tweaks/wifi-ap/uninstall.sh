#!/bin/sh
# WiFi Access Point — Uninstall
# Removes WiFi AP autostart from start_wifi.sh (and legacy stage_wifi.sh)

TWEAK_DIR="${TWEAK_DIR:-$(dirname "$0")}"
LIB="${TWEAKS_LIB:-/data_persist/tweaks/lib/patch.sh}"
[ -f "$LIB" ] || LIB="$TWEAK_DIR/../../lib/patch.sh"
. "$LIB"

START_WIFI="/jci/scripts/start_wifi.sh"
STAGE_WIFI="/jci/scripts/stage_wifi.sh"

FOUND=0

if grep -q 'tweaks:wifi-ap:begin' "$START_WIFI" 2>/dev/null; then
    patch_begin "$START_WIFI" "wifi-ap"
    patch_remove_block "tweaks:wifi-ap" "WiFi AP block from start_wifi.sh"
    patch_verify_not 'tweaks:wifi-ap' "markers removed"
    RES=$(patch_commit)
    RET=$?
    if [ $RET -ne 0 ]; then echo "$RES"; exit 1; fi
    echo "$RES"
    FOUND=1
fi

# Legacy cleanup: remove from stage_wifi.sh if present (old versions patched there)
if grep -q 'tweaks:wifi-ap:begin' "$STAGE_WIFI" 2>/dev/null; then
    patch_begin "$STAGE_WIFI" "wifi-ap"
    patch_remove_block "tweaks:wifi-ap" "WiFi AP block from stage_wifi.sh (legacy)"
    patch_verify_not 'tweaks:wifi-ap' "markers removed"
    RES=$(patch_commit)
    echo "$RES"
    FOUND=1
fi

[ $FOUND -eq 0 ] && echo "Not installed" && exit 0

[ "${NO_REBOOT:-0}" != "1" ] && (sleep 5 && reboot) >/dev/null 2>&1 &
