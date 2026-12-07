#!/bin/sh
# Tweaks Manager 3.0 — USB Runner
# Flow: lock → log → snapshot → verify → detect state → menu → act.
#   If running: show info, exit.
#   If installed: Start Manager / Recovery / Close.
#   If not installed: Install / Recovery / Close.
#   First install: offer reboot (one-time, for opera.ini UserJS activation).
#   Subsequent starts: exit silently, Opera overlay appears on next screen tap.
#
# Trigger: CVE-2024-8359 .up filename injection → t trampoline → this script.

MYDIR=$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")
TWEAKSD_USB="$MYDIR/tweaks-manager/installer/tweaksd"
USERJS_SRC="$MYDIR/tweaks-manager/jci-app/tweaks-menu.js"
LIB_SRC="$MYDIR/tweaks-manager/lib/patch.sh"
STOCK_DIR="$MYDIR/tweaks-manager/stock-scripts"
DLG=/jci/tools/jci-dialog
TITLE="Tweaks Manager"
USB_VER_FILE="$MYDIR/tweaks-manager/VERSION"
if [ -f "$USB_VER_FILE" ]; then
    VERSION=$(cat "$USB_VER_FILE" | tr -d '[:space:]')
else
    VERSION="0.0.0"
fi
LOCKDIR="/tmp/tweaks-manager.lock"

hwclock --hctosys 2>/dev/null
echo 1 > "/sys/class/gpio/Watchdog Disable/value" 2>/dev/null

# ── Parse firmware ──────────────────────────────────────────────────
FW=$(grep '^JCI_SW_VER=' /jci/version.ini 2>/dev/null | cut -d'"' -f2 | sed 's/MAZ_CMU-150_//')
: "${FW:=??}"
FLAVOR=$(grep '^JCI_SW_FLAVOR=' /jci/version.ini 2>/dev/null | cut -d'"' -f2 | sed 's/cmu150_//')
ARCH=$(uname -m 2>/dev/null || echo "??")
STAMP=$(date "+%Y%m%d-%H%M%S" 2>/dev/null || echo "unknown")
TS=$(date "+%Y-%m-%d %H:%M:%S" 2>/dev/null || echo "??")
FACTS="v$VERSION | FW ${FW:-?} ${FLAVOR:-?} | $ARCH | $STAMP"

# ── Lock (mkdir-based, with stale recovery) ─────────────────────────
take_lock() {
    if mkdir "$LOCKDIR" 2>/dev/null; then
        echo $$ > "$LOCKDIR/pid"
        return 0
    fi
    OLDPID=$(cat "$LOCKDIR/pid" 2>/dev/null)
    if [ -n "$OLDPID" ] && ! kill -0 "$OLDPID" 2>/dev/null; then
        rm -rf "$LOCKDIR"
        mkdir "$LOCKDIR" 2>/dev/null && echo $$ > "$LOCKDIR/pid" && return 0
    fi
    return 1
}

release_lock() {
    rm -rf "$LOCKDIR" 2>/dev/null
}

if ! take_lock; then
    [ -x "$DLG" ] && "$DLG" --info --no-cancel --title "$TITLE" \
        --text "Already running.\nWait for the previous operation to finish." &
    sleep 5; killall -q jci-dialog 2>/dev/null
    exit 1
fi
cleanup() {
    release_lock
}
trap 'cleanup' EXIT

# ── Remount USB rw for logging ──────────────────────────────────────
MNT=$(awk -v d="$MYDIR/" 'index(d, $2 "/") == 1 && length($2) > length(m) { m = $2 } END { print m }' /proc/mounts 2>/dev/null)
[ -n "$MNT" ] && [ "$MNT" != / ] && mount -o remount,rw "$MNT" 2>/dev/null

LOGBASE="$MYDIR/logs"
LOGNOTE=""
if ! { mkdir -p "$LOGBASE" && touch "$LOGBASE/.w" && rm -f "$LOGBASE/.w"; } 2>/dev/null; then
    LOGBASE=/tmp/tweaks-logs
    LOGNOTE="USB read-only: logs in $LOGBASE on the unit"
    mkdir -p "$LOGBASE"
fi

