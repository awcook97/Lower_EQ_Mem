#!/bin/bash
#==============================================================================
# launch_client.sh - launch one EverQuest client with memory dedup and a cap
#
#   ./launch_client.sh                    manual login
#   ./launch_client.sh <login_string>     autologin
#
# Settings come from eq-local.conf in this directory.
# Prints one line per launch; never prints the login string.
#==============================================================================

login_string="${1:-}"

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[ -r "$SELF_DIR/eq-local.conf" ] && . "$SELF_DIR/eq-local.conf"

: "${WINEPREFIX:=$HOME/Games/eqlive}"
export WINEPREFIX
: "${EQ_DIR:=$WINEPREFIX/drive_c/users/Public/Daybreak Game Company/Installed Games/EverQuest}"
: "${EQ_EXE:=eqgame.exe}"
: "${WINE_BIN:=wine}"
: "${KSMWRAP:=$SELF_DIR/ksmwrap}"
: "${KSMWRAP_SRC:=$SELF_DIR/ksmwrap.c}"
: "${DXVK_CONF:=$SELF_DIR/dxvk.conf}"
: "${EQ_MEM_HIGH=300M}"
: "${EQ_RENDERER:=auto}"

if [ ! -d "$EQ_DIR" ]; then
    echo "EQ_DIR does not exist: $EQ_DIR" >&2
    echo "Set EQ_DIR in $SELF_DIR/eq-local.conf" >&2
    exit 1
fi

# ---- KSM shim ----
# PR_SET_MEMORY_MERGE only applies to the calling process but survives exec, so
# the shim sets it and execs wine; the whole client tree inherits it.
if [ -f "$KSMWRAP_SRC" ] && { [ ! -x "$KSMWRAP" ] || [ "$KSMWRAP_SRC" -nt "$KSMWRAP" ]; }; then
    gcc -O2 -o "$KSMWRAP" "$KSMWRAP_SRC" 2>/dev/null || {
        echo "WARN: ksmwrap build failed; launching without dedup."; KSMWRAP=""; }
fi
[ -x "$KSMWRAP" ] || KSMWRAP=""

# ---- KSM daemon ----
# Silent by design: this runs once per client. eqsetup.sh installs a boot unit
# that makes this block a no-op; eqmem.sh reports whether dedup is active.
if [ "$(cat /sys/kernel/mm/ksm/run 2>/dev/null)" != "1" ] && sudo -n true 2>/dev/null; then
    if [ -e /sys/kernel/mm/ksm/advisor_mode ]; then
        sudo -n sh -c 'echo 1 > /sys/kernel/mm/ksm/run
                       echo 1 > /sys/kernel/mm/ksm/use_zero_pages
                       echo scan-time > /sys/kernel/mm/ksm/advisor_mode' >/dev/null 2>&1
    else
        sudo -n sh -c 'echo 1    > /sys/kernel/mm/ksm/run
                       echo 1    > /sys/kernel/mm/ksm/use_zero_pages
                       echo 1000 > /sys/kernel/mm/ksm/pages_to_scan
                       echo 20   > /sys/kernel/mm/ksm/sleep_millisecs' >/dev/null 2>&1
    fi
fi

# ---- renderer ----
# auto: DXVK if its DLLs are in EQ_DIR, wine builtin otherwise.
_have_dxvk=0
[ -f "$EQ_DIR/d3d11.dll" ] && [ -f "$EQ_DIR/dxgi.dll" ] && _have_dxvk=1
[ "$EQ_RENDERER" = auto ] && { [ "$_have_dxvk" -eq 1 ] && EQ_RENDERER=dxvk || EQ_RENDERER=wined3d; }

case "$EQ_RENDERER" in
    dxvk)
        if [ "$_have_dxvk" -eq 1 ]; then
            # The '*' prefix is required: d3d11 is loaded as a dependency, where
            # a "*d3d11" registry entry would otherwise win and produce a
            # DXVK-dxgi / builtin-d3d11 mix that crashes on startup.
            export WINEDLLOVERRIDES="*d3d11=n;*dxgi=n"
            [ -f "$DXVK_CONF" ] && export DXVK_CONFIG_FILE="$DXVK_CONF"
            : "${DXVK_STATE_CACHE_PATH:=$WINEPREFIX/dxvk_cache}"
            export DXVK_STATE_CACHE_PATH
            mkdir -p "$DXVK_STATE_CACHE_PATH" 2>/dev/null
        else
            echo "EQ_RENDERER=dxvk but its DLLs are not in EQ_DIR; using wined3d."
            export WINEDLLOVERRIDES="d3d11=b;dxgi=b"; EQ_RENDERER="wined3d"
        fi
        ;;
    wined3d) export WINEDLLOVERRIDES="d3d11=b;dxgi=b" ;;
    *) echo "unknown EQ_RENDERER=$EQ_RENDERER (auto, dxvk, wined3d)" >&2; exit 1 ;;
esac

export WINEDEBUG="${WINEDEBUG:--all}"

# ---- character name ----
# Autologin strings embed the account password, so only the name is printed.
case "$login_string" in
    "")  _char="manual-login" ;;
    *^*) _char=$(printf '%s' "$login_string" | awk -F'^' '{print $3}') ;;
    *:*) _char="${login_string##*:}" ;;
    *)   _char="$login_string" ;;
esac
_char="${_char:-unknown}"

# ---- memory cap ----
# Own cgroup scope with memory.high. Soft cap: reclaims cold pages to swap,
# does not OOM-kill. Set EQ_MEM_HIGH="" to disable.
_launch_prefix=""
if [ -n "$EQ_MEM_HIGH" ]; then
    if command -v systemd-run >/dev/null 2>&1 &&
       systemctl --user show --property=Version >/dev/null 2>&1; then
        _unit="eq-$(printf '%s' "$_char" | tr -cd '[:alnum:]')"
        _launch_prefix="systemd-run --user --scope --quiet --collect
                        --unit=$_unit -p MemoryHigh=$EQ_MEM_HIGH
                        -p MemorySwapMax=infinity --"
    else
        _warn="${XDG_RUNTIME_DIR:-/tmp}/.eq-memhigh-unavailable"
        [ -e "$_warn" ] || { touch "$_warn" 2>/dev/null
            echo "No systemd user manager; launching without the memory cap."; }
    fi
fi

cd "$EQ_DIR" || exit 1
echo "Launching $_char [renderer=$EQ_RENDERER${EQ_MEM_HIGH:+ mem<=$EQ_MEM_HIGH}${KSMWRAP:+ ksm}] ..."
if [ -n "$login_string" ]; then
    $_launch_prefix $KSMWRAP "$WINE_BIN" "$EQ_EXE" patchme /login:"$login_string" >/dev/null 2>&1 &
else
    $_launch_prefix $KSMWRAP "$WINE_BIN" "$EQ_EXE" patchme >/dev/null 2>&1 &
fi
