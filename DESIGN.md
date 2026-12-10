# Design and systemd 262 notes

This document explains why the units are arranged this way and records the
platform behaviors that shape them. Every behavior below was checked on
systemd 262.2 with a 7.3 kernel on cgroup v2.

## Why slices come before daemons

A desktop running local LLM agents needs static priorities first. Cgroup v2
CPU weights, cpuset masks, and memory high/max limits solve the steady-state
problem with zero background code. The design stops there: every shipped
knob is declared in a unit, and the one dynamic conflict units cannot express
— a game needing VRAM that an LLM is holding — is a flag transition, not a
control loop.

The reference layout separates four classes of work:

| Slice | `CPUWeight` | `AllowedCPUs` | Memory policy |
| --- | --- | --- | --- |
| `app-audio.slice` | 1000 | 4-5 | `MemoryLow=256M`, `MemoryHigh=2G` |
| `app-games.slice` | 900 | 0-3 6-9 | `MemoryLow=6G`, `MemoryHigh=16G`, `MemoryMax=20G` |
| `app-video.slice` | 500 | 1 3 7 9 | `MemoryHigh=4G`, `MemoryMax=6G` |
| `app-browsers.slice` | 200 | 0-3 6-9 | `MemoryHigh=10G` |
| `development.slice` | 150 | 0-3 6-9 | `MemoryHigh=12G` |
| `background.slice` | 100 | 0-3 6-9 | `MemoryHigh=4G` (D-Bus, portals, keyring) |
| `maintenance.slice` | 25 | 0 | `MemoryHigh=2G`, `MemoryMax=3G` (indexers, backups) |

## Why there is no dynamic governor

An earlier draft proposed a rootless watcher that would step `memory.high`
down under pressure, issue bounded `memory.reclaim`, and freeze the greediest
non-essential scope as a last resort. It is not shipped, for three reasons
measured on the reference host:

- **Static caps already throttle instead of killing.** An agent slice
  recorded 246,044 `memory.high` events against a single `oom_kill` and zero
  `max` events. Stepping `memory.high` lower while pressure is elevated adds
  throttling; it does not prevent kills that `MemoryMax` did not already
  cause.
- **The per-scope CPU lever does not exist in the shipped topology.**
  `gg.slice` holds the tmux server's own processes, so `cpu` cannot be
  enabled in its `cgroup.subtree_control`; child `tmux-spawn-*.scope` units
  expose only `memory pids` and have no `cpu.weight`. Per-pane weights would
  require restructuring the slice tree first.
- **Freeze/reclaim is the riskiest code for the least demonstrated gain.**
  Correct freeze needs a write-ahead journal, crash recovery, and eligibility
  checks (GPU file descriptors, active sockets) to avoid freezing work that
  is merely waiting. `systemd-oomd` is the supported path for
  pressure-driven action when a host actually needs it.

Observe before adding machinery: `scripts/status.sh` prints each slice's
`high`/`oom_kill` counters. Only repeated `oom_kill` growth, or interactive
stalls that correlate with `memory.high` churn, justifies revisiting this.

## Parent weights beat child weights

Hyphenated slice names nest: `app-games.slice` is a child of `app.slice`,
while `development.slice` is a sibling of `app.slice` under `user@.service`.

The kernel arbitrates CPU shares between siblings first. If `development.slice`
has weight 150 and `app.slice` keeps the default 100, a build gets 60% of the
CPU even if `app-games.slice` sets weight 900 inside `app.slice`. The child
weight 900 only divides the 40% left to `app.slice`.

`units/desktop/app.slice.d/10-autotuner-hierarchy.conf` raises `app.slice`
to 1000 so the whole desktop tree outranks batch builds.

## VRAM and GPU compute limits

Mainline cgroup v2 has no GPU compute weight for amdgpu. Two different
mechanisms cover memory and scheduling:

1. **Application VRAM margin:** RustingStrata's `--vram-margin 1024` keeps
   1024 MiB free when budgeting GPU weights. Spare VRAM above that budget
   caches MoE expert slots. Raising the margin to 3072 MiB pushed roughly
   2 GiB of experts back to host RAM and slowed inference. The margin guides
   loading; it is not a runtime hard cap.
2. **GPU queue priority:** `STRATA_VK_PRIORITY=low` uses Vulkan
   `VK_KHR_global_priority` to map the compute queue to amdgpu's low
   priority. The desktop compositor wins contention, while an uncontended
   LLM still uses the full GPU.