n=$(ls -d "$LOGBASE"/[0-9][0-9][0-9]_* 2>/dev/null | sed 's#.*/\([0-9]*\)_.*#\1#' | sort -n | tail -1)
n=$(echo "${n:-0}" | sed 's/^0*//'); n=$(( ${n:-0} + 1 )); n=$(printf '%03d' "$n" 2>/dev/null || echo "$n")
RUN="$LOGBASE/${n}_run_$STAMP"
mkdir -p "$RUN"
LOG="$RUN/run.log"

# ── SINGLE exec redirect — captures EVERYTHING from here on ────────
exec > "$LOG" 2>&1

echo "=== Tweaks Manager runner | $FACTS | uptime $(cut -d' ' -f1 /proc/uptime 2>/dev/null) | from $MYDIR | mount $MNT"
[ -n "$LOGNOTE" ] && echo "NOTE: $LOGNOTE"

log() { echo "[$(date "+%H:%M:%S" 2>/dev/null)] $*"; }

# ── Portable sed -i (macOS needs '', busybox does not) ─────────────
_sed_i() {
    if [ "$(uname)" = "Darwin" ]; then
        sed -i '' "$@"
    else
        sed -i "$@"
    fi
}

# ── Panel fallback (XSS progress for JCI GUI) ──────────────────────
panel() {
    echo "window.__usbStatus='$1';" > /tmp/tweaks-usb-status.js 2>/dev/null
}

# ── Result (photographable screen + file) ───────────────────────────
result() {
    CODE="$1"; HEAD="$2"; DETAIL="$3"; ADVICE="${4:-}"
    case "$CODE" in
        OK) TEXT="$HEAD" ;;
        *)  TEXT="ERROR $CODE: $HEAD" ;;
    esac
    [ -n "$DETAIL" ] && TEXT="$TEXT\n$DETAIL"
    [ -n "$ADVICE" ] && TEXT="$TEXT\n$ADVICE"
    TEXT="$TEXT\n$FACTS"
    [ -n "$LOGNOTE" ] && TEXT="$TEXT\n$LOGNOTE"
    printf '%b\n' "$TEXT" > "$RUN/RESULT.txt"
    echo "log: $(basename "$LOGBASE")/$(basename "$RUN")" >> "$RUN/RESULT.txt"
    cp "$RUN/RESULT.txt" "$LOGBASE/LAST_RESULT.txt" 2>/dev/null
    snapshot
    panel "$CODE: $HEAD"
    if [ -x "$DLG" ]; then
        "$DLG" --info --no-cancel --title "$TITLE" \
            --text "$(printf '%b' "$TEXT")\n\nLog: $(basename "$LOGBASE")/$(basename "$RUN")" &
        sleep 8; kill $! 2>/dev/null
    fi
}

# ── System snapshot ─────────────────────────────────────────────────
snapshot() {
    {
        echo "=== $TITLE | $FACTS | uptime $(cut -d' ' -f1 /proc/uptime 2>/dev/null)"
        echo "--- version.ini"
        grep -E '^JCI_(SW_VER|SW_FLAVOR|SW_VER_PATCH|OEM_PART_NUMBER)=' /jci/version.ini 2>&1
        echo "--- mounts"
        (mount 2>/dev/null || cat /proc/mounts 2>/dev/null) | grep -E 'jci|data_persist|system|rootfs|sd[a-d]'
        echo "--- df"
        df -k / /data_persist 2>/dev/null
        echo "--- board type"
        if [ -x /jci/scripts/get_board_type.sh ]; then
            /jci/scripts/get_board_type.sh >/dev/null 2>&1; echo "exit=$?"
        else
            echo "get_board_type.sh not found"
        fi
        echo "--- opera.ini userjs"
        grep -i 'user javascript' /jci/opera/opera_home/opera.ini 2>&1
        echo "--- userjs dir"
        ls -la /jci/opera/opera_dir/userjs/ 2>&1
        echo "--- data_persist/tweaks"
        ls -la /data_persist/tweaks/ 2>&1
        echo "--- data_persist/tweaks/installed"
        ls -la /data_persist/tweaks/installed/ 2>&1
        echo "--- data_persist/tweaks/lib"
        ls -la /data_persist/tweaks/lib/ 2>&1
        echo "--- data_persist/tweaks/backups"
        ls -la /data_persist/tweaks/backups/ 2>&1
        echo "--- tweaksd.log tail"
        tail -50 /data_persist/tweaks/tweaksd.log 2>&1
        echo "--- stage_wifi.sh markers"
        grep -n 'tweaks:' /jci/scripts/stage_wifi.sh 2>&1
        echo "--- start_wifi.sh markers"
        grep -n 'tweaks:' /jci/scripts/start_wifi.sh 2>&1
        echo "--- processes"
        ps aux 2>/dev/null | grep -E 'tweaks|opera|jci' | grep -v grep
        echo "--- dmesg tail"
        dmesg 2>/dev/null | tail -20
    } > "$RUN/system.txt" 2>&1
}
snapshot
log "Snapshot saved"

