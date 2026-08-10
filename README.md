# Lower EQ Memory (Linux / Wine)

Fit more EverQuest clients on one Linux box.

Resident memory is the binding constraint — run out and the machine falls over, while CPU
and disk sit idle. These tools move memory out of residency and deduplicate what's left.

Two levers, both on by default after setup:

1. **Per-client memory cap** — each client gets a cgroup scope with `memory.high` set, so
   its cold pages are reclaimed to swap instead of held in RAM. Roughly **1 GB per client**.
2. **Kernel same-page merging** — deduplicates identical pages between clients. Roughly
   **200–290 MB per client**, improving as client count rises.

---

## Install

```bash
./eqsetup.sh --check     # verify, no changes, no sudo
./eqsetup.sh             # build the shim, install the boot unit (sudo once)
```

Launch clients through `launch_client.sh`, directly or from a supervisor:

```bash
./launch_client.sh                    # manual login
./launch_client.sh '<login_string>'   # autologin
```

Copy the folder to each machine and run `eqsetup.sh` on each. Everything is portable except
`eq-local.conf`, which holds the per-machine memory cap.

Check the result with `./eqmem.sh`. Dedup takes several full scans to converge, so watch
`KSM_MB` climb rather than trusting the first reading.

---

## The memory cap

`EQ_MEM_HIGH` defaults to `300M`. It is a soft cap: exceeding it triggers reclaim, never an
OOM kill. Hot pages stay resident, cold pages go to swap.

Change it in `eq-local.conf`, per machine:

```sh
EQ_MEM_HIGH="${EQ_MEM_HIGH:-300M}"
```

Lower it until clients hitch on zone loads, then back off. Every 100 MB off the cap is
roughly one to two more clients per box. Set it empty to disable the cap on a machine with
RAM to spare.

Requires swap. An NVMe swapfile spends disk; zram spends CPU and keeps pages compressed in
RAM. Both work, and they can be layered at different priorities.

---

## Reading `eqmem.sh`

| column | meaning |
|---|---|
| `RSS_MB` | Resident, but counts shared pages in full in every process — sums overstate. |
| `PSS_MB` | Resident, shared pages divided among users. The number to manage against your ceiling. |
| `SWAP_MB` | Pages moved out of residency. |
| `TOTAL_MB` | `PSS + Swap` — the client's whole footprint. |
| `USS_MB` | Private to that process alone. |
| `KSM_MB` | Saved by page merging. |

Clients flagged `[KSM OFF]` are not being deduplicated; run `eqsetup.sh`.

---

## Requirements

| requirement | why | check |
|---|---|---|
| Linux **6.7+** | `PR_SET_MEMORY_MERGE`, and the KSM advisor that sizes the scan rate itself | `ls /sys/kernel/mm/ksm/advisor_mode` |
| `CONFIG_KSM` | the dedup | `ls /sys/kernel/mm/ksm` |
| swap | somewhere for reclaimed pages | `swapon --show` |
| `gcc` | builds the shim | `gcc --version` |
| systemd | boot-time KSM config, cgroup scopes | — |

`eqsetup.sh --check` verifies all of it. On 6.4–6.6 it falls back to a fixed KSM scan rate.

---

## Files

| file | what it is |
|---|---|
| `eqsetup.sh` | One-time per-machine setup: kernel checks, builds the shim, installs the boot unit. `--check` for a read-only report. |
| `launch_client.sh` | Launches one client under the shim, with the memory cap and renderer selection. |
| `eq-local.conf` | Per-machine settings. The only file that should differ between hosts. |
| `ksmwrap.c` | Sets `PR_SET_MEMORY_MERGE` on itself, then execs. Built by `eqsetup.sh`. Copy the source between machines, not the binary. |
| `eqmem.sh` | Per-client memory and dedup savings. |
| `eqprofile.sh` | Diagnostic dump — host, wine build, kernel mm settings, per-client memory, graphics stack. Run on two machines and diff. |
| `dxvk.conf` | Applied automatically if DXVK is present in the game directory. Ignored otherwise. |

---

## Troubleshooting

**Every client shows `[KSM OFF]`**
The shim didn't build or isn't being used. Run `./eqsetup.sh`. Client output is redirected,
so shim failures don't reach your launcher's log — check `eqmem.sh`.

**`pages_sharing` is 0 with KSM enabled**
Nothing has opted in. Processes can only opt in at their own start, so clients launched
before setup will never dedup. Restart them.

**`echo: I/O error` writing `pages_to_scan`**
The KSM advisor owns `pages_to_scan` and `sleep_millisecs` on 6.7+ and rejects writes to
them. Set `advisor_target_scan_time` and `advisor_max_cpu` instead.

**The cap isn't applied**
Needs a systemd user manager. Check `systemctl --user show --property=Version`, and
`systemctl --user list-units 'eq-*.scope'` to see the per-client scopes.

**Clients hitch on zone loads**
The cap is too low for your working set, or swap is on slow storage. Raise `EQ_MEM_HIGH`.

**Client crashes on startup with DXVK present**
The DLL override must use the `*` prefix — `WINEDLLOVERRIDES="*d3d11=n;*dxgi=n"` — or
`d3d11` loads builtin as a dependency and the mismatched pair crashes. `launch_client.sh`
does this correctly; a hand-rolled launcher may not.