3. **Hard VRAM ceilings (`dmem`):** kernel 7.3 exposes the `dmem` cgroup v2
   controller, and amdgpu registers `drm/<PCI-BDF>/vram` in
   `/sys/fs/cgroup/dmem.capacity`. Setting `dmem.max` fails excess GEM
   allocations with `VK_ERROR_OUT_OF_DEVICE_MEMORY` instead of evicting the
   desktop's buffers. On systemd 262, `Delegate=` does not accept `dmem`.
   A root administrator must append `+dmem` to `cgroup.subtree_control`
   from `/sys/fs/cgroup` down to `user@<uid>.service` before user units can
   write `dmem.max`.

## Cross-UID coordination without root

A user manager owns only its own UID's units. D-Bus policy blocks UID 1000
from stopping a unit in UID 1003, and Unix signal rules block `kill` across
UIDs. Giving one user passwordless sudo for `systemctl` would widen trust
far beyond what a game launcher needs.

Instead, the desktop's `gaming-start.target` and `gaming-stop.target` drive a
small `Type=oneshot` service (`gaming-llm-guard.service`). That service writes
or deletes one file in a directory owned by a group shared with the agent
user. On the agent side, `llm-gaming-guard.path` uses inotify:

- `PathExists=` triggers immediately at login if the flag already exists.
- `PathChanged=` on the parent directory triggers on both flag creation and
  flag deletion (directory mtime changes). This avoids a polling loop.
- `llm-gaming-guard.service` runs once per event and exits. Before restoring
  services, it sleeps 4 seconds and re-checks that the flag stayed absent.

If an unpatched game launches outside the `gaming-start.target` hook, the
oneshot handler can also check `app-games.slice` cgroup events or process
names, though the shipped unit relies on the explicit flag.

## Pitfalls found during verification

- **`systemd-analyze verify` hides failures in its exit code:** unknown
  directives in `[Slice]` print `Unknown key ... ignoring` to stderr yet
  return exit 0. Missing `ExecStart=` binaries return exit 1. The verifier
  checks stderr and isolates `XDG_CONFIG_HOME` from the caller's live units.
  A drop-in only loads when its base unit exists, so verifying just the
  shipped files silently skips `*.d` overrides whose base (D-Bus, portals, a
  compositor unit) lives elsewhere. `scripts/verify-units.sh` synthesizes a
  minimal base per drop-in directory instead.
- **`[Service]`-only keys in `[Slice]`:** `OOMScoreAdjust=`,
  `CPUSchedulingPolicy=`, `CPUSchedulingPriority=`, `Nice=`, `LimitMEMLOCK=`,
  and `LimitNOFILE=` do nothing in a `[Slice]`. Move them into member
  `[Service]` units.
- **`AllowedCPUs=` accumulates across drop-ins:** assigning a new mask in a
  drop-in unions it with the main unit's mask. Write an empty `AllowedCPUs=`
  first to reset the list.
- **Rootless negative `OOMScoreAdjust=` fails silently:** lowering the score
  requires `CAP_SYS_RESOURCE`. User managers log the `EPERM` at debug level
  and continue. Positive scores such as `500` work without privileges.
- **`MemoryLow=` needs ancestor backing:** a child slice's `MemoryLow` has
  no effect while its parent slice has `memory.low=0`. Set `MemoryLow` on
  `app.slice` as well.
- **Dropping a 4 GiB `MemoryHigh` to 2 GiB can backfire:** if the slice still
  holds page cache or reclaimable slab from a filesystem walker, the lower
  cap forces synchronous direct reclaim on every allocation. Move the walker
  to its own slice first and tighten the cap only after migration.
- **Check `memory.stat` before squeezing a cgroup:** compare `anon` against
  `file` and `slab_reclaimable`. One desktop `background.slice` held 2.38 GB
  of dentry/inode slab with only 27 MB of process heap; capping it lower
  would have stalled D-Bus and desktop portals.
- **Installed copies drift silently:** a hand edit, or copying only the
  top-level units and skipping a `*.d` override, leaves the live unit
  different from the repo while everything still "works". `install.sh <role>
  --check` renders the expected file (including `@GAMING_FLAG_*@`
  substitution), compares it with what is installed, and exits 1 on any
  difference.

## Optional root-only IRQ steering

On the reference host, manual `/proc/irq/*/smp_affinity_list` entries placed
NVMe MSI-X queues 5 and 7 on CPUs 4 and 5 alongside the audio IRQs. PipeWire's
data threads run at `SCHED_FIFO` 88 and 83, so heavy NVMe traffic can still
preempt them. Steering those queues to a non-audio core removes the remaining
source of dropouts.

Look up the current IRQ numbers under `/sys/bus/pci/devices/<nvme-bdf>/msi_irqs/`
rather than hardcoding them across reboots.