# ── MD5 verification ────────────────────────────────────────────────
if [ -f "$MYDIR/MD5SUM" ]; then
    log "Verifying USB file integrity..."
    panel "Checking files..."
    cd "$MYDIR" && grep -v -E '\._|\.fseventsd|\.Spotlight|\.DS_Store|\.Trashes' MD5SUM \
        | md5sum -c - > "$RUN/md5check.txt" 2>&1
    if [ $? -ne 0 ]; then
        log "FATAL: MD5 verification failed"
        cat "$RUN/md5check.txt"
        result "E_MD5" "USB file integrity check failed." "Re-download the package." ""
        exit 1
    fi
    cd /
    log "MD5 verification passed"
fi

# ── Preflight ───────────────────────────────────────────────────────
if [ ! -x "$DLG" ]; then
    log "FATAL: jci-dialog not found at $DLG"
    echo "E1: jci-dialog not found"
    exit 1
fi

if [ ! -x "$TWEAKSD_USB" ]; then
    log "FATAL: tweaksd binary not found at $TWEAKSD_USB"
    result "E_NOFILE" "tweaksd binary not found on USB." "Re-create the USB stick." ""
    exit 1
fi

# ── Firmware warning ────────────────────────────────────────────────
FW_NUM=$(echo "$FW" | sed 's/[A-Za-z]*$//')
if [ "$FW_NUM" != "74.00.324" ] && [ "$FW_NUM" != "74.00.333" ]; then
    log "WARNING: firmware $FW — not 74.00.324 or 74.00.333"
    "$DLG" --question --title "Check Firmware" \
        --text "WARNING: Firmware $FW detected.\n\nTested on 74.00.324 and 74.00.333.\nVerify your version before continuing.\n\n$FACTS" \
        --ok-label "Continue anyway" --cancel-label "Cancel"
    if [ $? -ne 0 ]; then
        log "User cancelled on FW warning"
        exit 0
    fi
    log "User continued despite FW warning"
fi

# ── Detect state ───────────────────────────────────────────────────
CMU_TWEAKSD="/data_persist/tweaks/installer/tweaksd"
CMU_VER_FILE="/data_persist/tweaks/VERSION"
INSTALLED=0
RUNNING=0
CMU_VER=""

if [ -x "$CMU_TWEAKSD" ] && [ -f "$CMU_VER_FILE" ]; then
    INSTALLED=1
    CMU_VER=$(cat "$CMU_VER_FILE" | tr -d '[:space:]')
fi

if [ -f /tmp/tweaksd.pid ]; then
    TPID=$(cat /tmp/tweaksd.pid 2>/dev/null)
    if [ -n "$TPID" ] && kill -0 "$TPID" 2>/dev/null; then
        RUNNING=1
    fi
fi

log "State: installed=$INSTALLED running=$RUNNING cmu_ver=${CMU_VER:-none} usb_ver=$VERSION"

