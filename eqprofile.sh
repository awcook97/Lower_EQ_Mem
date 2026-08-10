#!/bin/bash
#==============================================================================
# eqprofile.sh - diagnostic dump for comparing two machines
#
#   ./eqprofile.sh > profile-$(hostname).txt
#
# Run on each box with clients up and zoned in, then diff the outputs.
#
# Captures: host and wine build, kernel mm settings (THP, khugepaged, MGLRU,
# KSM, vm sysctls, swap/zram), per-client memory including swap, wine heap
# region counts, the loaded graphics stack, and injected DLLs.
#
# SLABS counts anonymous mappings of ~0xfd0000 bytes - wine's HEAP_MAX_GROW_SIZE,
# the granularity its heap grows in - so it reads how much heap a client holds.
#
# Prints character names only, never login strings.
#==============================================================================

echo "######## HOST ########"
echo "hostname:  $(hostname)"
echo "distro:    $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
echo "kernel:    $(uname -r)"
echo "cpu:       $(awk -F: '/model name/{print $2; exit}' /proc/cpuinfo | sed 's/^ *//')"
echo "ram:       $(free -m | awk '/^Mem:/{print $2" MB"}')"

echo
echo "######## WINE ########"
echo "wine:      $(wine --version 2>/dev/null || echo 'not in PATH')"
echo "which:     $(command -v wine)"
echo "real path: $(readlink -f "$(command -v wine)" 2>/dev/null)"
echo "package:   $( { dpkg -S "$(readlink -f "$(command -v wine)")" 2>/dev/null || pacman -Qo "$(readlink -f "$(command -v wine)")" 2>/dev/null || rpm -qf "$(readlink -f "$(command -v wine)")" 2>/dev/null; } | head -1)"
echo "staging?   $(wine --version 2>/dev/null | grep -qi staging && echo yes || echo no)"
for v in WINEPREFIX WINEDLLOVERRIDES WINEDEBUG WINEESYNC WINEFSYNC WINESERVER; do
    echo "env $v=${!v:-<unset>}"
done

echo
echo "######## KERNEL MM ########"
echo "-- cmdline (distros pass mm flags here) --"
echo "  $(cat /proc/cmdline 2>/dev/null)"
echo "-- glibc --"
echo "  $(ldd --version 2>/dev/null | head -1)"
echo "-- transparent hugepages (a partly-freed THP cannot be decommitted piecemeal) --"
for f in enabled defrag shmem_enabled hpage_pmd_size; do
    printf '  %-16s %s\n' "$f" "$(cat /sys/kernel/mm/transparent_hugepage/$f 2>/dev/null)"
done
echo "-- khugepaged --"
for f in defrag max_ptes_none pages_to_scan scan_sleep_millisecs; do
    printf '  %-24s %s\n' "$f" "$(cat /sys/kernel/mm/transparent_hugepage/khugepaged/$f 2>/dev/null)"
done
echo "-- MGLRU --"
printf '  lru_gen/enabled          %s\n' "$(cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null || echo '<absent>')"
echo "-- ksm --"
for f in run advisor_mode advisor_target_scan_time advisor_max_cpu smart_scan \
         use_zero_pages pages_to_scan pages_shared pages_sharing pages_unshared \
         pages_volatile full_scans general_profit; do
    printf '  %-26s %s\n' "$f" "$(cat /sys/kernel/mm/ksm/$f 2>/dev/null)"
done
echo "-- vm sysctls --"
for s in vm.overcommit_memory vm.overcommit_ratio vm.swappiness \
         vm.compaction_proactiveness vm.watermark_boost_factor \
         vm.watermark_scale_factor vm.page-cluster vm.min_free_kbytes \
         vm.max_map_count vm.dirty_ratio vm.dirty_background_ratio \
         vm.zone_reclaim_mode vm.vfs_cache_pressure; do
    printf '  %-32s %s\n' "$s" "$(sysctl -n $s 2>/dev/null)"
done
echo "-- zram/swap --"
swapon --show 2>/dev/null || echo "  none"

echo
echo "######## CLIENTS ########"
clients=""
for p in $(pgrep -f 'eqgame\.exe' 2>/dev/null); do
    tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | grep -q start.exe && continue
    clients="$clients $p"
done
[ -z "$clients" ] && { echo "NO CLIENTS RUNNING - rerun with clients up and zoned in"; exit 0; }

printf '%-8s %9s %9s %9s %9s %9s %7s %6s %-6s %s\n' \
    PID RSS_MB PSS_MB SWAP_MB TOTAL_MB KSM_MB THP_MB SLABS OPTIN CHAR
