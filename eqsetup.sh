#!/bin/bash
#==============================================================================
# eqsetup.sh - one-time per-machine setup for EQ multibox memory dedup
#
#   ./eqsetup.sh           verify, build, and install
#   ./eqsetup.sh --check    verify only - changes nothing, needs no sudo
#
# What it does:
#   1. Verifies the kernel supports per-process KSM opt-in.
#   2. Builds and tests ksmwrap, the PR_SET_MEMORY_MERGE shim.
#   3. Installs a systemd unit that configures KSM at boot, so launching
#      never needs sudo and nothing is lost on reboot.
#
# Needs sudo for step 3 only. Run once per machine.
#==============================================================================

set -u
CHECK_ONLY=0; [ "${1:-}" = "--check" ] && CHECK_ONLY=1

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KSMWRAP_SRC="$SELF_DIR/ksmwrap.c"
KSMWRAP_BIN="$SELF_DIR/ksmwrap"
UNIT=/etc/systemd/system/ksm-eq.service
APPLY=/usr/local/sbin/ksm-eq-apply

ok()   { printf '  \033[32mOK\033[0m   %s\n' "$1"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
warn() { printf '  \033[33mWARN\033[0m %s\n' "$1"; }

fail=0

echo "== kernel support =="
if [ -d /sys/kernel/mm/ksm ]; then ok "CONFIG_KSM present"; else
    bad "no /sys/kernel/mm/ksm - this kernel lacks CONFIG_KSM. Nothing here will work."
    exit 1
fi

if [ -f /proc/self/ksm_stat ]; then ok "per-process ksm_stat present"; else
    bad "no /proc/self/ksm_stat - kernel has no per-process KSM opt-in"; fail=1
fi

ADVISOR=0
if [ -f /sys/kernel/mm/ksm/advisor_mode ]; then
    ADVISOR=1; ok "KSM advisor present - pages_to_scan will self-tune"
else
    warn "no KSM advisor (kernel <6.7) - falling back to static tuning"
fi
[ -f /sys/kernel/mm/ksm/smart_scan ] && ok "smart_scan present" || warn "no smart_scan"

echo "== swap (needed for the memory cap) =="
if [ -e /dev/zram0 ]; then
    ok "zram present ($(cat /sys/block/zram0/comp_algorithm 2>/dev/null | grep -o '\[[a-z0-9-]*\]' || echo '?'))"
elif [ -s /proc/swaps ] && [ "$(wc -l < /proc/swaps)" -gt 1 ]; then
    ok "swap present (not zram - reclaim goes to disk)"
else
    warn 'no swap - the memory cap has nowhere to reclaim to. Add swap, or set'
    warn 'EQ_MEM_HIGH="" in eq-local.conf to disable the cap on this machine.'
fi

echo "== toolchain =="
if command -v gcc >/dev/null 2>&1; then ok "gcc $(gcc -dumpversion)"; else
    bad "gcc missing - install build-essential / base-devel"; fail=1
fi
[ -f "$KSMWRAP_SRC" ] && ok "ksmwrap.c found" || { bad "ksmwrap.c missing at $KSMWRAP_SRC"; fail=1; }

[ "$fail" -eq 1 ] && { echo; echo "Blocking problems above. Fix them and re-run."; exit 1; }

if [ "$CHECK_ONLY" -eq 1 ]; then
    echo; echo "== current KSM state =="
    for f in run advisor_mode advisor_target_scan_time advisor_max_cpu smart_scan \
             use_zero_pages pages_to_scan pages_sharing full_scans general_profit; do
        [ -f /sys/kernel/mm/ksm/$f ] && printf "  %-26s %s\n" "$f" "$(cat /sys/kernel/mm/ksm/$f)"
    done
    [ -x "$KSMWRAP_BIN" ] && ok "ksmwrap built" || warn "ksmwrap not built - run without --check"
    systemctl is-enabled ksm-eq.service >/dev/null 2>&1 && ok "ksm-eq.service enabled" \
        || warn "ksm-eq.service not installed - run without --check"
    exit 0
fi

echo "== build ksmwrap =="
gcc -O2 -o "$KSMWRAP_BIN" "$KSMWRAP_SRC" || { bad "build failed"; exit 1; }
if "$KSMWRAP_BIN" sh -c 'grep -q "ksm_merge_any: yes" /proc/self/ksm_stat'; then
    ok "ksmwrap works - PR_SET_MEMORY_MERGE takes and survives exec"
else
    bad "ksmwrap built but the prctl did not stick - dedup would not happen."
    exit 1
fi

echo "== KSM boot config (needs root once) =="
# Each knob is written independently so one rejection cannot take out the rest,
# and failures name the knob. Writability varies by kernel: with
# advisor_mode=scan-time the kernel owns pages_to_scan and sleep_millisecs and
# rejects writes to them; smart_scan and advisor_* do not exist before 6.7.
sudo tee "$APPLY" >/dev/null <<'APPLYEOF'
#!/bin/sh
# Applies KSM settings for EQ multiboxing. Idempotent.
K=/sys/kernel/mm/ksm
rc=0

set_knob() {
    k="$1"; v="$2"; f="$K/$k"
    [ -e "$f" ] || { echo "ksm-eq: $k absent on this kernel, skipped"; return 0; }
    cur=$(cat "$f" 2>/dev/null)
    # multi-choice sysfs files render as "none [scan-time]" - bracket is current
    case "$cur" in *"[$v]"*) echo "ksm-eq: $k already $v"; return 0;; esac
    [ "$cur" = "$v" ] && { echo "ksm-eq: $k already $v"; return 0; }
    if err=$(printf '%s\n' "$v" > "$f" 2>&1); then
        echo "ksm-eq: $k = $v"
    else
        echo "ksm-eq: $k = $v FAILED: ${err:-write rejected}" >&2
        rc=1
    fi
    return 0
}

set_knob run 1
set_knob smart_scan 1
set_knob use_zero_pages 1

if [ -e "$K/advisor_mode" ]; then
    # Kernel sizes the scan rate to hit a target full-scan time, bounded by a
    # CPU ceiling. advisor_max_cpu is a percentage of one core.
    set_knob advisor_mode scan-time
    set_knob advisor_target_scan_time 60
    set_knob advisor_max_cpu 25
    echo "ksm-eq: advisor active - pages_to_scan/sleep_millisecs are kernel-managed"
else
    # No advisor: ~60s full pass over a few GB. Raise on hosts with many clients.
    set_knob pages_to_scan 1000
    set_knob sleep_millisecs 20
fi

exit $rc
APPLYEOF
sudo chmod +x "$APPLY"

sudo tee "$UNIT" >/dev/null <<EOF
[Unit]
Description=KSM tuning for EQ multiboxing
After=multi-user.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$APPLY
ExecStop=/bin/sh -c 'echo 0 > /sys/kernel/mm/ksm/run'

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now ksm-eq.service || { bad "could not enable ksm-eq.service"; exit 1; }
ok "ksm-eq.service installed and started - survives reboot, no sudo needed at launch"

echo
echo "== result =="
for f in run advisor_mode advisor_target_scan_time advisor_max_cpu smart_scan use_zero_pages; do
    [ -f /sys/kernel/mm/ksm/$f ] && printf "  %-26s %s\n" "$f" "$(cat /sys/kernel/mm/ksm/$f)"
done
echo
echo "Launch clients with launch_client.sh, then check with eqmem.sh."
echo "Dedup converges over several full scans - watch KSM_MB climb."