# ── Already running → check if update needed ─────────────────────
if [ $RUNNING -eq 1 ]; then
    if [ "$CMU_VER" = "$VERSION" ]; then
        log "tweaksd already running (PID $TPID), same version"
        WIFI_IP=$(ifconfig wlan0 2>/dev/null | grep 'inet addr' | sed 's/.*inet addr:\([^ ]*\).*/\1/')
        if [ -z "$WIFI_IP" ]; then
            log "WiFi AP not active, activating..."
            panel "Restarting WiFi..."
            /jci/scripts/start_wifi.sh 2>/dev/null
            /jci/scripts/jci-fw.sh stop 2>/dev/null
            /jci/scripts/jci-wifiap.sh start 2>/dev/null
            sleep 2
            WIFI_IP=$(ifconfig wlan0 2>/dev/null | grep 'inet addr' | sed 's/.*inet addr:\([^ ]*\).*/\1/')
            log "WiFi AP reactivated: IP=${WIFI_IP:-none}"
        fi
        WIFI_SSID=""
        if [ -f /tmp/current-session-hostapd.conf ]; then
            WIFI_SSID=$(grep -m1 '^ssid=' /tmp/current-session-hostapd.conf 2>/dev/null | cut -d= -f2)
        fi
        [ -z "$WIFI_SSID" ] && WIFI_SSID=$(iwconfig wlan0 2>/dev/null | grep -o 'ESSID:"[^"]*"' | cut -d'"' -f2)
        [ -z "$WIFI_SSID" ] && WIFI_SSID="(check WiFi settings)"
        WIFI_URL="http://${WIFI_IP:-192.168.53.1}:8035"
        "$DLG" --info --no-cancel --title "$TITLE" \
            --text "Manager v$VERSION already running.\n\nWiFi: $WIFI_SSID\n$WIFI_URL\n\n$FACTS"
        log "User dismissed already-running dialog"
        exit 0
    else
        log "tweaksd running (PID $TPID) but version mismatch: cmu=$CMU_VER usb=$VERSION — killing for update"
        kill "$TPID" 2>/dev/null
        sleep 1
        kill -9 "$TPID" 2>/dev/null
        rm -f /tmp/tweaksd.pid
        RUNNING=0
        log "Old tweaksd killed, proceeding with update"
    fi
fi

# ── Version comparison (returns 0 if $1 > $2, 1 if equal, 2 if $1 < $2) ──
ver_cmp() {
    a1=$(echo "$1" | cut -d. -f1); a1=${a1:-0}
    b1=$(echo "$1" | cut -d. -f2); b1=${b1:-0}
    c1=$(echo "$1" | cut -d. -f3); c1=${c1:-0}
    a2=$(echo "$2" | cut -d. -f1); a2=${a2:-0}
    b2=$(echo "$2" | cut -d. -f2); b2=${b2:-0}
    c2=$(echo "$2" | cut -d. -f3); c2=${c2:-0}
    [ "$a1" -gt "$a2" ] && return 0; [ "$a1" -lt "$a2" ] && return 2
    [ "$b1" -gt "$b2" ] && return 0; [ "$b1" -lt "$b2" ] && return 2
    [ "$c1" -gt "$c2" ] && return 0; [ "$c1" -lt "$c2" ] && return 2
    return 1
}

# ── Main menu (3 buttons: ok / cancel / close) ────────────────────
if [ $INSTALLED -eq 1 ]; then
    if [ "$CMU_VER" = "$VERSION" ]; then
        MENU_TEXT="Manager v$VERSION installed on CMU.\nFirmware: $FW\n\nChoose an action:"
        OK_LABEL="Start Manager"
    else
        ver_cmp "$VERSION" "$CMU_VER"
        VCMP=$?
        if [ $VCMP -eq 2 ]; then
            MENU_TEXT="WARNING: downgrade!\nCMU has v${CMU_VER:-?}, USB has v$VERSION.\nFirmware: $FW\n\nChoose an action:"
            OK_LABEL="Downgrade & Start"
            log "WARNING: USB v$VERSION is OLDER than CMU v$CMU_VER"
        else
            MENU_TEXT="Update available: v${CMU_VER:-?} -> v$VERSION.\nFirmware: $FW\n\nChoose an action:"
            OK_LABEL="Update & Start"
        fi
    fi
else
    MENU_TEXT="Manager not installed.\nFirmware: $FW\n\nChoose an action:"
    OK_LABEL="Install"
fi

"$DLG" --3-button-dialog --title="$TITLE" \
    --text="$MENU_TEXT" \
    --ok-label="$OK_LABEL" --cancel-label="Recovery" --button3-label="Close"
RC=$?

if [ $RC -eq 0 ]; then
    ACTION="start"
    log "User chose: $OK_LABEL"