tp=0; tsw=0; n=0
for p in $clients; do
    cmd=$(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null)
    login="${cmd#*/login:}"; login="${login%% *}"
    case "$login" in
        *^*) char=$(printf '%s' "$login" | awk -F'^' '{print $3}') ;;
        *:*) char="${login##*:}" ;;
        *)   char="?" ;;
    esac
    read -r rss pss uss swap < <(awk '/^Rss:/{r+=$2} /^Pss:/{p+=$2}
        /^Private_Clean:/{u+=$2} /^Private_Dirty:/{u+=$2} /^Swap:/{s+=$2}
        END{print r,p,u,s+0}' /proc/$p/smaps_rollup 2>/dev/null)
    ksm=$(( $(awk '/^ksm_merging_pages/{print $2}' /proc/$p/ksm_stat 2>/dev/null || echo 0) * 4 ))
    optin=$(awk '/^ksm_merge_any/{print $2}' /proc/$p/ksm_stat 2>/dev/null)
    thp=$(awk '/^AnonHugePages:/{s+=$2} END{print int(s/1024)}' /proc/$p/smaps_rollup 2>/dev/null)
    # count of 0xfd0000 (HEAP_MAX_GROW_SIZE) wine heap regions - the whole ballgame
    slabs=$(awk '/^[0-9a-f]+-[0-9a-f]+ /{n=$6; a=(n==""); next}
                 /^Rss:/{if(a && $2>=15000 && $2<17000) c++} END{print c+0}' /proc/$p/smaps 2>/dev/null)
    printf '%-8s %9d %9d %9d %9d %9d %7d %6d %-6s %s\n' "$p" $((rss/1024)) $((pss/1024)) \
        $((swap/1024)) $(((pss+swap)/1024)) $((ksm/1024)) "${thp:-0}" "${slabs:-0}" \
        "${optin:-n/a}" "${char:-?}"
    tp=$((tp+pss)); tsw=$((tsw+swap)); n=$((n+1))
done
echo "TOTAL PSS(resident): $((tp/1024)) MB | TOTAL SWAP: $((tsw/1024)) MB | across $n client(s)"
echo "PER CLIENT: resident $((tp/1024/n)) MB, TOTAL (PSS+Swap) $(((tp+tsw)/1024/n)) MB  <- compare THIS across machines"

P=$(echo $clients | awk '{print $1}')
echo
echo "######## MEMORY COMPOSITION (pid $P) ########"
grep -E '^(Rss|Pss|Private_Dirty|Private_Clean|Shared_Clean|Anonymous|AnonHugePages)' \
    /proc/$P/smaps_rollup 2>/dev/null
echo
echo "-- private dirty by backing --"
awk '/^[0-9a-f]+-[0-9a-f]+ /{n=$6; cur=(n==""?"[anon]":n); next}
     /^Private_Dirty:/{pd[cur]+=$2}
     END{for(k in pd) if(pd[k]>2048) printf "  %9.1f MB  %s\n", pd[k]/1024, k}' \
    /proc/$P/smaps | sort -rn | head -8
echo
echo "-- anon mapping size histogram (the wine RtlHeap segment signature) --"
awk '/^[0-9a-f]+-[0-9a-f]+ /{n=$6; isanon=(n==""); next}
     /^Rss:/{if(isanon && $2>0){c++; t+=$2;
        if($2>=16000 && $2<17000) slab++;
        else if($2>=4096) big++; else small++}}
     END{printf "  %d anon mappings, %.0f MB total\n", c, t/1024;
         printf "  ~15.8MB slabs: %d   other >=4MB: %d   <4MB: %d\n", slab, big, small}' \
    /proc/$P/smaps
echo
echo "-- top 8 anon mappings --"
awk '/^[0-9a-f]+-[0-9a-f]+ /{a=$1; n=$6; isanon=(n==""); next}
     /^Rss:/{if(isanon && $2>2048) printf "  %8.1f MB  %s\n", $2/1024, a}' \
    /proc/$P/smaps | sort -rn | head -8

echo
echo "######## GRAPHICS / INJECTED DLLS ########"
grep -oE '/[^ ]*(d3d9|d3d11|dxgi|wined3d|vulkan|GLX_mesa)[^ ]*' /proc/$P/maps 2>/dev/null | sort -u | head -12
echo "-- MacroQuest --"
echo "  MQ mappings: $(grep -ci 'MacroQuest' /proc/$P/maps 2>/dev/null)"
grep -oE '/[^ ]*MacroQuest/plugins/[^ ]*\.dll' /proc/$P/maps 2>/dev/null | sed 's|.*/||' | sort -u | tr '\n' ' '
echo
