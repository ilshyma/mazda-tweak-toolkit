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
if [ "$FW_NUM" != "74.00.324" ]; then
    log "WARNING: firmware $FW — not 74.00.324"
    "$DLG" --question --title "Check Firmware" \
        --text "WARNING: Firmware $FW detected.\n\nTested only on 74.00.324.\nVerify your version before continuing.\n\n$FACTS" \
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

# ── Already running → info and exit ────────────────────────────────
if [ $RUNNING -eq 1 ]; then
    log "tweaksd already running (PID $TPID) — nothing to do"
    "$DLG" --info --no-cancel --title "$TITLE" \
        --text "Manager is already running.\n\n$FACTS"
    log "User dismissed already-running dialog"
    exit 0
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

"$DLG" --question --title "$TITLE" \
    --text "$MENU_TEXT" \
    --ok-label "$OK_LABEL" --cancel-label "Recovery"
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
    "$DLG" --question --title "$TITLE - Recovery" \
        --text "Choose recovery option:\n\nUninstall Tweaks — remove tweaks, keep manager\nFull Reset — remove everything, factory state\n\n$FACTS" \
        --ok-label "Uninstall Tweaks" --cancel-label "Full Reset"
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
    if [ -f "$STAGE_WIFI" ]; then
        for MARKER in wifi-ap ssh-access; do
            if grep -q "# tweaks:${MARKER}:begin" "$STAGE_WIFI" 2>/dev/null; then
                _sed_i "/# tweaks:${MARKER}:begin/,/# tweaks:${MARKER}:end/d" "$STAGE_WIFI" 2>/dev/null
                log "Removed tweaks:${MARKER} from stage_wifi.sh"
            fi
        done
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
# DEPLOY UI
# ══════════════════════════════════════════════════════════════════
log "Deploying UI..."
panel "Deploying UI..."

OPERA_USERJS="/jci/opera/opera_dir/userjs"
OPERA_INI="/jci/opera/opera_home/opera.ini"

INI_CHANGED=0

mount -o remount,rw / 2>/dev/null

if ! grep -qi 'User JavaScript=1' "$OPERA_INI" 2>/dev/null; then
    if grep -qi '\[User Prefs\]' "$OPERA_INI" 2>/dev/null; then
        _sed_i '/\[User Prefs\]/a User JavaScript=1' "$OPERA_INI" 2>/dev/null
    else
        printf '\n[User Prefs]\nUser JavaScript=1\n' >> "$OPERA_INI" 2>/dev/null
    fi
    log "Enabled User JavaScript in opera.ini"
    INI_CHANGED=1
fi

if ! grep -qi 'User JavaScript File=' "$OPERA_INI" 2>/dev/null; then
    _sed_i "/\[User Prefs\]/a User JavaScript File=$OPERA_USERJS" "$OPERA_INI" 2>/dev/null
    INI_CHANGED=1
fi

mkdir -p "$OPERA_USERJS"
if [ -f "$USERJS_SRC" ]; then
    cp "$USERJS_SRC" "$OPERA_USERJS/tweaks-menu.js"
    JS_SIZE=$(wc -c < "$OPERA_USERJS/tweaks-menu.js" 2>/dev/null || echo "0")
    log "tweaks-menu.js deployed ($JS_SIZE bytes)"
else
    log "FATAL: tweaks-menu.js not found on USB at $USERJS_SRC"
    mount -o remount,ro / 2>/dev/null
    result "E_NOFILE" "tweaks-menu.js not found on USB." "Re-create the USB stick with prepare-usb.sh." ""
    exit 1
fi

# ── Verify deployment ─────────────────────────────────────────────
log "--- deploy verification ---"
log "opera.ini [User Prefs] section:"
grep -A5 '\[User Prefs\]' "$OPERA_INI" 2>&1
log "userjs dir:"
ls -la "$OPERA_USERJS/" 2>&1
log "tweaksd port 8035:"
wget -q -O - http://127.0.0.1:8035/api/version 2>&1 || log "tweaksd not responding on port 8035"

mount -o remount,ro / 2>/dev/null
log "remount ro: rc=$?"

# ── Activate UI ───────────────────────────────────────────────────
# Opera 12 loads UserJS on each page navigation.
# If opera.ini was changed (first install) → reboot needed for config.
# If opera.ini was already set → overlay appears on next screen tap.
# NEVER kill Opera — SM on this firmware does not restart it.
if [ $INI_CHANGED -eq 1 ]; then
    log "opera.ini was modified — reboot needed to activate UserJS"
    "$DLG" --question --title "$TITLE" \
        --text "Manager installed and running.\n\nReboot needed to activate UI overlay.\n(One-time only, next time no reboot.)\n\n$FACTS" \
        --ok-label "Reboot Now" --cancel-label "Later"
    if [ $? -eq 0 ]; then
        log "User chose reboot to activate UI"
        sync; sleep 2; reboot
        exit 0
    fi
    log "User chose to reboot later"
fi

# ══════════════════════════════════════════════════════════════════
# DONE — popup is gone, Opera overlay takes over
# ══════════════════════════════════════════════════════════════════
log "=== Tweaks Manager ready ==="
log "--- final state ---"
TPID=$(cat /tmp/tweaksd.pid 2>/dev/null || echo none)
log "tweaksd PID: $TPID"
log "tweaksd alive: $([ "$TPID" != "none" ] && kill -0 "$TPID" 2>/dev/null && echo yes || echo no)"
log "opera PID: $(pidof opera 2>/dev/null || echo none)"
log "uptime: $(cut -d' ' -f1 /proc/uptime 2>/dev/null)"
snapshot