elif [ $RC -eq 1 ]; then
    ACTION="recovery"
    log "User chose: Recovery"
else
    log "User closed menu (rc=$RC)"
    exit 0
fi

# ══════════════════════════════════════════════════════════════════
# RECOVERY
# ══════════════════════════════════════════════════════════════════
if [ "$ACTION" = "recovery" ]; then
    "$DLG" --3-button-dialog --title="$TITLE - Recovery" \
        --text="Choose recovery option:\n\nUninstall Tweaks — remove tweaks, keep manager\nFull Reset — remove everything, factory state\n\n$FACTS" \
        --ok-label="Uninstall Tweaks" --cancel-label="Full Reset" --button3-label="Close"
    RC=$?

    if [ $RC -eq 0 ]; then
        RMODE="uninstall"
        log "User chose: Uninstall Tweaks"
    elif [ $RC -eq 1 ]; then
        RMODE="reset"
        log "User chose: Full Reset"
    else
        log "User closed recovery menu"
        exit 0
    fi

    log "=== RECOVERY: $RMODE ==="
    panel "Recovery..."

    killall tweaksd 2>/dev/null && log "Killed tweaksd"
    killall sshd 2>/dev/null && log "Killed sshd"

    if [ -d /data_persist/tweaks/installed ]; then
        mkdir -p /data_persist/tweaks/lib
        [ -f "$LIB_SRC" ] && cp "$LIB_SRC" /data_persist/tweaks/lib/patch.sh

        mount -o remount,rw / 2>/dev/null
        for TDIR in /data_persist/tweaks/installed/*/; do
            [ -d "$TDIR" ] || continue
            TID=$(basename "$TDIR")
            if [ -x "$TDIR/uninstall.sh" ]; then
                log "Running uninstall for $TID..."
                TWEAK_DIR="$TDIR" TWEAKS_LIB="/data_persist/tweaks/lib/patch.sh" NO_REBOOT=1 \
                    sh "$TDIR/uninstall.sh" >> "$LOG" 2>&1 || log "WARN: uninstall $TID exited $?"
            else
                log "WARN: no uninstall.sh for $TID, skipping"
            fi
        done
    else
        mount -o remount,rw / 2>/dev/null
    fi

    if [ -f /jci/opera/opera_dir/userjs/tweaks-menu.js ]; then
        rm -f /jci/opera/opera_dir/userjs/tweaks-menu.js
        log "Removed tweaks-menu.js"
    fi

    OPERA_INI="/jci/opera/opera_home/opera.ini"
    if [ -f "$OPERA_INI" ]; then
        _sed_i '/^User JavaScript=1$/d' "$OPERA_INI" 2>/dev/null
        _sed_i '/^User JavaScript File=/d' "$OPERA_INI" 2>/dev/null
        log "Cleaned opera.ini"
    fi

    STAGE_WIFI="/jci/scripts/stage_wifi.sh"
    START_WIFI="/jci/scripts/start_wifi.sh"

    # Clean start_wifi.sh markers (v3.0.18+ patches wifi-ap here)
    if [ -f "$START_WIFI" ]; then
        for MARKER in wifi-ap ssh-access; do
            if grep -q "# tweaks:${MARKER}:begin" "$START_WIFI" 2>/dev/null; then
                _sed_i "/# tweaks:${MARKER}:begin/,/# tweaks:${MARKER}:end/d" "$START_WIFI" 2>/dev/null
                log "Removed tweaks:${MARKER} from start_wifi.sh"
            fi
        done
        if [ -f "${START_WIFI}.tweaks-bak" ]; then
            cp "${START_WIFI}.tweaks-bak" "$START_WIFI"
            log "Restored start_wifi.sh from .tweaks-bak"
        elif [ -f "$STOCK_DIR/start_wifi.sh" ]; then
            cp "$STOCK_DIR/start_wifi.sh" "$START_WIFI"
            log "Restored start_wifi.sh from stock firmware"
        fi
    fi

    # Clean stage_wifi.sh — markers first, then legacy non-marker mods
    if [ -f "$STAGE_WIFI" ]; then
        for MARKER in wifi-ap ssh-access; do
            if grep -q "# tweaks:${MARKER}:begin" "$STAGE_WIFI" 2>/dev/null; then
                _sed_i "/# tweaks:${MARKER}:begin/,/# tweaks:${MARKER}:end/d" "$STAGE_WIFI" 2>/dev/null
                log "Removed tweaks:${MARKER} from stage_wifi.sh"
            fi
        done
        if [ -f "${STAGE_WIFI}.tweaks-bak" ]; then
            cp "${STAGE_WIFI}.tweaks-bak" "$STAGE_WIFI"
            log "Restored stage_wifi.sh from .tweaks-bak"
        elif [ -f "$STOCK_DIR/stage_wifi.sh" ]; then
            cp "$STOCK_DIR/stage_wifi.sh" "$STAGE_WIFI"
            log "Restored stage_wifi.sh from stock firmware"
        elif grep -qE 'jci-wifiap|iptables|sshd|tweaks:' "$STAGE_WIFI" 2>/dev/null; then
            printf '#!/bin/sh\n' > "$STAGE_WIFI"
            log "Replaced stage_wifi.sh with clean stub (no backup, no stock)"
        fi
    fi

    mount -o remount,ro / 2>/dev/null

    if [ "$RMODE" = "reset" ]; then
        rm -rf /data_persist/tweaks 2>/dev/null && log "Removed /data_persist/tweaks"
        log "=== Full Reset complete ==="
        result "OK" "Full Reset complete." "All traces removed.\nCMU will reboot now." ""
        sync; sleep 3; reboot
        exit 0
    fi

    rm -rf /data_persist/tweaks/installed 2>/dev/null && log "Removed installed tweaks dir"
    log "=== Uninstall complete ==="

    "$DLG" --question --title "$TITLE" \
        --text "Tweaks uninstalled.\nManager is still installed on CMU.\n\nReboot recommended.\n\n$FACTS" \
        --ok-label "Reboot" --cancel-label "Stay"
    if [ $? -eq 0 ]; then
        log "User chose reboot after uninstall"
        sync; sleep 3; reboot
    else
        log "User chose stay after uninstall"
    fi
    exit 0
fi

# ══════════════════════════════════════════════════════════════════
# INSTALL / UPDATE (if needed)
# ══════════════════════════════════════════════════════════════════
if [ $INSTALLED -eq 0 ] || [ "$CMU_VER" != "$VERSION" ]; then
    log "Installing tweaksd v$VERSION to CMU..."
    panel "Installing..."

    mkdir -p /data_persist/tweaks/installer
    mkdir -p /data_persist/tweaks/installed
    mkdir -p /data_persist/tweaks/backups
    mkdir -p /data_persist/tweaks/scripts
    mkdir -p /data_persist/tweaks/lib

    cp "$TWEAKSD_USB" /data_persist/tweaks/installer/tweaksd
    chmod +x /data_persist/tweaks/installer/tweaksd
    [ -f "$LIB_SRC" ] && cp "$LIB_SRC" /data_persist/tweaks/lib/patch.sh
    echo "$VERSION" > "$CMU_VER_FILE"

    log "tweaksd v$VERSION installed to /data_persist/tweaks/installer/"
    INSTALLED=1
else
    log "tweaksd v$VERSION already installed, skipping copy"
    mkdir -p /data_persist/tweaks/lib
    [ -f "$LIB_SRC" ] && cp "$LIB_SRC" /data_persist/tweaks/lib/patch.sh
fi

# ══════════════════════════════════════════════════════════════════
# START TWEAKSD
# ══════════════════════════════════════════════════════════════════
log "Starting tweaksd from CMU install..."
panel "Starting daemon..."

WIZARD_DIR="$MYDIR/wizard"
"$CMU_TWEAKSD" -w "$WIZARD_DIR" </dev/null >/dev/null 2>&1
sleep 2

TPID=$(cat /tmp/tweaksd.pid 2>/dev/null)
if [ -n "$TPID" ] && kill -0 "$TPID" 2>/dev/null; then
    log "tweaksd running (PID $TPID) from $CMU_TWEAKSD, wizard=$WIZARD_DIR"
    panel "tweaksd running"
else
    log "CMU binary failed, trying USB binary as fallback..."
    "$TWEAKSD_USB" -w "$WIZARD_DIR" </dev/null >/dev/null 2>&1
    sleep 2
    TPID=$(cat /tmp/tweaksd.pid 2>/dev/null)
    if [ -n "$TPID" ] && kill -0 "$TPID" 2>/dev/null; then
        log "tweaksd running from USB fallback (PID $TPID)"
    else
        log "FATAL: tweaksd failed to start"
        result "E_DAEMON" "tweaksd failed to start." "Check logs." ""
        exit 1
    fi
fi

# ══════════════════════════════════════════════════════════════════
# CLEANUP LEGACY OPERA OVERLAY
# ══════════════════════════════════════════════════════════════════
OPERA_USERJS="/jci/opera/opera_dir/userjs/tweaks-menu.js"
if [ -f "$OPERA_USERJS" ]; then
    mount -o remount,rw / 2>/dev/null
    rm -f "$OPERA_USERJS"
    log "Removed legacy Opera overlay: $OPERA_USERJS"
    mount -o remount,ro / 2>/dev/null
fi

# ══════════════════════════════════════════════════════════════════
# ACTIVATE WIFI AP
# ══════════════════════════════════════════════════════════════════
log "Activating WiFi AP..."
panel "Starting WiFi..."

/jci/scripts/start_wifi.sh 2>/dev/null
WIFI_RC=$?
log "start_wifi.sh rc=$WIFI_RC"

/jci/scripts/jci-fw.sh stop 2>/dev/null
log "jci-fw.sh stop rc=$?"

/jci/scripts/jci-wifiap.sh start 2>/dev/null
log "jci-wifiap.sh start rc=$?"

sleep 2
WIFI_IP=$(ifconfig wlan0 2>/dev/null | grep 'inet addr' | sed 's/.*inet addr:\([^ ]*\).*/\1/')
if [ -n "$WIFI_IP" ]; then
    log "WiFi AP active: $WIFI_IP"
