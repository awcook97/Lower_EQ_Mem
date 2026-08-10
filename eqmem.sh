#!/bin/bash
#==============================================================================
# eqmem.sh - memory usage across running EQ clients
#
#   ./eqmem.sh          no arguments, no config
#
# Columns:
#   RSS_MB    resident, counts shared pages in full in every process
#   PSS_MB    resident, shared pages divided among users - manage against this
#   SWAP_MB   pages moved out of residency
#   TOTAL_MB  PSS + Swap, the client's whole footprint
#   USS_MB    private to this process alone
#   KSM_MB    saved by page merging
#
# Clients not being deduplicated are flagged [KSM OFF] - run eqsetup.sh.
# start.exe stub parents are filtered out so the client count is accurate.
#==============================================================================

printf "%-8s %10s %10s %10s %10s %10s %10s  %s\n" \
    PID RSS_MB PSS_MB SWAP_MB TOTAL_MB USS_MB KSM_MB CHAR
total_pss=0; total_rss=0; total_ksm=0; total_swap=0; n=0

for p in $(pgrep -f 'eqgame\.exe'); do
    [ -r "/proc/$p/smaps_rollup" ] || continue
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
    case "$cmd" in
        *start.exe*) continue ;;          # launcher stub, not a client
    esac
    # Pull ONLY the character name out of /login: - never the password field.
    # Formats seen: server^sessiontoken^char^password  and  server:char
    login="${cmd#*/login:}"; login="${login%% *}"
    case "$login" in
        *^*) char=$(printf '%s' "$login" | awk -F'^' '{print $3}') ;;
        *:*) char="${login##*:}" ;;
        *)   char="$login" ;;
    esac
    [ -n "$char" ] || char="?"

    # Swap MUST be reported. PSS counts resident pages only, so a box under
    # memory pressure looks "efficient" purely because the kernel compressed
    # its cold pages into zram. PSS+Swap is the number that compares across
    # machines; PSS alone is not.
    read -r rss pss uss swap < <(awk '
        /^Rss:/           {r+=$2}
        /^Pss:/           {p+=$2}
        /^Private_Clean:/ {u+=$2}
        /^Private_Dirty:/ {u+=$2}
        /^Swap:/          {s+=$2}
        END {print r, p, u, s+0}' "/proc/$p/smaps_rollup")
    ksm=$(awk '/^ksm_merging_pages/{print $2}' "/proc/$p/ksm_stat" 2>/dev/null)
    ksm=$(( ${ksm:-0} * 4 ))
    optin=$(awk '/^ksm_merge_any/{print $2}' "/proc/$p/ksm_stat" 2>/dev/null)
    [ "$optin" = "yes" ] || char="$char  [KSM OFF]"

    printf "%-8s %10d %10d %10d %10d %10d %10d  %s\n" \
        "$p" "$((rss/1024))" "$((pss/1024))" "$((swap/1024))" \
        "$(((pss+swap)/1024))" "$((uss/1024))" "$((ksm/1024))" "$char"

    total_rss=$((total_rss+rss)); total_pss=$((total_pss+pss))
    total_ksm=$((total_ksm+ksm)); total_swap=$((total_swap+swap))
    n=$((n+1))
done

[ "$n" -eq 0 ] && { echo "no EQ clients running"; exit 0; }

echo "---"
printf "%d client(s) | RSS %d MB (inflated) | PSS %d MB (resident) | Swap %d MB | KSM merged %d MB\n" \
    "$n" "$((total_rss/1024))" "$((total_pss/1024))" "$((total_swap/1024))" "$((total_ksm/1024))"
printf "resident per client: %d MB\n" "$(( total_pss/1024/n ))"
printf "TOTAL per client (PSS+Swap): %d MB   <- use THIS to compare machines\n" \
    "$(( (total_pss+total_swap)/1024/n ))"
[ "$total_swap" -gt 0 ] && printf "NOTE: %d MB is swapped out. Resident-only figures understate real usage.\n" \
    "$((total_swap/1024))"

echo "---"
printf "ksm daemon: run=%s pages_to_scan=%s sleep=%sms full_scans=%s shared=%s sharing=%s\n" \
    "$(cat /sys/kernel/mm/ksm/run 2>/dev/null)" \
    "$(cat /sys/kernel/mm/ksm/pages_to_scan 2>/dev/null)" \
    "$(cat /sys/kernel/mm/ksm/sleep_millisecs 2>/dev/null)" \
    "$(cat /sys/kernel/mm/ksm/full_scans 2>/dev/null)" \
    "$(cat /sys/kernel/mm/ksm/pages_shared 2>/dev/null)" \
    "$(cat /sys/kernel/mm/ksm/pages_sharing 2>/dev/null)"
sh=$(cat /sys/kernel/mm/ksm/pages_sharing 2>/dev/null || echo 0)
[ "${sh:-0}" -gt 0 ] && printf "system-wide KSM reclaim: %d MB\n" "$((sh*4/1024))"
exit 0