else
    log "WARNING: WiFi AP may not have started (no IP on wlan0)"
fi

log "tweaksd port 8035:"
wget -q -O - http://127.0.0.1:8035/api/version 2>&1 || log "tweaksd not responding on port 8035"

# ── Detect SSID (runtime hostapd config first, then iwconfig, then static configs) ──
WIFI_SSID=""
if [ -f /tmp/current-session-hostapd.conf ]; then
    WIFI_SSID=$(grep -m1 '^ssid=' /tmp/current-session-hostapd.conf 2>/dev/null | cut -d= -f2)
fi
if [ -z "$WIFI_SSID" ]; then
    WIFI_SSID=$(iwconfig wlan0 2>/dev/null | grep -o 'ESSID:"[^"]*"' | cut -d'"' -f2)
fi
if [ -z "$WIFI_SSID" ]; then
    for _hconf in /tmp/hostapd*.conf /etc/hostapd*.conf /jci/settings/hostapd*.conf; do
        [ -f "$_hconf" ] && WIFI_SSID=$(grep -m1 '^ssid=' "$_hconf" 2>/dev/null | cut -d= -f2)
        [ -n "$WIFI_SSID" ] && break
    done
fi
[ -z "$WIFI_SSID" ] && WIFI_SSID="(check WiFi settings)"
log "Detected SSID: $WIFI_SSID"

WIFI_URL="http://${WIFI_IP:-192.168.53.1}:8035"

# ── Show connection dialog ────────────────────────────────────────
"$DLG" --info --title "$TITLE" \
    --text "WiFi: $WIFI_SSID\n\nTweaks Manager:\n$WIFI_URL\n\n$FACTS" \
    --ok-label "OK"
log "User dismissed connection dialog"

# ══════════════════════════════════════════════════════════════════
# DONE — WiFi AP active, phone UI available
# ══════════════════════════════════════════════════════════════════
log "=== Tweaks Manager ready ==="
log "--- final state ---"
TPID=$(cat /tmp/tweaksd.pid 2>/dev/null || echo none)
log "tweaksd PID: $TPID"
log "tweaksd alive: $([ "$TPID" != "none" ] && kill -0 "$TPID" 2>/dev/null && echo yes || echo no)"
log "opera PID: $(pidof opera 2>/dev/null || echo none)"
log "uptime: $(cut -d' ' -f1 /proc/uptime 2>/dev/null)"
snapshot
